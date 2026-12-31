import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The "Sync now finished" signal the desktop Dashboard listens to.
 *
 * Fires after a manual Sync now that completed (the engine returned a
 * timestamp), with that timestamp. Not after a cycle that did not finish,
 * and not from the auto-sync timer (startSync's callback), so no page reads
 * more than it did before.
 */

const eng = { result: '2026-12-06T05:00:00Z', onComplete: null };
vi.mock('../lib/offline/syncEngine.js', () => ({
  startSync: (cb) => { eng.onComplete = cb; },
  stopSync: () => {},
  syncNow: vi.fn(async () => eng.result),
  getSyncing: () => false,
  AUTO_SYNC_INTERVAL_MS: 600000,
}));
vi.mock('../lib/supabase.js', () => ({ probeConnectivity: async () => true, CONNECTIVITY_CHECK_EVENT: 'x' }));
vi.mock('../lib/connectivityMonitor.js', () => ({ createConnectivityMonitor: () => ({ start() {}, stop() {} }) }));
vi.mock('../lib/offline/outbox.js', () => ({
  pendingCount: async () => 0,
  outboxSummary: async () => ({ mine: 0, mineFailed: 0, mineFailedBills: 0, otherShop: 0 }),
}));
vi.mock('../lib/offline/db.js', () => ({ persistStorage: async () => true }));
vi.mock('../lib/offline/hookAdapter.js', () => ({ isElectron: () => true }));
vi.mock('../lib/offline/mode.js', () => ({ localFirstEnabled: () => true, onLocalFirstChange: () => () => {} }));

globalThis.React = React;

let dom; let root; let act;
// The provider's value, as the last render saw it (set from an effect).
const seen = {};
beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { OfflineProvider, useOffline } = await import('./OfflineContext.jsx');
  const Probe = () => { const v = useOffline(); React.useEffect(() => { seen.ctx = v; }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<OfflineProvider><Probe /></OfflineProvider>); });
  eng.result = '2026-12-06T05:00:00Z';
});
afterEach(async () => {
  await act(async () => root.unmount());
  dom.cleanup();
  vi.useRealTimers();
});

describe('OfflineContext: Sync now finished', () => {
  it('tells listeners with the timestamp, and syncNow resolves to it', async () => {
    const fn = vi.fn();
    const off = seen.ctx.onSyncNowDone(fn);
    let ts;
    await act(async () => { ts = await seen.ctx.syncNow(); });
    expect(ts).toBe('2026-12-06T05:00:00Z');
    expect(fn).toHaveBeenCalledWith('2026-12-06T05:00:00Z');
    off();
    await act(async () => { await seen.ctx.syncNow(); });
    expect(fn).toHaveBeenCalledTimes(1);
  });

  it('a cycle that did not finish tells nobody and resolves to null', async () => {
    eng.result = null;
    const fn = vi.fn();
    seen.ctx.onSyncNowDone(fn);
    let ts = 'unset';
    await act(async () => { ts = await seen.ctx.syncNow(); });
    expect(ts).toBe(null);
    expect(fn).not.toHaveBeenCalled();
  });

  it('the auto-sync timer does not tell anyone', async () => {
    const fn = vi.fn();
    seen.ctx.onSyncNowDone(fn);
    await act(async () => { eng.onComplete?.('2026-12-06T05:10:00Z'); });
    expect(fn).not.toHaveBeenCalled();
  });

  it('one listener throwing does not stop the others', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const good = vi.fn();
    seen.ctx.onSyncNowDone(() => { throw new Error('boom'); });
    seen.ctx.onSyncNowDone(good);
    await act(async () => { await seen.ctx.syncNow(); });
    expect(good).toHaveBeenCalledTimes(1);
    expect(err).toHaveBeenCalled();   // logged, not swallowed
    err.mockRestore();
  });
});
