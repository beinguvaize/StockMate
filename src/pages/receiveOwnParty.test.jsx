import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

/**
 * What was typed on one client's account or one invoice belongs to it, and goes when the page
 * shows another. Real pages and dialogs; the hooks are stand-ins.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({ people: {}, sales: {} }));
const nothing = () => { const c = new Proxy(() => c, { get: (_t, k) => (k === 'then' ? (ok, no) => Promise.resolve({ data: [], error: null }).then(ok, no) : () => c) }); return c; };
vi.mock('../lib/supabase', () => ({ supabase: { from: nothing, rpc: nothing }, restRpc: async () => ({ data: null, error: null }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, isOwner: true, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (...a) => S.notices.push(a[0]) }) }));
vi.mock('../lib/clientRefundApi', () => ({
  readClientRefunds: async () => ({ rows: [], error: null }), readCanRefund: async () => true, readRefundLimit: async () => ({ limit: 900 }),
  refundClientCredit: async (f) => { S.refunds.push(f); return S.refundAnswer || { success: true }; }, deleteClientRefund: async () => ({ success: true }),
}));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => S.people }));
vi.mock('../hooks/useSales', () => ({ useSales: () => S.sales }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (test, el = document.body, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); find(test, c, out); } } return out; };
let dom; let root;
const ev = { preventDefault() {}, stopPropagation() {} };
const button = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const pressFirst = (re) => act(async () => { await props(find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent))[0]).onClick(ev); });
const press = (re) => act(async () => { await props(button(re)).onClick(ev); });
const box = (id) => find((p) => p.id === id)[0];
const type = (id, v) => act(async () => props(box(id)).onChange({ target: { value: v } }));
const submit = (id) => act(async () => { await find((p, el) => el.nodeName === 'FORM' && find((q) => q.id === id, el).length).map(props)[0].onSubmit(ev); });
const go = (to) => act(async () => S.go(to));
const text = () => document.body.textContent;

const show = async (path, from, to, Page) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route, useNavigate } = await import('react-router-dom');
  const Go = () => { S.go = useNavigate(); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[from]}><Go /><Routes><Route path={path} element={<Page />} /></Routes></MemoryRouter>); });
  await go(to);
};

beforeEach(() => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  const clients = [{ id: 'c1', name: 'First Stores', outstanding_balance: 3000 }, { id: 'c2', name: 'Second Stores', outstanding_balance: 900 }];
  const inv = (id, client_id, total) => ({ id, invoice_number: id, client_id, sale_id: null, invoice_date: '2026-12-20', created_at: '2026-12-20T04:00:00Z', grand_total: total, paid_amount: 0, payment_status: 'UNPAID', items: [] });
  S.notices = []; S.refunds = []; S.refundAnswer = null;
  S.people = { clients, users: [], loading: false, recordClientPayment: vi.fn(async () => ({ success: true })), refetch: async () => {} };
  S.sales = { clients, sales: [], salesReturns: [], loading: false, invoices: [inv('INV-1', 'c1', 3000), inv('INV-2', 'c2', 900)], recordInvoicePayment: vi.fn(async () => ({})), refetch: async () => {} };
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe('the page shows another client', () => {
  const open = async () => show('/clients/settle/:id', '/clients/settle/c2', '/clients/settle/c1', (await import('./ClientSettlement.jsx')).default);

  it('an amount typed for the first is not there for the second', async () => {
    await open(); await type('acct-amount', '700'); await go(-1);
    expect(text()).toMatch(/Second Stores/);
    expect(props(box('acct-amount')).value).toBe('');
  });

  it('a payment waiting for "Confirm" is not recorded on the second', async () => {
    await open(); await type('acct-amount', '700'); await submit('acct-amount');
    expect(text()).toMatch(/from First Stores/);
    await go(-1);
    if (button(/^Confirm ₹/)) await press(/^Confirm ₹/);
    expect(S.people.recordClientPayment).not.toHaveBeenCalled();
  });

  it('a payment already sent and refused is said with the first one\'s name, and not on the second one\'s page', async () => {
    let come; S.people.recordClientPayment = vi.fn(() => new Promise((r) => { come = () => r({ success: false, cause: { code: 'P0001', status: 400, message: 'the day is closed' } }); }));
    await open(); await type('acct-amount', '700'); await submit('acct-amount');
    act(() => { props(button(/^Confirm ₹/)).onClick(ev); });
    await go(-1); await act(async () => come());
    expect(text()).not.toMatch(/the day is closed/);
    expect(S.notices.join('|')).toMatch(/First Stores.*the day is closed/);
  });
});

describe('the page shows another client with credit', () => {
  const open = async () => {
    S.people.clients.forEach((c) => { c.outstanding_balance = -900; });
    await show('/clients/settle/:id', '/clients/settle/c2', '/clients/settle/c1', (await import('./ClientSettlement.jsx')).default);
    await act(async () => { await new Promise((r) => { setTimeout(r, 20); }); });
    await press(/^\s*Pay back credit/); await act(async () => { await new Promise((r) => { setTimeout(r, 20); }); }); await type('payback-amount', '700');
  };

  it('"Pay back credit" typed for the first is not paid to the second', async () => {
    await open(); await go(-1);
    if (button(/^Pay back ₹700/)) await press(/^Pay back ₹700/);
    expect(S.refunds).toEqual([]);
    expect(box('payback-amount')).toBeFalsy();
  });

  it('one already sent that gets no answer is said with the first one\'s name', async () => {
    let come; S.refundAnswer = new Promise((r) => { come = () => r({ error: new TypeError('Failed to fetch') }); });
    await open();
    act(() => { props(button(/^Pay back ₹700/)).onClick(ev); });
    await go(-1); await act(async () => come());
    expect(S.refunds).toEqual([expect.objectContaining({ clientId: 'c1', amount: 700 })]);
    expect(S.notices.join('|')).toMatch(/^Refund of ₹700.00 to First Stores: .*may have been saved: look at their account/);
  });
});

describe('the page shows another invoice', () => {
  const open = async () => show('/invoices/:invoiceId', '/invoices/INV-2', '/invoices/INV-1', (await import('./invoices/InvoiceDetail.jsx')).default);

  it('an amount typed in "Record payment" for the first is not recorded on the second', async () => {
    await open(); await pressFirst(/^Record payment/); await type('rp-amount', '700'); await go(-1);
    expect(text()).toMatch(/INV-2/);
    if (box('rp-amount')) await submit('rp-amount');
    expect(S.sales.recordInvoicePayment).not.toHaveBeenCalled();
  });

  it('a payment already sent and refused is said with the first one\'s number', async () => {
    let come; S.sales.recordInvoicePayment = vi.fn(() => new Promise((r) => { come = () => r({ error: { code: 'P0001', status: 400, message: 'the day is closed' } }); }));
    await open(); await pressFirst(/^Record payment/); await type('rp-amount', '700');
    act(() => { props(find((_p, el) => el.nodeName === 'BUTTON' && /^Record ₹700/.test(el.textContent)).at(-1)).onClick(ev); });
    await go(-1); await act(async () => come());
    expect(text()).not.toMatch(/the day is closed/);
    expect(S.notices.join('|')).toMatch(/INV-1.*the day is closed/);
  });
});
