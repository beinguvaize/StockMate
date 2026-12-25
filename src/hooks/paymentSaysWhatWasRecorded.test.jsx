import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll, beforeEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The bill on screen can be behind the server (paid on another till a moment
 * ago). The server then records less than was typed, or nothing, and answers
 * success. The page must say so: the money is in the cashier's hand.
 * The real hook, Sales list and invoice actions; only the server is played.
 */
const T = 't1';
const server = { sales: [], answer: null, sent: [] };
const chain = (table) => {
  const b = new Proxy({}, { get: (_, k) => (k === 'then'
    ? (ok, no) => Promise.resolve({ data: table === 'sales' ? server.sales : [], error: null }).then(ok, no) : () => b) });
  return b;
};
vi.mock('../lib/supabase', () => ({
  supabase: { from: (t) => chain(t), rpc: async () => ({ data: null, error: null }), channel: () => ({ on() { return this; }, subscribe() { return this; } }), removeChannel() {} },
  restRpc: async (fn, params) => { server.sent.push([fn, params]); return { data: server.answer, error: null }; },
  restInsert: async () => ({ error: null }), restUpdate: async () => ({ error: null }),
}));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));

let dom; let root; let act; let M; let toasts; const seen = {};
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const box = () => walk(dom.document.body, (n) => n.getAttribute?.('id') === 'settle-amt')[0];

beforeAll(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  M = {
    ...await import('./useSales'), ...await import('react-router-dom'), ...await import('../components/invoices/useInvoiceActions'),
    InvoiceList: (await import('../pages/sales/components/InvoiceList.jsx')).default,
  };
  root = createRoot(dom.container);
});
afterAll(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });
beforeEach(() => { globalThis.alert = vi.fn(); toasts = []; server.sent = []; });

const BILL = { id: 'SAL-1', tenant_id: T, shopId: 'c1', date: '2026-12-10', created_at: '2026-12-10T06:00:00Z', totalAmount: 300, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING', items: [] };
const WALKIN = { ...BILL, shopId: null, paymentMethod: 'CASH' };
const notify = (...a) => toasts.push(a);
function Screen() {
  const hook = M.useSales(T, { plan: 'PRO' });
  const actions = M.useInvoiceActions({ recordInvoicePayment: hook.recordInvoicePayment, notify });
  React.useEffect(() => { seen.sales = hook.sales; seen.actions = actions; });
  return hook.sales.length ? <M.MemoryRouter><M.InvoiceList sales={hook.sales} clients={[]} onSettle={hook.settleSale} initialDetailId="SAL-1" /></M.MemoryRouter> : null;
}
const open = async (bill) => {
  server.sales = [bill];
  await act(async () => { root.render(null); });
  await act(async () => { root.render(<Screen />); });
  await vi.waitFor(async () => { await act(async () => {}); expect(seen.sales).toHaveLength(1); });
};
const settle = async (bill, amount, answer) => {
  await open(bill);
  server.answer = answer;
  await act(async () => { props(box()).onChange({ target: { value: String(amount) } }); });
  const press = walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && n.textContent.trim() === 'Record payment')[0];
  await act(async () => { await props(press).onClick({ preventDefault() {}, stopPropagation() {} }); });
  expect(server.sent.map(([fn]) => fn)).toEqual(['settle_sale_payment']);
  return globalThis.alert.mock.calls.map(([m]) => m);
};
const answered = (o) => ({ sale_id: 'SAL-1', paid_amount: 300, outstanding: 0, status: 'PAID', ...o });

describe('Sales, Record payment on a bill', () => {
  it('already paid: nothing more was recorded, money back only if it was paid twice', async () => {
    expect(await settle(BILL, 300, answered({ recorded: 0, payment_id: null })))
      .toEqual(['This bill was already paid, so nothing more was recorded. If the customer paid you twice, give ₹300.00 back.']);
  });
  it('part of it: what was recorded, and what was not', async () => {
    expect(await settle(BILL, 300, answered({ recorded: 100, payment_id: 'CP' })))
      .toEqual(['Only ₹100.00 more was recorded: that was all this bill still owed. If the customer gave you ₹300.00 on top of what was already recorded, give ₹200.00 back.']);
  });
  it('all of it: no message, as before', async () => {
    expect(await settle(BILL, 300, answered({ recorded: 300, payment_id: 'CP' }))).toEqual([]);
  });
  it('a walk-in bill, where the server does not say how much: warns when the bill moved', async () => {
    const [said] = await settle(WALKIN, 100, answered({}));
    expect(said).toMatch(/^This bill is now fully paid, but ₹200\.00 should still have been due/);
    expect(said).toMatch(/may not have been recorded/);
  });
  it('a walk-in bill, paid as expected: no message', async () => {
    expect(await settle(WALKIN, 100, answered({ paid_amount: 100, outstanding: 200, status: 'PARTIAL' }))).toEqual([]);
    server.sent = [];
    expect(await settle(WALKIN, 300, answered({}))).toEqual([]);
  });
});

describe('Invoices, Record payment', () => {
  const INV = { id: 'INV-SAL-1', invoice_number: 'INV/7', sale_id: 'SAL-1', client_id: 'c1', grand_total: 300, paid_amount: 0, status: 'ISSUED' };
  const record = async (bill, amount, answer) => {
    await open(bill);
    server.answer = answer;
    let res;
    await act(async () => { res = await seen.actions.recordPayment({ ...INV, client_id: bill.shopId }, amount); });
    expect(res.ok).toBe(true);
    return toasts;
  };
  const receipt = (onBills, unallocated, o = {}) => ({ allocated: 300 - unallocated, unallocated, payment_row_amount: 300, payment_id: 'p', on_bills: onBills, ...o });

  it('all on this bill: recorded on it', async () => {
    expect((await record(BILL, 300, receipt([{ sale_id: 'SAL-1', amount: 300 }], 0)))[0].slice(0, 2))
      .toEqual(['Payment of ₹300.00 recorded on INV/7', 'success']);
  });
  it('already paid: recorded for the customer, and where it really went; the message stays up', async () => {
    const [[said, type, stays]] = await record(BILL, 300, receipt([{ sale_id: 'SAL-9', amount: 120 }], 180));
    expect(said).toBe("INV/7 was already paid. ₹300.00 was recorded for the customer instead: ₹120.00 on 1 other bill, ₹180.00 as an advance. If the customer paid you only once, delete that receipt. If they paid twice and want it back, give it back and delete that receipt.");
    expect([type, stays]).toEqual(['error', 0]);
  });
  it('part on this bill', async () => {
    const [[said]] = await record(BILL, 300, receipt([{ sale_id: 'SAL-1', amount: 100 }], 200));
    expect(said).toBe('Only ₹100.00 was still due on INV/7. ₹200.00 was recorded for the customer instead: ₹200.00 as an advance. If the customer did not give ₹200.00 extra, or wants it back, change this receipt to ₹100.00. Do not delete it.');
  });
  it('a resend whose receipt is gone: nothing was recorded now', async () => {
    const [[said, type]] = await record(BILL, 300, { duplicate: true, allocated: 0, unallocated: 0, payment_row_amount: 0 });
    expect(said).toMatch(/^Nothing was recorded on INV\/7/);
    expect(type).toBe('error');
  });
  it('a walk-in bill that moved', async () => {
    const [[said, type]] = await record(WALKIN, 100, answered({}));
    expect(said).toMatch(/may not have been recorded/);
    expect(type).toBe('error');
  });
});
