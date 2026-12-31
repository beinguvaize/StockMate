import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * Payment in, through the real usePeople: what is sent to the server for the
 * amount, "Paid by" and date the person chose, and what the page then says
 * about where the money went. Invented names only.
 */
const state = {};
const sent = [];
const notes = [];
const chain = () => {
  const q = new Proxy({}, { get: (_, k) => (k === 'then' ? (res, rej) => Promise.resolve({ data: [], error: null }).then(res, rej) : () => q) });
  return q;
};
vi.mock('../../lib/supabase', () => ({
  supabase: { from: () => chain(), rpc: () => chain(), auth: { getSession: async () => ({ data: {} }) } },
  restInsert: vi.fn(), restUpdate: vi.fn(),
  restRpc: async (fn, args) => { sent.push([fn, args]); return state.answer(args); },
}));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { state: 'Kerala' } }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => notes.push(m) }) }));
vi.mock('../../hooks/useSales', () => ({ useSales: () => state.sales }));
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({}) }));
vi.mock('../../lib/billSentFirst', () => ({ billSentFirst: async (id) => { state.waitedFor.push(id); return state.waitError; } }));

globalThis.React = React;
const { MemoryRouter } = await import('react-router-dom');
const { clearAllPending, clearPending, keepPending } = await import('../../lib/unsurePayments');
const { default: CreateDocument } = await import('./CreateDocument.jsx');

