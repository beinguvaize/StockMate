import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import 'fake-indexeddb/auto';
import { installMiniDom } from '../test/miniDom.js';
import { syncControlView, SEND_SOON_MS } from '../lib/offline/syncLabels.js';

/**
 * An ordinary sale does not turn the header amber while it is on its way.
 *
 * A bill is kept on the device first and sent 3 s after the last one, so every
 * online sale waits a moment. Anything else that waits is said at once. The
 * real queue and the real provider; the clock is the test's.
 */

const app = vi.hoisted(() => ({ desktop: false }));
vi.mock('../lib/offline/syncEngine.js', () => ({
  startSync: () => {}, stopSync: () => {}, syncNow: async () => null, getSyncing: () => false, AUTO_SYNC_INTERVAL_MS: 600000,
}));
vi.mock('../lib/supabase.js', () => ({ probeConnectivity: async () => true, CONNECTIVITY_CHECK_EVENT: 'x' }));
vi.mock('../lib/connectivityMonitor.js', () => ({ createConnectivityMonitor: () => ({ start() {}, stop() {} }) }));
vi.mock('../lib/offline/hookAdapter.js', () => ({ isElectron: () => app.desktop }));
vi.mock('../lib/offline/mode.js', () => ({ localFirstEnabled: () => true, onLocalFirstChange: () => () => {} }));

globalThis.React = React;

const sale = (id) => [
  { table: 'process_sale', type: 'rpc', payload: { p_id: id } },
  { table: 'sales', type: 'update', payload: { id, amount_received: 500 } },
];
const purchase = { table: 'process_purchase', type: 'rpc', payload: { p_id: 'p1' } };
let dom; let root; let act; let outbox;
const seen = {};
const header = (online = true) => syncControlView({ ...seen.ctx, online, syncing: false }).label;
/** Let the queue, the message and the render finish; the test's clock stands still. */
const settle = () => act(async () => { for (let i = 0; i < 40; i += 1) await new Promise((r) => { globalThis.setImmediate(r); }); });
const pass = async (ms) => { await act(async () => { vi.advanceTimersByTime(ms); }); await settle(); };
const queue = async (ops) => { const ids = await outbox.enqueueAll(ops); await settle(); return ids; };

beforeEach(async () => {
  app.desktop = false;
  vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval'], now: Date.UTC(2026, 11, 25, 6) });
  vi.resetModules();
  dom = installMiniDom();
  await (await (await import('../lib/offline/db.js')).getDb()).clear('outbox');
  outbox = await import('../lib/offline/outbox.js');
  outbox.setActiveOwner('shop-1');
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { OfflineProvider, useOffline } = await import('./OfflineContext.jsx');
  const Probe = () => { const v = useOffline(); React.useEffect(() => { seen.ctx = v; }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<OfflineProvider><Probe /></OfflineProvider>); });
  await settle();
  expect(header()).toBe('Synced');
});
afterEach(async () => {
  await act(async () => root.unmount());
  dom.cleanup();
  vi.useRealTimers();
});

describe('the header while a sale is on its way', () => {
  it('stays "Synced" from the sale until it is sent, and the count is still right', async () => {
    const ids = await queue(sale('S1'));
    expect([header(), seen.ctx.pendingCount]).toEqual(['Synced', 2]);
    await pass(3500);
    expect(header()).toBe('Synced');
    for (const id of ids) await outbox.removeOp(id);
    await settle();
    expect([header(), seen.ctx.pendingCount]).toEqual(['Synced', 0]);
    await pass(60000);
    expect(header()).toBe('Synced');
  });

  it('three sales 2 s apart, sent 3 s after the last', async () => {
    for (const id of ['S1', 'S2', 'S3']) { await queue(sale(id)); expect(header()).toBe('Synced'); if (id !== 'S3') await pass(2000); }
    await pass(3500);
    expect([header(), seen.ctx.pendingCount]).toEqual(['Synced', 6]);
  });

  it('not sent in time: it says so then, without waiting for the 10 s count', async () => {
    await queue(sale('S1'));
    await pass(SEND_SOON_MS - 1);
    expect(header()).toBe('Synced');
    await pass(1);
    expect(header()).toBe('2 to send');
  });

  it('a sale made while an older one still waits does not hide it', async () => {
    await queue(sale('S1'));
    await pass(SEND_SOON_MS);
    await queue(sale('S2'));
    expect(header()).toBe('4 to send');
  });
});

describe('what is said at once', () => {
  it('a sale made offline', async () => {
    await queue(sale('S1'));
    expect(header(false)).toBe('Offline · 1 bill waiting to send');
  });

  it('a sale whose first send failed', async () => {
    const [id] = await queue(sale('S1'));
    await outbox.bumpAttempts(id, { lastError: 'Failed to fetch', status: 'PENDING' });
    await settle();
    expect(header()).toBe('2 to send');
  });

  it('a sale the server refused', async () => {
    const [id] = await queue(sale('S1'));
    await outbox.bumpAttempts(id, { lastError: 'no', status: 'FAILED' });
    await settle();
    expect(header()).toBe('1 bill not sent');
  });

  it('a purchase in a browser: it is queued only after the server gave no answer', async () => {
    await queue([purchase]);
    expect(header()).toBe('1 to send');
  });

  it('a purchase in a browser, beside a sale on its way', async () => {
    await queue(sale('S1'));
    await queue([purchase]);
    expect(header()).toBe('3 to send');
  });
});

it('the desktop app queues every row first, a purchase too: on its way like a sale', async () => {
  app.desktop = true;
  await queue([purchase]);
  expect([header(), seen.ctx.pendingCount]).toEqual(['Synced', 1]);
  await pass(SEND_SOON_MS);
  expect(header()).toBe('1 to send');
});

it('a row whose time is ahead of the clock (it was set back) is not taken for a new one', async () => {
  await queue(sale('S1'));
  vi.setSystemTime(Date.now() - 3600000);
  await act(async () => { await seen.ctx.refreshPendingCount(); });
  expect(header()).toBe('2 to send');
});
