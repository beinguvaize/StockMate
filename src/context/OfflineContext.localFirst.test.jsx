import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * When OfflineProvider starts the sync engine, on the web.
 *
 * OfflineProvider mounts before the shop is known. It used to ask
 * localFirstEnabled() once, at mount, and on the web that was the "no shop"
 * answer (false): the engine, its online listener and the waiting-count timer
 * never started for a web shop in the rollout, so a bill saved offline was
 * never sent when the connection came back.
 *
 * Uses the REAL mode.js; the engine is a recorder.
 */

const DEMO_ID = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const OTHER = 'shop-not-in-rollout';

const calls = [];
vi.mock('../lib/offline/syncEngine.js', () => ({
  startSync: (_cb, opts) => { calls.push(['start', opts?.intervalMs ?? 0]); },
  stopSync: () => { calls.push(['stop']); },
  syncNow: vi.fn(async () => null),
  getSyncing: () => false,
  AUTO_SYNC_INTERVAL_MS: 600000,
}));
vi.mock('../lib/supabase.js', () => ({ probeConnectivity: async () => true, CONNECTIVITY_CHECK_EVENT: 'x' }));
vi.mock('../lib/connectivityMonitor.js', () => ({ createConnectivityMonitor: () => ({ start() {}, stop() {} }) }));
const summary = vi.fn(async () => ({ mine: 0, mineFailed: 0, mineFailedBills: 0, otherShop: 0 }));
vi.mock('../lib/offline/outbox.js', () => ({ pendingCount: async () => 0, outboxSummary: () => summary() }));
vi.mock('../lib/offline/db.js', () => ({ persistStorage: async () => true }));

globalThis.React = React;

let dom; let root; let act; let mode;
const seen = {};
const flush = async () => { await act(async () => { await Promise.resolve(); await Promise.resolve(); }); };
const starts = () => calls.filter((c) => c[0] === 'start');
const stops = () => calls.filter((c) => c[0] === 'stop');

async function mount(userAgent, { savedAutoSync = null } = {}) {
  Object.defineProperty(globalThis, 'navigator', {
    value: { userAgent, platform: 'node', onLine: true, language: 'en' }, configurable: true, writable: true,
  });
  dom = installMiniDom();
  if (savedAutoSync != null) localStorage.setItem('ledgr.autoSync', savedAutoSync);
  ({ act } = await import('react'));
  mode = await import('../lib/offline/mode.js');
  mode.resetLocalFirst();
  const { createRoot } = await import('react-dom/client');
  const { OfflineProvider, useOffline } = await import('./OfflineContext.jsx');
  const Probe = () => { const v = useOffline(); React.useEffect(() => { seen.ctx = v; }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<OfflineProvider><Probe /></OfflineProvider>); });
}

beforeEach(() => {
  // Pins the listed-shops rule; 'every web shop' is pinned in mode.test.js.
  vi.stubEnv('VITE_LOCAL_FIRST_ALL', 'off');
  calls.length = 0;
  summary.mockClear();
});
afterEach(async () => {
  await act(async () => root.unmount());
  try { localStorage.removeItem('ledgr.autoSync'); } catch (_) { /* none */ }
  dom.cleanup();
  mode.resetLocalFirst();
  vi.resetModules();
});

describe('OfflineProvider on the web', () => {
  it('starts nothing before the shop is known, then starts (auto-sync on) when a rollout shop resolves late', async () => {
    await mount('Mozilla/5.0 Chrome/131');
    expect(starts()).toEqual([]);
    expect(summary).not.toHaveBeenCalled();

    // TenantProvider resolves the shop after this provider has mounted.
    mode.ensureLocalFirstFor(DEMO_ID);
    await flush();
    expect(starts()).toEqual([['start', 600000]]);   // the desktop default: auto-sync on
    expect(summary).toHaveBeenCalled();               // waiting count is read
    expect(seen.ctx.autoSync).toBe(true);
  });

  it('an ordinary web shop never starts the engine and keeps auto-sync off', async () => {
    await mount('Mozilla/5.0 Chrome/131');
    mode.ensureLocalFirstFor(OTHER);
    await flush();
    expect(starts()).toEqual([]);
    expect(seen.ctx.autoSync).toBe(false);
  });

  it('a shop switch out of the rollout stops it; back in starts it again', async () => {
    await mount('Mozilla/5.0 Chrome/131');
    mode.ensureLocalFirstFor(DEMO_ID);
    await flush();
    expect(starts()).toHaveLength(1);
    mode.ensureLocalFirstFor(OTHER);
    await flush();
    expect(stops().length).toBeGreaterThanOrEqual(1);
    expect(calls[calls.length - 1]).toEqual(['stop']);
    mode.ensureLocalFirstFor(DEMO_ID);
    await flush();
    expect(starts()).toHaveLength(2);
    expect(calls[calls.length - 1][0]).toBe('start');
  });

  it('a saved "auto-sync off" choice still wins', async () => {
    await mount('Mozilla/5.0 Chrome/131', { savedAutoSync: '0' });
    mode.ensureLocalFirstFor(DEMO_ID);
    await flush();
    expect(starts()).toEqual([['start', 0]]);
  });
});

describe('OfflineProvider on the desktop: unchanged', () => {
  it('starts once at mount, auto-sync on, and a tenant resolving or changing does not restart it', async () => {
    await mount('Mozilla/5.0 Electron/30.0');
    expect(starts()).toEqual([['start', 600000]]);
    mode.ensureLocalFirstFor(DEMO_ID);
    await flush();
    mode.ensureLocalFirstFor(OTHER);
    await flush();
    expect(starts()).toHaveLength(1);
    expect(stops()).toEqual([]);
  });
});
