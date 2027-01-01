import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { pinClock } from '../test/pinClock.js';

// The rows below are dated December 2026; the ledger opens on "this month".
pinClock();

/**
 * One pay dialog is one payment: a Pay behind it (Tab reaches the page) neither starts it
 * again nor changes whose payment it is, also while the payment is on its way.
 * Real pages and dialogs, usePurchases and usePeople; the server and the lists are stand-ins.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
const rowsOf = {
  suppliers: () => [{ id: 'sup', tenant_id: 't1', name: 'First Traders', balance: 0 }, { id: 'sup2', tenant_id: 't1', name: 'Second Traders', balance: 0 }],
  purchases: () => ['sup', 'sup2'].map((sup, i) => ({ id: `B${i + 1}`, bill_id: `B${i + 1}`, bill_no: `N-${i + 1}`, tenant_id: 't1', supplier_id: sup, supplier_name: i ? 'Second Traders' : 'First Traders', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 })),
  supplier_payments: () => [{ id: 'SUPP-A1X', tenant_id: 't1', supplier_id: 'sup2', supplier_name: 'Second Traders', purchase_id: null, amount: 70, date: '2026-12-21', created_at: '2026-12-21T10:00:00Z', payment_method: 'CASH' }],
};
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    let one = false;
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => Promise.resolve({ data: one ? null : rowsOf[table]?.() || [], error: null }).then(ok, no);
      if (k === 'maybeSingle') return () => { one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return {
    supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => {
      if (!/settle_/.test(fn)) return { data: null, error: null };
      S.sent.push({ fn, ...p });
      if (S.slow) await S.slow;
      return { data: null, error: null };
    },
  };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => false, outboxEnabled: () => false }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (test, el = document.body, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); find(test, c, out); } } return out; };
let dom; let root;
const button = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const wait = async (ms = 60) => { const end = Date.now() + ms; while (Date.now() < end) await act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }); };
const press = (re) => act(async () => { await props(button(re)).onClick({ stopPropagation() {}, preventDefault() {} }); });
const box = () => find((p) => p.id === 'pay-amount')[0];
const type = (v) => act(async () => props(box()).onChange({ target: { value: v } }));
const text = () => document.body.textContent;
const go = async (to) => { await act(async () => S.go(to)); await wait(); };

vi.mock('../components/suppliers/SupplierWorkspace', () => ({ default: (p) => { S.list = p; return null; } }));
vi.mock('./purchases/components/BillRegister', async (o) => { const { default: Real } = await o(); return { default: (p) => { S.register = p; return <Real {...p} />; } }; });
vi.mock('./purchases/components/BillDetailPanel', () => ({ default: (p) => { S.panel = p; return null; } }));
vi.mock('./purchases/components/BillEditForm', () => ({ default: () => { S.editing = true; return null; } }));
vi.mock('../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => S.inward }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => S.stock }));

/** The payment goes out and is not answered until the returned function is called. */
const slowPay = async (re) => {
  let answer; S.slow = new Promise((r) => { answer = r; });
  act(() => { props(button(re)).onClick({ stopPropagation() {}, preventDefault() {} }); }); await wait();
  expect(S.sent).toHaveLength(1);
  return async () => { S.slow = null; answer(); await wait(100); };
};

beforeEach(async () => {
  Object.assign(S, { sent: [], slow: null, notices: [], list: null, register: null, panel: null, editing: false, inward: { data: null, loading: false, refetch() {} }, stock: { products: [], inventoryLocations: [], loading: false } });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => root.unmount()); await new Promise((r) => { setTimeout(r, 60); }); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

const show = async (at, load) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route } = await import('react-router-dom');
  const { NotificationProvider } = await import('../context/NotificationContext');
  const { default: Page } = await load();
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[at]}><NotificationProvider><Routes>
    <Route path="/suppliers/ledger/:id" element={<Page />} /><Route path="*" element={<Page />} /></Routes></NotificationProvider></MemoryRouter>); });
  await wait(100);
};
const ALL = /^Record payment/; const LINE = /^Pay$/;

describe('the supplier ledger', () => {
  beforeEach(() => show('/suppliers/ledger/sup', () => import('./SupplierLedger.jsx')));

  it.each([['the whole supplier, then a bill line', ALL, LINE], ['a bill line, then the whole supplier', LINE, ALL]])('%s while the first is on its way: one payment', async (_n, first, behind) => {
    await press(first); await type('200');
    const answer = await slowPay(/^Pay ₹200/);
    await press(behind);
    expect(props(box()).value).toBe('200');
    const again = find((p, el) => el.nodeName === 'BUTTON' && /^Pay ₹/.test(el.textContent) && !p.disabled);
    expect(again).toEqual([]);
    await answer();
    expect(S.sent).toHaveLength(1); expect(box()).toBeFalsy();
    await press(behind); expect(box()).toBeTruthy();
  });
});

