import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll, beforeEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Reads the shared store does not hold join the web top bar's Refresh now
 * (hooks/usePageRead, lib/refreshNow): the Dashboard's balances, KPIs and
 * P&L, the Day Book, the ledger, reports. Mounted for real (miniDom) against
 * a supabase stand-in that can be told to fail; the menu's answer must carry
 * the server's reason, and "Last updated" must only count reads that worked.
 */

const srv = { fail: null, calls: [] };
const answer = () => (srv.fail ? { data: null, error: { message: srv.fail } } : { data: [], error: null });
const chain = (table) => {
  srv.calls.push(table);
  const b = {};
  for (const m of ['select', 'is', 'eq', 'gt', 'lt', 'or', 'order', 'limit', 'range', 'in', 'gte', 'lte', 'neq', 'not']) b[m] = () => b;
  b.then = (res, rej) => Promise.resolve(answer()).then(res, rej);
  return b;
};
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: (t) => chain(t),
    rpc: async (fn) => {
      srv.calls.push(fn);
      if (srv.fail) return { data: null, error: { message: srv.fail } };
      if (fn === 'get_account_balances') return { data: { cash_balance: 10 }, error: null };
      if (fn === 'get_supplier_owed') return { data: { total: 0, count: 0, owing: [] }, error: null };
      if (fn === 'get_dashboard_kpis') return { data: { today_sales: 1 }, error: null };
      return { data: [{ net_profit: 1 }], error: null };
    },
    channel: () => ({ on() { return this; }, subscribe() { return this; } }),
    removeChannel: () => {},
  },
  invalidateRequestShare: () => {},
}));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../lib/offline/hookAdapter', () => ({
  isElectron: () => false,
  fetchWithCache: async (_t, q) => { const r = await q(); return { data: r.data || [], error: r.error || null }; },
}));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

let dom; let root; let act; let pageReads;
let hooks;

beforeAll(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ pageReads } = await import('../lib/refreshNow'));
  hooks = {
    balances: (await import('./useDashboardReads')).useDashboardBalances,
    kpis: (await import('./useDashboardKpis')).useDashboardKpis,
    pl: (await import('../components/reports/usePLRanged')).default,
    dayBook: (await import('./useDayBookData')).useDayBookData,
    report: (await import('../components/reports/useReportData')).default,
  };
  root = createRoot(dom.container);
});
afterAll(() => { try { act(() => root.unmount()); } catch (_) { /* gone */ } dom.cleanup(); });
beforeEach(async () => {
  srv.fail = null; srv.calls.length = 0;
  (await import('./useDashboardKpis')).__resetDashboardKpis();
  await act(async () => { root.render(null); });
});

const settle = () => act(async () => { for (let i = 0; i < 5; i++) await new Promise((r) => setTimeout(r, 5)); });
// Refresh now runs outside act(): it waits for the hooks' own reports, which
// act() would hold back until its callback ends. The real scheduler runs them.
const run = async () => {
  globalThis.IS_REACT_ACT_ENVIRONMENT = false;
  try { return await pageReads.run(); } finally { globalThis.IS_REACT_ACT_ENVIRONMENT = true; }
};

function Page({ which }) {
  if (which === 'balances') hooks.balances('t1', '2026-12-06');
  if (which === 'kpis') hooks.kpis('t1');
  if (which === 'pl') hooks.pl('2026-12-01', '2026-12-06');
  if (which === 'dayBook') hooks.dayBook('t1', '2026-12-06');
  if (which === 'report') hooks.report({ table: 'sales' });
  return null;
}

describe.each([
  ['balances', 'get_account_balances'],
  ['kpis', 'get_dashboard_kpis'],
  ['pl', 'get_pl_ranged'],
  ['dayBook', 'sales'],
  ['report', 'sales'],
])('%s', (which, call) => {
  it('re-reads on Refresh now and counts towards Last updated', async () => {
    await act(async () => { root.render(<Page which={which} />); });
    await settle();
    expect(pageReads.readAt()).not.toBeNull();
    srv.calls.length = 0;
    expect(await run()).toEqual({ ok: true, error: null });
    expect(srv.calls).toContain(call);
  });

  it('a failed read comes back with the server\'s reason', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    await act(async () => { root.render(<Page which={which} />); });
    await settle();
    const before = pageReads.readAt();
    srv.fail = 'permission denied for this read';
    const res = await run();
    expect(res.ok).toBe(false);
    expect(res.error).toBe('permission denied for this read');
    expect(pageReads.readAt()).toBe(before);   // a failure never moves Last updated
    err.mockRestore(); warn.mockRestore();
  });
});

it('a screen that closes leaves Refresh now', async () => {
  await act(async () => { root.render(<Page which="balances" />); });
  await settle();
  await act(async () => { root.render(null); });
  srv.calls.length = 0;
  await run();
  expect(srv.calls).toEqual([]);
  expect(pageReads.readAt()).toBeNull();
});
