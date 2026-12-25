import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * An open report reads its rows again once after the button "Sync now", as the
 * Dashboard does, and not after the automatic sync or once it is closed. The real
 * OfflineContext, on a played sync engine and server.
 */
const eng = vi.hoisted(() => ({ result: null, onComplete: null }));
const srv = vi.hoisted(() => ({ asked: [], rows: [] }));
vi.mock('../../lib/offline/syncEngine.js', () => ({
  startSync: (cb) => { eng.onComplete = cb; }, stopSync: () => {}, getSyncing: () => false,
  syncNow: async () => eng.result, AUTO_SYNC_INTERVAL_MS: 600000,
}));
vi.mock('../../lib/connectivityMonitor.js', () => ({ createConnectivityMonitor: () => ({ start() {}, stop() {} }) }));
vi.mock('../../lib/offline/outbox.js', () => ({
  pendingCount: async () => 0, outboxSummary: async () => ({ mine: 0, mineFailed: 0, mineFailedBills: 0, otherShop: 0 }),
}));
vi.mock('../../lib/offline/db.js', () => ({ persistStorage: async () => true }));
vi.mock('../../lib/offline/hookAdapter.js', () => ({ isElectron: () => true }));
vi.mock('../../lib/offline/mode.js', async (real) => ({ ...(await real()), localFirstEnabled: () => true, onLocalFirstChange: () => () => {} }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({}) }, probeConnectivity: async () => true, CONNECTIVITY_CHECK_EVENT: 'x' }));
vi.mock('../../lib/pageOrder', () => ({ inPageOrder: (q) => q }));
vi.mock('../../lib/fetchAllPages', () => ({
  fetchAllPages: async (_q, { label }) => { srv.asked.push(label); return { data: srv.rows, complete: true, error: null }; },
}));
globalThis.React = React;

let dom; let root; let ctx; let shown; let setOpen;
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(srv, { asked: [], rows: [{ id: 1 }] }); eng.result = '2026-12-06T05:00:00Z'; shown = [];
  const { createRoot } = await import('react-dom/client');
  const { OfflineProvider, useOffline } = await import('../../context/OfflineContext.jsx');
  const { default: useReportData } = await import('./useReportData');
  const { default: RefreshTogether } = await import('./RefreshTogether');
  const Report = () => {
    const sales = useReportData({ table: 'suppliers', select: 'id', filters: {} });
    const refunds = useReportData({ table: 'client_refunds', select: 'id', filters: {} });
    React.useEffect(() => { shown.push([sales.loading, sales.data.length, refunds.data.length]); });
    return null;
  };
  const Page = () => {
    const v = useOffline();
    const [open, set] = React.useState(true);
    React.useEffect(() => { ctx = v; setOpen = set; }, [v]);
    return <RefreshTogether>{open ? <Report /> : null}</RefreshTogether>;
  };
  root = createRoot(dom.container);
  await act(async () => root.render(<OfflineProvider><Page /></OfflineProvider>));
  srv.asked = []; shown = [];
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

it('the button: each list once, and the new rows are shown without a loading state', async () => {
  srv.rows = [{ id: 1 }, { id: 2 }];
  await act(async () => { await ctx.syncNow(); });
  expect(srv.asked.sort()).toEqual(['client_refunds', 'suppliers']);
  expect(shown.at(-1)).toEqual([false, 2, 2]);
  expect(shown.some(([loading]) => loading)).toBe(false);
});

it('the automatic sync, and a sync that did not finish: nothing is read', async () => {
  await act(async () => { eng.onComplete('2026-12-06T05:10:00Z'); });
  eng.result = null;
  await act(async () => { await ctx.syncNow(); });
  expect(srv.asked).toEqual([]);
});

it('a closed report reads nothing', async () => {
  await act(async () => setOpen(false));
  await act(async () => { await ctx.syncNow(); });
  expect(srv.asked).toEqual([]);
});