describe('the Suppliers list', () => {
  it('a Pay behind the dialog does not change the supplier under a typed amount', async () => {
    await show('/suppliers', () => import('./Suppliers.jsx'));
    const row = (id) => S.list.rows.find((r) => r.id === id);
    await act(async () => S.list.onPay(row('sup'))); await type('200');
    await act(async () => S.list.onPay(row('sup2')));
    await press(/^Pay ₹200/); await wait();
    expect(S.sent.map((p) => p.p_supplier_id)).toEqual(['sup']);
    await act(async () => S.list.onPay(row('sup2'))); expect(text()).toMatch(/Second Traders/);
  });
});

describe('the Purchases list', () => {
  it('the list and the bill panel do nothing while a pay dialog is open', async () => {
    await show('/purchases', () => import('./purchases/index.jsx'));
    const [one, two] = S.register.bills;
    expect(S.register.paying).toBe(false);
    await act(async () => S.register.onPay(one)); expect(S.register.paying).toBe(true);
    const due = props(box()).value; await type('200');
    await act(async () => { S.panel.onPay(two); S.panel.onEdit(two); S.panel.onReturn(two.lines[0]); S.panel.onDelete(two.lines[0]); });
    expect(due).toBe('500.00'); expect(props(box()).value).toBe('200'); expect(S.editing).toBe(false);
  });
});

describe('the real Purchases list, a payment on its way', () => {
  it.each(['e', 'r', 'Delete', 'p'])('%s on a bill\'s row behind the dialog: nothing opens over it, one payment', async (key) => {
    await show('/purchases', () => import('./purchases/index.jsx'));
    const list = find((p) => typeof p.onKeyDown === 'function' && p.role !== 'tablist').at(-1);
    const row = { dataset: { id: S.register.bills[0].id }, closest: () => row };
    const onRow = (k) => act(async () => props(list).onKeyDown({ target: row, key: k, preventDefault() {} }));
    await onRow('p'); await type('200');
    const answer = await slowPay(/^Record payment/);
    await onRow(key); await wait();
    expect(S.editing).toBe(false);
    expect(find((p) => p.role === 'dialog')).toHaveLength(1);
    expect(props(button(/^Recording/)).disabled).toBe(true);
    expect(props(button(/^Cancel/)).disabled).toBe(true);
    await answer();
    expect(S.sent.map((p) => p.p_amount)).toEqual([200]); expect(box()).toBeFalsy();
    await onRow('e'); expect(S.editing).toBe(true);
  });
});

describe('one invoice', () => {
  it('its dialog is not closed while the payment is on its way', async () => {
    const { createRoot } = await import('react-dom/client');
    const { default: RecordPaymentDialog } = await import('../components/invoices/RecordPaymentDialog.jsx');
    let answer; const onClose = vi.fn(); const onRecord = vi.fn(() => new Promise((r) => { answer = () => r({}); }));
    root = createRoot(dom.container);
    await act(async () => root.render(<RecordPaymentDialog invoice={{ id: 'I1', invoice_number: 'I-1', grand_total: 500, paid_amount: 0, sale_id: 'S1' }} onClose={onClose} onRecord={onRecord} />));
    act(() => { props(button(/^Record ₹500/)).onClick(); });
    await press(/^Cancel/);
    await act(async () => { for (const el of find((p) => p['aria-label'] === 'Close' || p['aria-hidden'] === 'true')) await props(el).onClick?.({}); });
    expect(onClose).not.toHaveBeenCalled();
    await act(async () => answer());
    expect(onClose).toHaveBeenCalledTimes(1); expect(onRecord).toHaveBeenCalledTimes(1);
  });

  it('its card and its dialog are not two payments at once', async () => {
    const { createRoot } = await import('react-dom/client');
    const { MemoryRouter, Routes, Route } = await import('react-router-dom');
    vi.resetModules();
    const record = vi.fn(() => new Promise(() => {}));
    vi.doMock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
    vi.doMock('../hooks/usePeople', () => ({ usePeople: () => S.people }));
    vi.doMock('../hooks/useSales', () => ({ useSales: () => S.sales }));
    S.people = { clients: [{ id: 'c1', name: 'First Stores', outstanding_balance: 500 }], users: [], loading: false };
    S.sales = { sales: [], salesReturns: [], loading: false, recordInvoicePayment: record, refetch: async () => {}, invoices: [{ id: 'I1', invoice_number: 'I-1', client_id: 'c1', sale_id: null, invoice_date: '2026-12-20', created_at: '2026-12-20T04:00:00Z', grand_total: 500, paid_amount: 0, payment_status: 'UNPAID', items: [] }] };
    const { default: Page } = await import('./invoices/InvoiceDetail.jsx');
    root = createRoot(dom.container);
    await act(async () => root.render(<MemoryRouter initialEntries={['/invoices/I1']}><Routes><Route path="/invoices/:invoiceId" element={<Page />} /></Routes></MemoryRouter>));
    const buttons = () => find((_p, el) => el.nodeName === 'BUTTON' && /^(Record payment|Saving)/.test(el.textContent));
    const [top, card] = buttons();
    act(() => { props(card).onClick(); }); await wait();
    expect(record).toHaveBeenCalledTimes(1);
    expect(props(top).disabled).toBe(true);
    vi.doUnmock('../context/NotificationContext'); vi.doUnmock('../hooks/usePeople'); vi.doUnmock('../hooks/useSales'); vi.resetModules();
  });
});
