import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import 'fake-indexeddb/auto';
import { installMiniDom } from '../test/miniDom.js';
import { syncControlView } from '../lib/offline/syncLabels.js';

/**
 * The header's waiting count moves when a row enters or leaves the queue.
 *
 * It was read every 10 s only, so the header said "Synced" for up to 10 s
 * while a purchase waited on this computer. The REAL queue and the REAL
 * provider; the engine does nothing, and no timer here reaches 10 s.
 */

vi.mock('../lib/offline/syncEngine.js', () => ({
  startSync: () => {}, stopSync: () => {}, syncNow: async () => null, getSyncing: () => false, AUTO_SYNC_INTERVAL_MS: 600000,
}));
vi.mock('../lib/supabase.js', () => ({ probeConnectivity: async () => true, CONNECTIVITY_CHECK_EVENT: 'x' }));
vi.mock('../lib/connectivityMonitor.js', () => ({ createConnectivityMonitor: () => ({ start() {}, stop() {} }) }));
vi.mock('../lib/offline/hookAdapter.js', () => ({ isElectron: () => false }));
vi.mock('../lib/offline/mode.js', () => ({ localFirstEnabled: () => true, onLocalFirstChange: () => () => {} }));

globalThis.React = React;

const SHOP = 'shop-1';
const purchase = { table: 'process_purchase', type: 'rpc', payload: { p_id: 'p1' } };
let dom; let root; let act; let outbox; let db;
const seen = {};
const header = () => syncControlView({ ...seen.ctx, online: true, syncing: false }).label;
const settle = (ms = 150) => act(async () => { await new Promise((r) => { setTimeout(r, ms); }); });
const shows = (n) => vi.waitFor(async () => { await settle(10); expect(seen.ctx.pendingCount).toBe(n); }, { timeout: 2000 });

beforeEach(async () => {
  vi.resetModules();
  dom = installMiniDom();
  db = await (await import('../lib/offline/db.js')).getDb();
  await db.clear('outbox');
  outbox = await import('../lib/offline/outbox.js');
  outbox.setActiveOwner(SHOP);
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { OfflineProvider, useOffline } = await import('./OfflineContext.jsx');
  const Probe = () => { const v = useOffline(); React.useEffect(() => { seen.ctx = v; }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<OfflineProvider><Probe /></OfflineProvider>); });
  await settle(50);
  expect(header()).toBe('Synced');
});
afterEach(async () => {
  await act(async () => root.unmount());
  dom.cleanup();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe('the waiting count in the header', () => {
  it('rises when a row enters the queue, and falls when it leaves', async () => {
    const opId = await outbox.enqueue(purchase);
    await shows(1);
    expect(header()).toBe('1 to send');
    await outbox.removeOp(opId);
    await shows(0);
    expect(header()).toBe('Synced');
  });

  it('follows a row queued, and removed, in another tab', async () => {
    vi.resetModules();   // another tab: its own copy of the queue module, the same database
    const other = await import('../lib/offline/outbox.js');
    expect(other).not.toBe(outbox);
    other.setActiveOwner(SHOP);
    const opId = await other.enqueue(purchase);
    await shows(1);
    await other.removeOp(opId);
    await shows(0);
  });

  it('another shop\'s row in another tab does not count as this shop\'s', async () => {
    vi.resetModules();
    const other = await import('../lib/offline/outbox.js');
    other.setActiveOwner('shop-2');
    await other.enqueue(purchase);
    await vi.waitFor(async () => { await settle(10); expect(seen.ctx.keptOtherShop).toBe(1); }, { timeout: 2000 });
    expect(seen.ctx.pendingCount).toBe(0);
  });

  it('is not raised when the queue write fails', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const posted = vi.spyOn(BroadcastChannel.prototype, 'postMessage');
    // A function cannot be stored: the write is refused as a whole.
    await expect(outbox.enqueueAll([purchase, { ...purchase, payload: { f: () => {} } }])).rejects.toMatchObject({ code: 'LOCAL_WRITE_FAILED' });
    await settle();
    expect(posted).not.toHaveBeenCalled();
    expect(seen.ctx.pendingCount).toBe(0);
    expect(header()).toBe('Synced');
  });

  it('a browser that cannot announce it still queues and removes the row', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    vi.stubGlobal('BroadcastChannel', class { constructor() { throw new Error('not allowed'); } });
    const opId = await outbox.enqueue(purchase);
    expect(await db.count('outbox')).toBe(1);
    await outbox.removeOp(opId);
    expect(await db.count('outbox')).toBe(0);
  });
});
