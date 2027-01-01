import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';
import { pinClock } from '../test/pinClock.js';

// The rows below are dated December 2026; the ledger opens on "this month".
pinClock();

/**
 * Two layers against a second payment on the figures from before the first:
 *   1. nothing behind an open dialog can be reached (hooks/useCoversPage);
 *   2. no payment for a bill starts while one is on its way, from whatever page it was sent
 *      (lib/paymentOnTheWay).
 * Real pages, dialogs and data hooks; the server is a stand-in that books what it is sent.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    let one = false; let ids = null;
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => tracked(() => new Promise((r) => { setTimeout(r, 1); })).then(() => ({ data: one ? null : (S.rows[table] || []).filter((r) => !ids || ids.includes(r.id)).map((r) => ({ ...r })), error: null })).then(ok, no);
      if (k === 'maybeSingle' || k === 'single') return () => { one = true; return chain; };
      if (k === 'in') return (_c, list) => { ids = list; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  const call = async (fn, p) => {
    if (!/^settle_(purchase|supplier)_payment$/.test(fn)) { S.other.push(fn); return { data: null, error: null }; }
    S.sent.push(p.p_amount);
    if (S.slow) await S.slow;
    const b = S.rows.purchases.find((x) => (p.p_purchase_id ? x.id === p.p_purchase_id : x.supplier_id === p.p_supplier_id));
    b.paid_amount += p.p_amount;
    S.rows.supplier_payments.push({ id: p.p_id, tenant_id: 't1', supplier_id: p.p_supplier_id, purchase_id: b.id, amount: p.p_amount, date: '2026-12-21', created_at: '2026-12-21T10:00:00Z', payment_method: 'CASH' });
    return { data: null, error: S.lost ? new TypeError('Failed to fetch') : null };
  };
  return { supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: call };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => S.local, outboxEnabled: () => S.local }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => S.inward }));
vi.mock('../hooks/useSupplierBillsAnswer', () => ({ default: () => 'answered', useSupplierBillsAnswer: () => 'answered' }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => S.stock }));
vi.mock('./purchases/components/BillRegister', async (o) => { const { default: Real } = await o(); return { default: (p) => { S.register = p; return <Real {...p} />; } }; });
vi.mock('./purchases/components/BillDetailPanel', () => ({ default: (p) => { S.panel = p; return null; } }));
vi.mock('./purchases/components/BillEditForm', () => ({ default: (p) => { S.edit = p; return <p>the edit form</p>; } }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (test, el = document.body, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); find(test, c, out); } } return out; };
let dom; let root;
const reach = (el) => { for (let x = el; x?.getAttribute; x = x.parentNode) if (x.getAttribute('inert') !== null) return false; return !!el; };
const button = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const labelled = (re) => find((p) => re.test(p['aria-label'] || ''))[0];
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const EVENT = { stopPropagation() {}, preventDefault() {}, currentTarget: { getBoundingClientRect: () => ({ top: 0, left: 0, right: 0, bottom: 0 }), contains: () => false } };
const click = async (el) => { expect(el).toBeTruthy(); await act(async () => { props(el).onClick(EVENT); }); };
const box = () => find((p) => p.id === 'pay-amount')[0];
const type = (v) => act(async () => props(box()).onChange({ target: { value: v } }));
const go = async (to) => { await act(async () => S.go(to)); await wait(120); };
const dialogs = () => find((p) => p.role === 'dialog');
const text = () => document.body.textContent;
const books = () => S.rows.purchases.reduce((t, b) => t + b.paid_amount, 0);
const payButton = () => find((_p, el) => el.nodeName === 'BUTTON' && el.textContent === 'Pay')[0];
/** The payment of 50 goes out and is held until the returned function is called. */
const slowPay = async (re) => {
  let answer; S.slow = new Promise((r) => { answer = r; });
  await click(button(re)); await wait(); expect(S.sent).toEqual([50]);
  S.end = async () => { S.slow = null; S.end = null; answer(); await wait(150); };
  return S.end;
};
const save = (paidNow) => act(async () => { await S.edit.onSave({ billId: 'B1', supplierId: 'sup', paymentType: 'CREDIT', date: '2026-12-20', paidNow, lines: [{ id: 'B1', total_amount: 500 }] }); });

