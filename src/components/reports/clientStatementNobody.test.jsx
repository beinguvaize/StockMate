import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * The Client Statement report before a customer is chosen: it asks for the list
 * of customers and for nothing else. The real reader, on a played server.
 */
const srv = vi.hoisted(() => ({ asked: [], channels: [] }));
const ROWS = {
  clients: [{ id: 'C1', name: 'First' }, { id: 'C2', name: 'Second' }, { id: 'C3', name: 'Third' }],
  sales: [{ id: 'S1', shopId: 'C1', date: '2026-12-01', totalAmount: 500, paidAmount: 0, paymentStatus: 'PENDING' },
    // Made offline on the phone before the other one, and sent after it.
    { id: 'SAL-noon', shopId: 'C3', date: '2026-12-01', created_at: '2026-12-01T06:30:00Z', sold_at: null, totalAmount: 200, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING' },
    { id: 'SAL-early', shopId: 'C3', date: '2026-12-01', created_at: '2026-12-01T11:00:00Z', sold_at: '2026-12-01T03:30:00Z', totalAmount: 100, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING' }],
};
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => true }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../../lib/supabase', () => {
  const query = (table) => { const q = { table, eqs: {}, select: (cols) => { q.cols = cols.split(', '); return q; }, is: () => q, gte: () => q, lte: () => q, eq: (k, v) => { q.eqs[k] = v; return q; } }; return q; };
  const channel = (name) => { srv.channels.push(name.split('_t1_')[0]); const c = { on: () => c, subscribe: () => c }; return c; };
  return { supabase: { from: query, channel, removeChannel() {} } };
});
vi.mock('../../lib/pageOrder', () => ({ inPageOrder: (q) => q }));
vi.mock('../../lib/fetchAllPages', () => ({ fetchAllPages: async (build) => {
  const { table, eqs, cols } = build();
  srv.asked.push([table, eqs.client_id ?? eqs.shopId ?? null]);
  const data = (ROWS[table] || []).filter((r) => !('shopId' in eqs) || r.shopId === eqs.shopId)
    .map((r) => Object.fromEntries(Object.entries(r).filter(([k]) => cols.includes(k))));   // as the server: the columns asked for
  return { data, complete: true, error: null };
} }));
vi.mock('../../lib/saleReceipts', () => ({ readSaleReceipts: async () => [] }));
vi.mock('../../lib/rustcore/statementShadow', () => ({ shadowCustomerStatement() {} }));
vi.mock('./reportUtils', async (real) => ({ ...(await real()), presetRange: () => ({ start: '2026-12-01', end: '2026-12-31' }) }));
globalThis.React = React;

const OF_ONE = ['client_payments', 'client_refunds', 'invoices', 'sales', 'sales_returns'];
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];
const buttons = (n, out = []) => { for (const c of n.childNodes || []) { if (/^button$/i.test(c.nodeName)) out.push(c); buttons(c, out); } return out; };
let dom; let root; let refreshAll;
const click = (words) => act(async () => props(buttons(dom.container).find((b) => b.textContent.includes(words))).onClick());
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(srv, { asked: [], channels: [] });
  const { createRoot } = await import('react-dom/client');
  const { default: Report } = await import('./ClientStatementReport');
  ({ refreshNow: refreshAll } = await import('../../lib/refreshNow'));
  root = createRoot(dom.container);
  await act(async () => root.render(<Report />));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

it('opened, and refreshed: the customers only', async () => {
  expect(srv.asked).toEqual([['clients', null]]);
  expect(srv.channels).toEqual(['report_clients']);
  expect(dom.container.textContent).toContain('First');
  expect(dom.container.textContent).not.toMatch(/Reading the account|could not load/);
  await act(async () => { await refreshAll(); });
  expect(srv.asked).toEqual([['clients', null], ['clients', null]]);
});

it('a customer chosen: each list of theirs once, and the statement is there', async () => {
  srv.asked = [];
  await click('First');
  expect(srv.asked.sort()).toEqual(OF_ONE.map((t) => [t, 'C1']));
  expect(dom.container.textContent).toMatch(/Closing Balance₹500\.00 Dr/);
});

it('two bills of one day stand in the order they were made, also one made offline', async () => {
  await click('Third');
  expect(dom.container.textContent).toMatch(/Credit Sale #early.*Credit Sale #noon.*Closing Balance₹300\.00 Dr/);
});

it('"Change", then another: nothing is asked in between', async () => {
  await click('First'); srv.asked = [];
  await click('Change');
  expect(srv.asked).toEqual([]);
  await click('Second');
  expect(srv.asked.sort()).toEqual(OF_ONE.map((t) => [t, 'C2']));
  expect(dom.container.textContent).toContain('No data for selected period');
});

it('"Change", then refreshed: the customers only; the same customer again is read anew', async () => {
  const { ReportRefresh } = await import('./reportRefresh');
  const { default: Report } = await import('./ClientStatementReport');
  const readers = new Map();
  const group = { join: (k, read) => { readers.set(k, read); return () => readers.delete(k); }, alone() {}, setFailed() {} };
  // As RefreshTogether does after "Sync now".
  const syncNow = () => act(async () => { (await Promise.all([...readers.values()].map((r) => r()))).forEach((show) => show?.()); });
  await act(async () => root.render(<ReportRefresh.Provider value={group}><Report /></ReportRefresh.Provider>));
  await click('First');
  srv.asked = []; await syncNow();
  expect(srv.asked.sort()).toEqual([...OF_ONE, 'clients'].sort().map((t) => [t, t === 'clients' ? null : 'C1']));
  await click('Change');
  srv.asked = []; await syncNow();
  expect(srv.asked).toEqual([['clients', null]]);
  srv.asked = []; await act(async () => { await refreshAll(); });
  expect(srv.asked).toEqual([['clients', null]]);
  srv.asked = []; await click('First');
  expect(srv.asked.sort()).toEqual(OF_ONE.map((t) => [t, 'C1']));
  expect(dom.container.textContent).toMatch(/Closing Balance₹500\.00 Dr/);
});