let dom; let root; let act;
beforeEach(async () => {
  sent.length = 0; notes.length = 0; clearAllPending();
  vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-10T10:00:00+05:30') });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  Object.assign(state, {
    waitError: null, waitedFor: [],
    answer: (a) => ({ data: { allocated: a.p_amount, unallocated: 0, payment_row_amount: a.p_amount, on_bills: [{ sale_id: 'S1', amount: a.p_amount }] }, error: null }),
    sales: {
      clients: [{ id: 'c1', name: 'Kaveri Caterers', state: 'Kerala' }], invoices: [], settleSale: vi.fn(async () => ({ error: null })),
      sales: [
        { id: 'S2', shopId: 'c1', date: '2026-12-03', totalAmount: 150, paidAmount: 0, paymentMethod: 'UPI', paymentStatus: 'UNPAID' },
        { id: 'S1', shopId: 'c1', date: '2026-12-01', totalAmount: 500, paidAmount: 200, paymentMethod: 'CASH', paymentStatus: 'PARTIAL' },
      ],
    },
  });
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); vi.restoreAllMocks(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const press = (el) => act(async () => { await props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
const button = (words) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === words);
const saveButton = () => find((n) => n.nodeName === 'BUTTON' && n.getAttribute('aria-disabled') != null);
const text = () => dom.document.body.textContent;
const settle = async ({ amount, method, date }) => {
  await act(async () => { root.render(<MemoryRouter initialEntries={['/documents/new?type=PAYMENT_IN&client=c1']}><CreateDocument /></MemoryRouter>); });
  await act(async () => { props(find((n) => n.getAttribute?.('id') === 'pay-in-amt')).onChange({ target: { value: String(amount) } }); });
  if (method) await press(button(method));
  if (date !== undefined) await act(async () => { props(find((n) => n.getAttribute?.('aria-label') === 'Date')).onChange({ target: { value: date } }); });
  await press(saveButton());
};
const payments = () => sent.filter(([fn]) => /^settle_/.test(fn));

describe('Payment in on a cash, UPI or bank bill', () => {
  it('sends the chosen "Paid by" and date, on the oldest open bill', async () => {
    await settle({ amount: 300, method: 'Bank', date: '2026-12-05' });
    expect(payments()).toHaveLength(1);
    expect(payments()[0]).toEqual(['settle_client_payment', expect.objectContaining({
      p_client_id: 'c1', p_amount: 300, p_method: 'BANK', p_date: '2026-12-05', p_bills: ['S1'],
    })]);
    expect(state.sales.settleSale).not.toHaveBeenCalled();
    expect(notes).toEqual(['Payment of ₹300.00 recorded']);
  });

  it('an emptied date is the shop\'s day', async () => {
    await settle({ amount: 300, date: '' });
    expect(payments()[0][1].p_date).toBe('2026-12-10');
  });

  it('a date that is not real: refused, nothing sent', async () => {
    await settle({ amount: 300, date: '0002-12-10' });
    expect(payments()).toEqual([]);
    expect(text()).toContain('The payment date is not a real date');
  });

  it('more than the bill\'s balance: says where each rupee went', async () => {
    state.answer = () => ({ data: { allocated: 450, unallocated: 50, payment_row_amount: 500, on_bills: [{ sale_id: 'S1', amount: 300 }, { sale_id: 'S2', amount: 150 }] }, error: null });
    await settle({ amount: 500 });
    expect(notes).toEqual(['Payment of ₹500.00 recorded: ₹300.00 on the oldest open bill, ₹150.00 on 1 other bill, ₹50.00 kept as an advance']);
  });

  it('an unclear answer: may have saved, Save is held, nothing called recorded', async () => {
    state.answer = () => ({ data: null, error: Object.assign(new Error('settle_client_payment failed (504)'), { status: 504 }) });
    await settle({ amount: 300, method: 'UPI' });
    expect(text()).toContain('It may have been saved');
    expect(props(saveButton()).disabled).toBe(true);
    expect(notes).toEqual([]);
  });

  it('tried again by another method, and the first try had saved: not called recorded', async () => {
    keepPending('t1', 'c1', { id: 'p1', amount: 300, method: 'CASH', date: '2026-12-10', checked: true });
    state.answer = () => ({ data: { duplicate: true, payment_row_amount: 300 }, error: null });
    await settle({ amount: 300, method: 'UPI' });
    expect(payments()[0][1]).toMatchObject({ p_id: 'p1', p_method: 'UPI' });
    expect(notes).toEqual([]);
    expect(text()).toContain('had already been saved, so this one was not recorded. If this was a second payment, record it again now.');
    state.answer = (a) => ({ data: { allocated: a.p_amount, unallocated: 0, payment_row_amount: a.p_amount }, error: null });
    await press(saveButton());
    expect(payments()).toHaveLength(2); expect(payments()[1][1].p_id).not.toBe('p1');
  });

  it('a bill this device has not sent yet: nothing is sent, and it says so', async () => {
    state.waitError = new Error('This bill is still being saved. Try again in a moment.');
    await settle({ amount: 300 });
    expect(state.waitedFor).toEqual(['S1']);
    expect(payments()).toEqual([]);
    expect(text()).toContain('This bill is still being saved');
  });

  it('unclear for another reason, with an earlier payment already checked: that one does not free the form', async () => {
    keepPending('t1', 'c1', { id: 'p1', amount: 50, method: 'CASH', date: '2026-12-09', checked: true });
    state.waitError = Object.assign(new Error('gateway timeout'), { status: 504 });
    await settle({ amount: 300 });
    expect(payments()).toEqual([]);
    expect(text()).toContain('gateway timeout'); expect(text()).not.toContain('The earlier payment of');
  });

  it('a bill not filed under this client is refused, not paid', async () => {
    state.sales.sales = [{ id: 'S9', clientId: 'c1', date: '2026-12-01', totalAmount: 500, paidAmount: 0, paymentMethod: 'CASH', paymentStatus: 'UNPAID' }];
    await settle({ amount: 300 });
    expect(payments()).toEqual([]);
    expect(state.sales.settleSale).not.toHaveBeenCalled();
    expect(text()).toContain('not filed under this client');
  });
});

describe('a payment without an answer holds payments, never a sale', () => {
  const src = { id: 'inv1', invoice_number: 'INV-1', client_id: 'c1', invoice_date: '2026-12-01', items: [{ productId: 'p1', name: 'Rice', qty: 2, rate: 100, taxRate: 5 }] };
  const mount = (to) => act(async () => { root.render(<MemoryRouter initialEntries={[to]}><CreateDocument /></MemoryRouter>); });
  beforeEach(() => { keepPending('t1', 'c1', { id: 'p1', amount: 300, method: 'CASH', date: '2026-12-10', bill: 'S1', error: new TypeError('Failed to fetch') }); });

  it('a sales invoice for that client is saved, with nothing said of the payment', async () => {
    state.sales.invoices = [src]; state.sales.placeSale = vi.fn(async () => ({ id: 'S-NEW' }));
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    expect(text()).toContain('Kaveri Caterers'); expect(text()).not.toContain('Check if it saved');
    expect(props(saveButton()).disabled).toBe(false);
    await press(saveButton());
    expect(state.sales.placeSale).toHaveBeenCalledTimes(1);
    expect(state.sales.placeSale.mock.calls[0][0].clientId).toBe('c1');
  });

  it('Payment in is held; the same page changed to a sales invoice is not', async () => {
    await mount('/documents/new?type=PAYMENT_IN&client=c1');
    expect(props(saveButton()).disabled).toBe(true);
    await press(button('Sales invoice'));
    expect(props(saveButton()).disabled).toBe(false); expect(text()).not.toContain('Check if it saved');
  });
});

describe('Payment in, left while the payment was on its way and opened again for the same client', () => {
  const PATH = '/documents/new?type=PAYMENT_IN&client=c1';
  const open = (key) => act(async () => { root.render(<MemoryRouter key={key} initialEntries={[PATH]}><CreateDocument /></MemoryRouter>); });
  const type = (v) => act(async () => { props(find((n) => n.getAttribute?.('id') === 'pay-in-amt')).onChange({ target: { value: v } }); });
  const held = () => props(saveButton()).disabled;
  const YES = { data: { allocated: 300, unallocated: 0, payment_row_amount: 300, on_bills: [{ sale_id: 'S1', amount: 300 }] }, error: null };
  const NO = { data: null, error: Object.assign(new Error('Month is closed'), { status: 400, code: 'P0001' }) };
  let answer;
  beforeEach(async () => {
    state.answer = () => new Promise((r) => { answer = (a) => act(async () => { r(a); await new Promise((go) => { setTimeout(go, 5); }); }); });
    await open('first'); await type('300');
    await act(async () => { props(saveButton()).onClick({ preventDefault() {}, stopPropagation() {} }); await new Promise((go) => { setTimeout(go, 5); }); });
    expect(payments()).toHaveLength(1);
    await open('again');
    expect(held()).toBe(true);
    expect(text()).toContain('It may already be saved');
    expect(button('Check if it saved')).toBeTruthy();
  });

  it.each([['saved', YES], ['refused', NO]])('it is %s: the form is free again, and says to look at the balance first', async (_n, a) => {
    await type('300');
    await answer(a);
    expect(notes).toHaveLength(1);
    expect(held()).toBe(false);
    expect(text()).not.toContain('It may already be saved');
    expect(text()).toContain('The earlier payment of ₹300 has its answer now. Look at the balance before you record another one.');
    expect(payments()).toHaveLength(1);
    state.answer = () => YES;
    await press(saveButton());
    expect(payments()).toHaveLength(2);
    expect(payments()[1][1].p_id).not.toBe(payments()[0][1].p_id);
  });

  it('its answer is lost: still held, with the check', async () => {
    await answer({ data: null, error: Object.assign(new Error('timeout'), { status: 504 }) });
    expect(held()).toBe(true);
    expect(button('Check if it saved')).toBeTruthy();
  });

  it('settled in another tab: free here too', async () => {
    const key = 'sm:unsure-payment:t1:c1';
    window.localStorage.removeItem(key);
    await act(async () => { window.dispatchEvent(Object.assign(new Event('storage'), { key, newValue: null })); });
    expect(held()).toBe(false);
  });

  it('another client\'s payment settled: this one stays held', async () => {
    keepPending('t1', 'c2', { id: 'p2', amount: 50, sending: true, at: Date.now() });
    await act(async () => { clearPending('t1', 'c2', 'p2'); });
    expect(held()).toBe(true);
  });
});