const start = async (...pages) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route, useNavigate } = await import('react-router-dom');
  const { NotificationProvider, useNotifications } = await import('../context/NotificationContext');
  const { default: Purchases } = await import('./purchases/index.jsx');
  const { default: Ledger } = await import('./SupplierLedger.jsx');
  const { default: Suppliers } = await import('./Suppliers.jsx');
  const { default: Client } = await import('./ClientSettlement.jsx');
  const { default: Invoice } = await import('./invoices/InvoiceDetail.jsx');
  const { default: Invoices } = await import('./Invoices.jsx');
  const Outside = () => { S.go = useNavigate(); S.notices = useNotifications().notifications.map((n) => n.message); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={pages}><NotificationProvider><Outside /><Routes>
    <Route path="/purchases" element={<Purchases />} /><Route path="/suppliers/ledger/:id" element={<Ledger />} /><Route path="/suppliers" element={<Suppliers />} />
    <Route path="/clients/settle/:id" element={<Client />} /><Route path="/invoices/:invoiceId" element={<Invoice />} /><Route path="/invoices" element={<Invoices />} />
  </Routes></NotificationProvider></MemoryRouter>); });
  await wait(200);
};

beforeEach(async () => {
  await emptyDevice();
  const row = { tenant_id: 't1', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z' };
  Object.assign(S, { sent: [], other: [], slow: null, lost: false, notices: [], register: null, panel: null, edit: null, local: false, inward: { data: null, loading: false, refetch() {} }, stock: { products: [], inventoryLocations: [], loading: false },
    rows: {
      suppliers: [{ ...row, id: 'sup', name: 'First Traders', balance: 0 }],
      purchases: ['B1', 'B2'].map((id) => ({ ...row, id, bill_id: id, bill_no: `N-${id}`, supplier_id: 'sup', supplier_name: 'First Traders', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 })),
      supplier_payments: [],
      clients: [{ ...row, id: 'c1', name: 'First Stores', outstanding_balance: 3000 }],
      sales: [{ ...row, id: 'S1', shopId: 'c1', totalAmount: 3000, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING', timestamp: row.created_at, items: [] }],
      invoices: [{ ...row, id: 'INV-1', invoice_number: 'INV-1', client_id: 'c1', sale_id: 'S1', invoice_date: '2026-12-20', grand_total: 3000, paid_amount: 0, payment_status: 'UNPAID', items: [] }],
      client_payments: [{ ...row, id: 'R1', client_id: 'c1', amount: 61, method: 'CASH', payment_method: 'CASH', deleted_at: null }],
    } });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await S.end?.(); await act(async () => root.unmount()); await rest(); window.localStorage.clear(); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

const LEDGER = '/suppliers/ledger/sup';

describe.each([['the server first', false], ['this device\'s copy first', true]])('%s', (_n, local) => {
  beforeEach(() => { S.local = local; });

  it('the GST reminder list: "Add GST" while a payment is on its way opens nothing', async () => {
    await start('/purchases?gst=none&from=2026-12-01&to=2026-12-31');
    const { groupPurchasesIntoBills } = await import('../lib/bills');
    const bill = { ...groupPurchasesIntoBills(S.rows.purchases)[0], total: 500, paid: 0, due: 500 };
    const add = () => button(/^Add GST/);
    expect(reach(add())).toBe(true);
    await act(async () => S.panel.onPay(bill)); await type('50');
    const answer = await slowPay(/^Record payment/);
    expect(reach(add())).toBe(false);
    await click(add());
    expect(S.edit).toBe(null);
    await answer();
    expect([S.sent, books()]).toEqual([[50], 50]);
    expect(reach(add())).toBe(true);
    await click(add()); expect(S.edit).toBeTruthy();
  });

  it('the supplier ledger: "Edit bill" while a line\'s payment is on its way opens nothing', async () => {
    await start(LEDGER);
    await click(payButton()); await type('50');
    const answer = await slowPay(/^Pay ₹50/);
    const menu = labelled(/^Actions for bill/);
    expect(reach(menu)).toBe(false);
    await click(menu); await click(find((p, el) => p.role === 'menuitem' && /^Edit bill/.test(el.textContent))[0]); await wait();
    expect(S.edit).toBe(null); expect(text()).not.toMatch(/the edit form/);
    await answer();
    expect([S.sent, books()]).toEqual([[50], 50]);
  });

  it('the ledger is left while a payment is on its way: Edit bill saves no second one before its answer, nor on the old figures', async () => {
    await start('/purchases', LEDGER);
    await go(LEDGER);
    await click(payButton()); await type('50');
    const line = 'B1';
    const answer = await slowPay(/^Pay ₹50/);
    await go('/purchases');
    const paidBill = () => S.register.bills.find((b) => b.id === line);
    await act(async () => S.register.onEdit(paidBill()));
    const was = S.other.length;
    await save(30);
    expect(S.notices.join()).toMatch(/Nothing was saved: another payment here is still on its way/);
    expect([S.sent, S.other.length - was]).toEqual([[50], 0]);
    await answer();
    await save(30);
    expect(S.notices.join()).toMatch(/Nothing was saved: ₹50\.00 is paid on this bill now\. It was ₹0\.00/);
    expect([S.sent, books(), S.other.length - was]).toEqual([[50], 50, 0]);
    await save(30); await wait();
    expect([S.sent, books()]).toEqual([[50, 30], 80]);   // told of it, and pressed again
  });

  it('the bill is changed under an open pay dialog that is not sent yet: it does not pay on its old figures', async () => {
    await start('/purchases');
    await act(async () => S.register.onPay(S.register.bills.find((b) => b.id === 'B1'))); await type('50');
    S.rows.purchases[0].paid_amount = 30;   // Edit bill's "Pay now", another tab or another device
    await click(button(/^Record payment/)); await wait();
    expect(S.notices.join()).toMatch(/Nothing was sent: ₹30\.00 is paid here now\. It was ₹0\.00/);
    expect(S.sent).toEqual([]); expect(box()).toBeFalsy();
    await act(async () => S.register.onPay(S.register.bills.find((b) => b.id === 'B1')));
    expect(props(box()).value).toBe('470.00');
  });

  it('the same on the supplier ledger: said in the dialog, and the next press knows it', async () => {
    await start(LEDGER);
    await click(payButton()); await type('50');
    for (const b of S.rows.purchases) b.paid_amount = 30;
    await click(button(/^Pay ₹50/)); await wait();
    expect(text()).toMatch(/Not saved: ₹30\.00 is paid on it now\. It was ₹0\.00/); expect(S.sent).toEqual([]);
    await click(button(/^Pay ₹50/)); await wait();
    expect(S.sent).toEqual([50]);
  });

  it('Edit bill was open before the payment: "Pay now" says what is paid first', async () => {
    await start('/purchases');
    await act(async () => S.register.onEdit(S.register.bills.find((b) => b.id === 'B1')));
    const was = S.other.length;
    S.rows.purchases[0].paid_amount = 50;   // sent from another tab
    await save(30);
    expect(S.notices.join()).toMatch(/Nothing was saved: ₹50\.00 is paid on this bill now/);
    expect([S.sent, S.other.length - was, books()]).toEqual([[], 0, 50]);
  });

  it('a payment whose answer never comes: Edit bill does not pay the bill', async () => {
    await start(LEDGER);
    await click(payButton()); await type('50');
    let end; S.slow = new Promise((r) => { end = r; }); await click(button(/^Pay ₹50/)); await wait();
    await go('/purchases');
    await act(async () => S.register.onEdit(S.register.bills.find((b) => b.id === 'B1')));
    for (let i = 0; i < 3; i += 1) await save(30);
    expect(S.sent).toEqual([50]); expect(S.notices.filter((n) => /still on its way/.test(n))).toHaveLength(3);
    S.slow = null; end(); await wait();   // only so that it does not reach into the next test
  });

  it('the ledger is left while a payment is on its way: the list holds the bill, then offers the rest', async () => {
    await start(LEDGER);
    await click(payButton()); await type('50');
    const answer = await slowPay(/^Pay ₹50/);
    await go('/purchases');
    const [one, two] = ['B1', 'B2'].map((id) => S.register.bills.find((b) => b.id === id));
    await act(async () => S.register.onPay(one));
    expect(text()).toMatch(/Another payment here is still on its way/); expect(box()).toBeFalsy();
    await click(button(/^Cancel/));
    await act(async () => S.register.onPay(two)); expect(box()).toBeTruthy(); await click(button(/^Cancel/));   // another bill is free
    await act(async () => S.register.onPay(one));
    await answer();
    expect(props(box()).value).toBe('450.00');
    expect(S.sent).toEqual([50]);
  });

  it.each([['a line', null], ['the whole supplier', /^Record payment/]])('Purchases is left while a payment is on its way: the ledger does not pay %s before its answer', async (_w, open) => {
    await start('/purchases');
    await act(async () => S.register.onPay(S.register.bills.find((b) => b.id === 'B1'))); await type('50');
    const answer = await slowPay(/^Record payment/);
    await go(LEDGER);
    await click(open ? button(open) : payButton()); await type('30');
    if (open) { await click(button(/^Pay ₹30/)); await wait(); expect(text()).toMatch(/Nothing was sent: another payment here is still on its way/); }
    else { expect(text()).toMatch(/Another payment here is still on its way/); expect(props(button(/^Pay ₹30/)).onClick).toBeFalsy(); }
    expect(S.sent).toEqual([50]);
    await answer();
    expect(text()).toMatch(/due 450/);
    if (!open) { await click(button(/^Pay ₹30/)); await wait(); expect(text()).toMatch(/₹50\.00 is paid on it now\. It was ₹0\.00/); expect(S.sent).toEqual([50]); }
    await click(button(/^Pay ₹30/)); await wait();
    expect(S.sent).toEqual([50, 30]);
  });
});

it('the ledger, a line paid and the answer lost: Cancel, then Pay again shows what is paid by now', async () => {
  S.local = false; await start(LEDGER);
  S.lost = true;
  await click(payButton()); await type('20'); await click(button(/^Pay ₹20/)); await wait();
  expect(text()).toMatch(/Couldn't confirm/); expect([S.sent, books()]).toEqual([[20], 20]);
  await click(button(/^(Cancel|Close)/)); S.lost = false;
  await wait(150);
  await click(payButton());
  expect(text()).toMatch(/due 480/);   // the bill was read again (hooks/usePayCheck)
  expect([S.sent, books()]).toEqual([[20], 20]);
});

describe('an open dialog: nothing behind it is in reach, and all of it again when it is closed', () => {
  const PAGES = [
    ['Purchases', '/purchases', () => act(async () => S.register.onPay(S.register.bills[0])), () => button(/^New purchase/), /^Cancel/],
    ['the supplier ledger', LEDGER, () => click(button(/^Record payment/)), () => labelled(/^Actions for bill/), /^Cancel/],
    ['the Suppliers list', '/suppliers', async () => { await click(labelled(/^Actions for First Traders|^More.*First Traders/) || find((p) => p['aria-haspopup'] === 'menu')[0]); await click(find((p, el) => p.role === 'menuitem' && /pay/i.test(el.textContent))[0]); }, () => labelled(/^Search/) || find((_p, el) => el.nodeName === 'INPUT')[0], /^Cancel/],
    ['the client account', '/clients/settle/c1', async () => { await click(labelled(/^Payment actions/)); await click(find((p, el) => p.role === 'menuitem' && /^Edit payment/.test(el.textContent))[0]); }, () => find((p) => p.id === 'acct-amount')[0], /^(Cancel|Keep)/],
    ['the invoice page', '/invoices/INV-1', () => click(find((_p, el) => el.nodeName === 'BUTTON' && /^Record payment/.test(el.textContent))[0]), () => find((_p, el) => el.nodeName === 'BUTTON' && /^Record payment/.test(el.textContent))[0], /^Cancel/],
    ['the Invoices list', '/invoices', async () => { await click(find((p) => p['aria-haspopup'] === 'menu' && /INV-1/.test(p['aria-label'] || ''))[0]); await click(find((p, el) => p.role === 'menuitem' && /^Record payment/.test(el.textContent))[0]); }, () => find((p) => p['aria-haspopup'] === 'menu' && /INV-1/.test(p['aria-label'] || ''))[0], /^Cancel/],
  ];
  it.each(PAGES)('%s', async (_n, at, open, behind, close) => {
    const { dialogOpen, pageCovered } = await import('../hooks/useCoversPage');
    await start(at);
    expect(reach(behind())).toBe(true); expect(pageCovered()).toBe(false);
    await open(); await wait();
    expect(dialogs()).toHaveLength(1); expect(reach(dialogs()[0])).toBe(true);
    expect(reach(behind())).toBe(false);
    expect([pageCovered(), dialogOpen()]).toEqual([true, true]);
    const root2 = find((p) => p.role === 'dialog')[0].parentNode;
    expect(document.body.childNodes.filter((el) => el !== root2 && el.getAttribute?.('data-over-dialogs') === null && el.getAttribute('inert') === null && !find((p) => p.role === 'menu', { childNodes: [el] }).length)).toEqual([]);
    await click(button(close)); await wait();
    expect(dialogs()).toHaveLength(0); expect(reach(behind())).toBe(true); expect(pageCovered()).toBe(false);
  });

  it.each([['closed', false], ['sent', true]])('the focus goes back to the button that opened it: %s', async (_w, send) => {
    await start(LEDGER);
    const opener = payButton();
    opener.focus(); await click(opener);
    expect(document.activeElement).toBe(box());
    if (send) { await type('50'); await click(button(/^Pay ₹50/)); } else await click(button(/^Cancel/));
    await wait();
    expect(dialogs()).toHaveLength(0); expect(document.activeElement).toBe(opener);
  });

  it('opened from a row\'s menu: back to the menu\'s button', async () => {
    await start(LEDGER);
    const opener = labelled(/^Actions for bill/); await click(opener);
    const item = find((p, el) => p.role === 'menuitem' && /^Delete bill/.test(el.textContent))[0];
    item.focus(); await click(item); await wait(); expect(dialogs()).toHaveLength(1);
    await click(button(/^(Cancel|Keep)/)); await wait();
    expect(document.activeElement).toBe(opener);
  });

  it('a menu opened from inside a dialog is in reach', async () => {
    const { createRoot } = await import('react-dom/client');
    const { default: Dialog } = await import('../components/ui/Dialog');
    const { RowMenu, MenuItem } = await import('../components/ui/RowMenu');
    root = createRoot(dom.container);
    await act(async () => root.render(<Dialog open onClose={() => {}} title="One"><RowMenu label="More">{() => <MenuItem>choice</MenuItem>}</RowMenu></Dialog>));
    await click(labelled(/^More$/)); expect(reach(button(/^choice/))).toBe(true);
  });

  it('notices stay in reach, and one dialog over another gives back only its own', async () => {
    const { createRoot } = await import('react-dom/client');
    const { default: Dialog } = await import('../components/ui/Dialog');
    const { default: Stack } = await import('../components/NotificationStack');
    const { NotificationProvider, useNotifications } = await import('../context/NotificationContext');
    const Page = () => {
      const { addNotification } = useNotifications(); const [one, setOne] = React.useState(false); const [two, setTwo] = React.useState(false);
      Object.assign(S, { setOne, setTwo, say: () => addNotification('a notice', 'info', 0) });
      return <><button>behind</button><Stack /><Dialog open={one} onClose={() => setOne(false)} title="One"><button>in one</button></Dialog><Dialog open={two} onClose={() => setTwo(false)} title="Two"><button>in two</button></Dialog></>;
    };
    root = createRoot(dom.container);
    await act(async () => root.render(<NotificationProvider><Page /></NotificationProvider>));
    await act(async () => S.say()); await act(async () => S.setOne(true)); await act(async () => S.setTwo(true));
    const see = () => [reach(button(/^behind/)), reach(button(/^in one/)), reach(button(/^in two/)), reach(find((p) => p['data-over-dialogs'] === '')[0])];
    expect(see()).toEqual([false, false, true, true]);
    await act(async () => S.setTwo(false)); expect(see()).toEqual([false, true, false, true]);
    await act(async () => S.setOne(false)); expect(see()).toEqual([true, false, false, true]);
  });
});
