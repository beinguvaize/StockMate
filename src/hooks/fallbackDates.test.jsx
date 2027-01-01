import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * A money entry saved without a date (loan payments and quotations never send
 * one; on the others the date box can be cleared) takes the shop's day,
 * Asia/Kolkata. The UTC day is the day before until 05:30.
 */
const sent = [];
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({
  supabase: { ...Object.fromEntries(['from', 'channel', 'removeChannel'].map((k) => [k, () => chain])), rpc: async (fn, params) => { sent.push([fn, params]); return { data: null, error: null }; } },
  restUpdate: vi.fn(),
  restRpc: async (fn, params) => { sent.push([fn, params]); return { data: null, error: null }; },
  restInsert: async (table, row) => { sent.push([table, row]); return { error: null }; },
}));
vi.mock('../lib/offline/hookAdapter', () => ({
  isElectron: () => false, readCacheThenRevalidate: async () => [],
  fetchWithCache: async () => ({ data: [] }), readFromServer: async () => [],
}));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));

globalThis.React = React;
const { useAccounts } = await import('./useAccounts.js');
const { usePurchases } = await import('./usePurchases.js');
const { useEstimates } = await import('./useEstimates.js');
const { default: RecurringInvoicesModal } = await import('../components/sales/RecurringInvoicesModal.jsx');

let dom; let root; let act;
beforeEach(async () => {
  sent.length = 0;
  vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-10T02:00:00+05:30') });
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); });

const run = async (useIt, call) => {
  let hook;
  const Probe = () => { hook = useIt('t1'); return null; };
  await act(async () => { root.render(<Probe />); });
  let res;
  await act(async () => { res = await call(hook); });
  expect(res?.error || null).toBe(null);
  return sent;
};
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const DAY = '2026-12-10';
const LOAN = { id: 'L1', type: 'LOAN', name: 'Van loan', loan_principal: 120000, loan_rate: 12, loan_tenure_months: 12, loan_start: '2026-11-01' };

describe('02:00 in India, no date given: that day, not the day before', () => {
  it('a new loan account', async () => {
    const [[, row]] = await run(useAccounts, (h) => h.createAccount({ name: 'Van loan', type: 'LOAN', loan_principal: 1000, loan_start: '' }));
    expect(row.loan_start).toBe(DAY);
  });
  it('a cash or bank entry', async () => {
    const [[, row]] = await run(useAccounts, (h) => h.addTxn({ account_id: 'C', direction: 'IN', amount: 5, date: '' }));
    expect(row.date).toBe(DAY);
  });
  it('a transfer, both sides', async () => {
    const [[, rows]] = await run(useAccounts, (h) => h.transfer({ from: 'C', to: 'B', amount: 5, date: '' }));
    expect(rows.map((r) => r.date)).toEqual([DAY, DAY]);
  });
  it('a loan payment (the server dates its interest expense the same)', async () => {
    const all = await run(useAccounts, (h) => h.payEMI({ loan: LOAN, fromAccountId: 'B', amount: 5000, key: 'k1' }));
    expect(all.map(([fn, p]) => [fn, p.p_date])).toEqual([['pay_loan_emi', DAY]]);
  });
  it('a supplier payment', async () => {
    const all = await run(usePurchases, (h) => h.paySupplier({ supplierId: 'S', amount: 5, date: '' }));
    expect(all.find(([fn]) => fn === 'settle_supplier_payment')[1].p_date).toBe(DAY);
  });
  it('a payment for one purchase', async () => {
    const all = await run(usePurchases, (h) => h.payPurchase({ supplierId: 'S', purchaseId: 'P', amount: 5, date: '' }));
    expect(all.find(([fn]) => fn === 'settle_purchase_payment')[1].p_date).toBe(DAY);
  });
  it('a quotation', async () => {
    const [[, row]] = await run(useEstimates, (h) => h.create({ client_name: 'Kaveri Caterers' }));
    expect(row.estimate_date).toBe(DAY);
  });
  it('a recurring invoice: the first date offered, and the earliest allowed', async () => {
    Object.defineProperty(window.Element.prototype, 'options', { configurable: true, get: () => [] });   // miniDom has no <select>
    await act(async () => { root.render(<RecurringInvoicesModal tenantId="t1" clients={[]} onClose={() => {}} />); });
    const start = walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && /new|recurring/i.test(n.textContent))[0];
    await act(async () => { await props(start).onClick({ preventDefault() {}, stopPropagation() {} }); });
    const first = props(walk(dom.document.body, (n) => n.getAttribute?.('id') === 'rec-first')[0]);
    expect([first.value, first.min]).toEqual([DAY, DAY]);
  });
  it('a date that is given is kept', async () => {
    const [[, row]] = await run(useAccounts, (h) => h.addTxn({ account_id: 'C', direction: 'IN', amount: 5, date: '2026-12-01' }));
    expect(row.date).toBe('2026-12-01');
  });
});
