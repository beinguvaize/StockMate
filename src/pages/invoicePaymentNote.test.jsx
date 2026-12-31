import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';
/**
 * A payment on an invoice whose answer was lost: after a reload, from the list, from the
 * client's account. Real pages, hooks and dialogs; the server is a stand-in that takes a
 * payment's id once, as the real functions do. Invented names only.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
vi.mock('../lib/writeOutcome', async (o) => { const real = await o(); return { ...real, withTimeLimit: (p, ms) => real.withTimeLimit(p, S.limit || ms) }; });
vi.mock('../lib/supabase', () => {
  const q = (t) => { const only = []; let one = false;
    const run = async () => {
      if (S.hang.has(t)) await new Promise(() => {});
      if (S.down.has(t)) return { data: null, error: { message: 'Failed to fetch' } };
      const rows = (S.rows[t] || []).filter((r) => only.every(([c, ids]) => ids.includes(r[c]))).map((r) => ({ ...r }));
      return { data: one ? rows[0] || null : rows, error: null }; };
    const px = new Proxy(() => px, { get: (_t, k) => (k === 'then' ? (ok, no) => (S.hang.has(t) ? run() : tracked(run)).then(ok, no)
      : k === 'in' ? (c, ids) => { only.push([c, ids]); return px; } : k === 'eq' ? (c, v) => { if (c === 'id') only.push([c, [v]]); return px; }
        : k === 'url' ? (only.length || one ? undefined : new URL(`http://stand-in/${t}?tenant_id=eq.t1`)) : k === 'maybeSingle' ? () => { one = true; return px; } : () => px) });
    return px; };
  const rpc = async (fn, p) => (/^settle_/.test(fn) ? S.settle(fn, p) : { data: null, error: null });
  return { supabase: { from: q, rpc, channel: () => { const c = { on: () => c, subscribe: () => c }; return c; }, removeChannel() {} }, restRpc: rpc, restInsert: vi.fn(), restUpdate: vi.fn() };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => !!S.local, outboxEnabled: () => !!S.local, isElectron: () => false }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, isOwner: true, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => S.told.push(t) }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
vi.mock('../hooks/useEstimates', () => ({ useEstimates: () => ({ estimates: [] }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (t, el = document.body, out = []) => { for (const c of el.childNodes || []) if (c.nodeType === 1) { if (t(props(c), c)) out.push(c); find(t, c, out); } return out; };
const btns = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent));
const byId = (id) => find((p) => p.id === id)[0];
const wait = (ms = 100) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const click = async (el) => { expect(el).toBeTruthy(); expect(props(el).disabled).toBeFalsy(); await act(async () => { props(el).onClick({ stopPropagation() {}, preventDefault() {} }); }); };
const text = () => document.body.textContent;
const told = (re) => S.told.filter((t) => re.test(t));
const LOST = () => ({ data: null, error: new TypeError('Failed to fetch') });
const sale = (id, c) => ({ id, tenant_id: 't1', shopId: c, totalAmount: 3000, paidAmount: 0, paymentMethod: c ? 'CREDIT' : 'CASH', paymentStatus: 'PENDING', date: '2026-12-20', timestamp: '2026-12-20T10:00:00Z', created_at: '2026-12-20T10:00:00Z', items: [] });
const inv = (n, c) => ({ id: `INV-${n}`, tenant_id: 't1', invoice_number: `INV-${n}`, client_id: c, client_name: c ? null : 'Walk-in', sale_id: `S${n}`, invoice_date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', grand_total: 3000, paid_amount: 0, payment_status: 'UNPAID', items: [] });

/** The server: an id is taken once. */
const book = (fn, p) => {
  const id = p.p_id || p.p_op_id; const bill = p.p_sale_id || p.p_bills?.[0];
  if (S.taken.has(id)) return fn === 'settle_client_payment' ? { duplicate: true, payment_row_amount: S.taken.get(id) } : { duplicate: true, sale_id: bill, paid_amount: S.rows.sales.find((x) => x.id === bill).paidAmount };
  S.taken.set(id, p.p_amount);
  if (p.p_client_id) { S.rows.client_payments.push({ id, tenant_id: 't1', client_id: p.p_client_id, amount: p.p_amount, date: '2026-12-26', created_at: '2026-12-26T10:00:00Z', payment_method: p.p_method, notes: null, deleted_at: null }); S.rows.clients.find((c) => c.id === p.p_client_id).outstanding_balance -= p.p_amount; }
  if (bill) { S.rows.sales.find((s) => s.id === bill).paidAmount += p.p_amount; const i = S.rows.invoices.find((x) => x.sale_id === bill); i.paid_amount += p.p_amount; i.payment_status = i.paid_amount >= i.grand_total ? 'PAID' : 'PARTIAL'; }
  return {};
};
const booked = () => [...S.taken.values()];
let dom; let root; let R; let Pages;
const show = async (at) => {
  root = R.createRoot(dom.container); const Outside = () => { S.go = R.useNavigate(); return null; };
  await act(async () => { root.render(<R.MemoryRouter initialEntries={[at]}><Outside /><R.Routes>
    <R.Route path="/invoices" element={<Pages.List />} /><R.Route path="/invoices/:invoiceId" element={<Pages.One />} /><R.Route path="/clients/settle/:id" element={<Pages.Client />} /><R.Route path="*" element={<p>elsewhere</p>} /></R.Routes></R.MemoryRouter>); });
  await wait(200);
};
const leave = async () => { await act(async () => root.unmount()); };
const reload = async (at) => { await leave(); await show(at); };
const go = async (to) => { await act(async () => S.go(to)); await wait(200); };
const open = async () => { await click(btns(/^Record payment/)[0]); await wait(20); };
const record = async (amount = '700') => { await act(async () => props(byId('rp-amount')).onChange({ target: { value: amount } })); await click(btns(/^Record ₹/)[0]); await wait(150); };
const pay = async (amount) => { await open(); await record(amount); };
const openInList = async () => { await click(find((p, el) => el.nodeName === 'BUTTON' && /^Invoice INV-/.test(p['aria-label'] || ''))[0]); await click(find((p, el) => p.role === 'menuitem' && /^Record payment/.test(el.textContent))[0]); await wait(200); };
const ids = () => S.sent.map((p) => p.p_id || p.p_op_id);

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { sent: [], told: [], taken: new Map(), hang: new Set(), down: new Set(), limit: 0, fault: null, held: null, local: false,
    settle: async (fn, p) => { S.sent.push(p);
      if (S.fault === 'lost') { S.arrive = () => book(fn, p); return LOST(); }
      if (S.fault === 'saved') { book(fn, p); return LOST(); }
      if (S.fault === 'resent') { book(fn, p); return { data: book(fn, p), error: null }; }   // saved, the connection cut, sent again by the browser
      if (S.fault) return { data: null, error: { code: 'P0001', status: 400, message: S.fault } };
      return { data: book(fn, p), error: null }; },
    rows: { clients: ['c1', 'c2'].map((id, i) => ({ id, tenant_id: 't1', name: ['First Stores', 'Second Stores'][i], outstanding_balance: 3000, created_at: '2026-12-01T10:00:00Z' })),
      sales: [sale('S1', 'c1'), sale('S2', 'c2'), sale('S3', null)], invoices: [inv(1, 'c1'), inv(2, 'c2'), inv(3, null)], client_payments: [] } });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; window.localStorage.clear();
  globalThis.confirm = window.confirm = vi.fn(() => true);
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  R = { ...(await import('react-router-dom')), createRoot: (await import('react-dom/client')).createRoot };
  (await import('../lib/unsurePayments')).clearAllPending();
  Pages = { List: (await import('./Invoices.jsx')).default, One: (await import('./invoices/InvoiceDetail.jsx')).default, Client: (await import('./ClientSettlement.jsx')).default };
});
afterEach(async () => { await leave(); await rest(); dom.cleanup(); vi.restoreAllMocks(); });

describe.each([['a client\'s bill', '/invoices/INV-1'], ['a walk-in bill', '/invoices/INV-3']])('%s: the answer is lost', (_n, page) => {
  it('and the page is loaded again: the same payment goes under the same id, booked once', async () => {
    await show(page); S.fault = 'lost'; await pay(); S.fault = null;
    await reload(page); await pay();
    expect(ids()[1]).toBe(ids()[0]); S.arrive();
    expect(booked()).toEqual([700]);
  });
  it('and it is paid from the Invoices list', async () => {
    S.rows.invoices = S.rows.invoices.filter((i) => page.endsWith(i.id));
    await show(page); S.fault = 'lost'; await pay(); S.fault = null;
    await reload('/invoices'); await openInList(); await record();
    expect(S.sent).toHaveLength(2); expect(ids()[1]).toBe(ids()[0]);
  });
  it('another amount takes its place too: only one of the two is ever booked', async () => {
    await show(page); S.fault = 'lost'; await pay(); S.fault = null;
    await record('500'); S.arrive();
    expect(booked()).toEqual([500]);
    await pay('700');
    expect(booked()).toEqual([500, 700]);
  });
  it('it was saved: what is due is read again, there and on the way back from another invoice', async () => {
    await show(page); await go('/invoices/INV-2'); await go(-1);
    S.fault = 'saved'; S.down.add('invoices'); await pay(); S.fault = null;
    await go('/invoices/INV-2'); S.down.clear(); await go(-1);
    expect(text()).toMatch(/Balance due₹2,300/);
  });
  it('the read fails: said, with "Try again", and the person can still decide', async () => {
    await show(page); S.fault = 'lost'; S.down.add('invoices'); await pay(); S.fault = null;
    expect(text()).toMatch(/could not be read again/);
    window.confirm.mockImplementation(() => false); await record();
    expect(S.sent).toHaveLength(1); expect(window.confirm.mock.calls[0][0]).toMatch(/^An earlier payment of ₹700\.00 had no answer and cannot be looked up now\. This one takes its place/);
    window.confirm.mockImplementation(() => true); await record();
    expect(ids()[1]).toBe(ids()[0]); expect(booked()).toEqual([700]);
  });
  it('the read fails, then "Try again" works', async () => {
    await show(page); S.fault = 'lost'; S.down.add('invoices'); await pay(); S.fault = null; S.down.clear();
    await click(btns(/^Try again$/)[0]); await wait();
    expect(text()).not.toMatch(/could not be read again/); await record();
    expect(window.confirm).not.toHaveBeenCalled(); expect(ids()[1]).toBe(ids()[0]);
  });
  it('the read never answers: held for a stated time only', async () => {
    await show(page); S.limit = 300; S.fault = 'lost'; S.hang.add('invoices'); await open(); await record(); S.fault = null;
    expect(text()).toMatch(/Reading this invoice again/); expect(props(btns(/^Record ₹/)[0]).disabled).toBe(true);
    await wait(500);
    expect(text()).toMatch(/could not be read again/); expect(props(btns(/^Record ₹/)[0]).disabled).toBe(false);
  });
  it('refused: the figures are read again before the next one', async () => {
    await show(page); await open();
    const row = S.rows.invoices.find((i) => page.endsWith(i.id)); row.paid_amount = 2800; row.payment_status = 'PARTIAL';   // another till
    S.fault = 'the day is closed'; await record(); S.fault = null;
    expect(text()).toMatch(/the day is closed/); expect(text()).toMatch(/Up to ₹200/); expect(S.sent).toHaveLength(1);
    expect(window.localStorage.length ? Object.keys(window.localStorage).filter((k) => /unsure/.test(k)) : []).toEqual([]);
  });
});

describe('a client\'s bill', () => {
  it('saved, the answer lost: found by its id, said, and a second payment of the same amount is booked', async () => {
    await show('/invoices/INV-1'); S.fault = 'saved'; await pay(); S.fault = null;
    expect(told(/^The earlier payment of ₹700\.00 from First Stores was saved\./)).toHaveLength(1);
    expect(byId('rp-amount')).toBeFalsy(); expect(text()).toMatch(/Balance due₹2,300/);
    await pay(); expect(booked()).toEqual([700, 700]);
  });
  it('arrives after it was looked for: the next one records nothing more, and says so', async () => {
    await show('/invoices/INV-1'); S.fault = 'lost'; await pay(); S.fault = null; S.arrive(); await record();
    expect(booked()).toEqual([700]); expect(told(/recorded on INV-1$/)).toEqual([]);
    expect(told(/^The earlier payment of ₹700\.00 had already been saved, nothing more was recorded on INV-1\. If this was a second payment, record it again now\./)).toHaveLength(1);
    await pay(); expect(booked()).toEqual([700, 700]);
  });
  it('the look-up itself fails or never answers: the same way out', async () => {
    await show('/invoices/INV-1'); S.fault = 'lost'; S.down.add('client_payments'); await pay(); S.fault = null;
    expect(text()).toMatch(/could not be read again/); expect(btns(/^Try again$/)).toHaveLength(1);
    S.down.clear(); S.hang.add('client_payments'); S.limit = 200; await click(btns(/^Try again$/)[0]); await wait(400);
    expect(text()).toMatch(/could not be read again/); await record();
    expect(ids()[1]).toBe(ids()[0]);
  });
  it('the client\'s own account holds it until it is looked up, and pays under the same id', async () => {
    await show('/invoices/INV-1'); S.fault = 'lost'; S.down.add('client_payments'); await pay(); S.fault = null; S.down.clear();
    await reload('/clients/settle/c1');
    expect(text()).toMatch(/It may have been saved/); await click(btns(/^Check again$/)[0]); await wait();
    await act(async () => props(byId('acct-amount')).onChange({ target: { value: '700' } }));
    await act(async () => { props(find((p, el) => el.nodeName === 'FORM' && p.onSubmit)[0]).onSubmit({ preventDefault() {} }); }); await click(btns(/^Confirm ₹/)[0]); await wait(300);
    expect(ids()[1]).toBe(ids()[0]); expect(booked()).toEqual([700]);
  });
  const note = (more) => window.localStorage.setItem('sm:unsure-payment:t1:c1', JSON.stringify({ id: 'P-OLD', amount: 700, method: 'CASH', date: '2026-12-20', bill: 'S1', ...more }));
  it('a note older than a day while the server cannot be asked: the person is asked, never locked', async () => {
    note({ sending: true, at: Date.now() - 2 * 86_400_000 }); await show('/invoices/INV-1'); S.down.add('client_payments');
    await reload('/invoices/INV-1'); expect(text()).toMatch(/could not be read again/);
    await pay(); expect(window.confirm).toHaveBeenCalledTimes(1); expect(ids()).toEqual(['P-OLD']);
  });
  it('only a repeat of an earlier payment: said by which method and on which day that one was booked', async () => {
    note({ checked: true }); await show('/invoices/INV-1');
    book('settle_client_payment', { p_id: 'P-OLD', p_client_id: 'c1', p_amount: 700, p_bills: ['S1'], p_method: 'UPI' });
    await pay(); expect(ids()).toEqual(['P-OLD']);
    expect(told(/record it again now\. The earlier one was booked by UPI on 26 Dec 2026\.$/)).toHaveLength(1);
  });
  it('the same on the client\'s own account; when it cannot be read, only that part is left out', async () => {
    const collect = async () => { await act(async () => props(byId('acct-amount')).onChange({ target: { value: '700' } }));
      await act(async () => { props(find((p, el) => el.nodeName === 'FORM' && p.onSubmit)[0]).onSubmit({ preventDefault() {} }); }); await click(btns(/^Confirm ₹/)[0]); await wait(300); };
    const today = (await import('../lib/utils')).todayISOInAppTZ();
    note({ checked: true, date: today }); await show('/clients/settle/c1');
    book('settle_client_payment', { p_id: 'P-OLD', p_client_id: 'c1', p_amount: 700, p_bills: ['S1'], p_method: 'BANK' });
    await collect(); expect(text() + S.told.join()).toMatch(/record it again now\. The earlier one was booked by Bank on 26 Dec 2026\./);
    note({ checked: true, date: today }); S.down.add('client_payments'); await reload('/clients/settle/c1'); S.told.length = 0;
    await collect(); expect(text() + S.told.join()).toMatch(/record it again now\./); expect(text() + S.told.join()).not.toMatch(/was booked by/);
  });
  it('a payment of this client sent elsewhere while the page is open: held until its answer, then read again', async () => {
    const lib = await import('../lib/unsurePayments'); await show('/invoices/INV-1');
    act(() => { lib.keepSending('t1', 'c1', { id: 'P-TAB', amount: 700, method: 'CASH', date: '2026-12-26' }); }); await wait(20);
    expect(props(btns(/^Record payment$/).at(-1)).disabled).toBe(true);
    book('settle_client_payment', { p_id: 'P-TAB', p_client_id: 'c1', p_amount: 700, p_bills: ['S1'] });
    act(() => { lib.clearPending('t1', 'c1', 'P-TAB'); }); await wait();
    expect(text()).toMatch(/Balance due₹2,300/); expect(props(btns(/^Record payment$/).at(-1)).disabled).toBeFalsy();
  });
  it('one still on its way is waited for, not judged; then it is looked up by itself', async () => {
    note({ sending: true, at: Date.now() - 29_400 }); await show('/invoices/INV-1');
    expect(props(btns(/^Record payment$/).at(-1)).disabled).toBe(true); await wait(900);
    expect(props(btns(/^Record payment$/).at(-1)).disabled).toBeFalsy(); await pay(); expect(ids()).toEqual(['P-OLD']);
  });
});

it('a walk-in bill, saved with the answer lost: the same amount again records nothing more and says so; the next is booked', async () => {
  await show('/invoices/INV-3'); S.fault = 'saved'; await pay(); S.fault = null;
  expect(text()).toMatch(/The server cannot say whether the payment of ₹700\.00 .*was saved/); expect(text()).toMatch(/Balance due₹2,300/);
  await record(); expect(booked()).toEqual([700]);
  expect(told(/^The earlier payment of ₹700\.00 had already been saved, nothing more was recorded on INV-3\. If this was a second payment, record it again now\./)).toHaveLength(1);
  await pay(); expect(booked()).toEqual([700, 700]);
});

it('a walk-in bill: the repeat says the day of the earlier try, and no day when there were two', async () => {
  const note = (more) => window.localStorage.setItem('sm:unsure-payment:t1:bill:S3', JSON.stringify({ id: 'P-W', amount: 700, method: 'CASH', date: '2026-12-20', bill: 'S3', checked: true, ...more }));
  note(); await show('/invoices/INV-3'); S.taken.set('P-W', 700); await pay();
  expect(told(/The earlier one was booked by Cash on 20 Dec 2026\.$/)).toHaveLength(1);
  note({ days: ['2026-12-20', '2026-12-21'] }); await reload('/invoices/INV-3'); await pay();
  expect(told(/The earlier one was booked by Cash\.$/)).toHaveLength(1);
});

describe.each([['a client\'s bill', '/invoices/INV-1', 'INV-1'], ['a walk-in bill', '/invoices/INV-3', 'INV-3']])('%s: the server says it has this id already', (_n, page, name) => {
  it('because the browser sent the same payment twice: it is recorded, not "the earlier one"', async () => {
    await show(page); S.fault = 'lost'; await pay('300'); S.fault = 'resent'; await record('200'); S.fault = null;
    expect(booked()).toEqual([200]);
    expect(told(/earlier payment/)).toEqual([]); expect(told(/record it again/)).toEqual([]);
    expect(told(new RegExp(`^Payment of ₹200\\.00 recorded on ${name}$`))).toHaveLength(1);
  });
  it('because the earlier one arrived after it was looked for: that one is named', async () => {
    await show(page); S.fault = 'lost'; await pay('300'); S.fault = null; S.arrive(); await record('200');
    expect(booked()).toEqual([300]); expect(told(/^Payment of ₹200/)).toEqual([]);
    expect(told(/^The earlier payment of ₹300\.00 had already been saved, nothing more was recorded/)).toHaveLength(1);
  });
});

describe('a walk-in bill: which of the tries was saved', () => {
  it('two lost in a row, the first was saved: the first is named', async () => {
    await show('/invoices/INV-3'); S.fault = 'saved'; await pay('100'); await record('200'); S.fault = null;
    expect(text()).toMatch(/payment of ₹200\.00 or ₹100\.00 .*was saved/);
    await record('50');
    expect(booked()).toEqual([100]); expect(told(/^The earlier payment of ₹100\.00 had already been saved, nothing more/)).toHaveLength(1);
  });
  it('another till took money as well: no amount is made up, and it is not called recorded', async () => {
    await show('/invoices/INV-3'); S.fault = 'lost'; await pay('300'); S.fault = null; S.arrive();
    S.rows.sales.find((s) => s.id === 'S3').paidAmount += 40; S.rows.invoices.find((i) => i.id === 'INV-3').paid_amount += 40;
    await record('200');
    expect(booked()).toEqual([300]); expect(told(/recorded on INV-3$/)).toEqual([]);
    expect(told(/^One of the payments .*₹200\.00 or ₹300\.00.* is on INV-3, and the server cannot say which\. Look at what is paid before recording again\./)).toHaveLength(1);
  });
  it('another till took money before this one, which the browser sent twice: never told to record it again', async () => {
    await show('/invoices/INV-3'); S.fault = 'lost'; S.down.add('invoices'); await pay('300');
    S.rows.sales.find((s) => s.id === 'S3').paidAmount = 100; S.rows.invoices.find((i) => i.id === 'INV-3').paid_amount = 100; S.down.clear();
    await click(btns(/^Try again$/)[0]); await wait(); S.fault = 'resent'; await record('200');
    expect(booked()).toEqual([200]); expect(told(/record it again now|had already been saved/)).toEqual([]);
    expect(told(/Look at what is paid before recording again\./)).toHaveLength(1);
  });
});

describe('a shop that keeps its bills on the device', () => {
  const client = (more) => window.localStorage.setItem('sm:unsure-payment:t1:c1', JSON.stringify({ id: 'P-OLD', amount: 300, method: 'CASH', date: '2026-12-26', error: { message: 'Failed to fetch', name: 'TypeError' }, ...more }));
  const queued = async () => (await (await import('../lib/offline/outbox.js')).allOps()).map((o) => [o.payload.p_id === 'P-OLD', o.payload.p_amount]);
  beforeEach(async () => { S.local = true; await (await import('../lib/offline/outbox.js')).clearOps(); });
  it('a payment lost on the client\'s screens: the same amount keeps the id, and the page says what will happen', async () => {
    client(); await show('/invoices/INV-1');
    expect(text()).toMatch(/₹300\.00 from First Stores is not on the server/);
    expect(text()).not.toMatch(/only one of the two is ever recorded/);
    expect(text()).toMatch(/The same amount again takes its place, and only one of the two is recorded; any other amount is recorded as well\./);
    await pay('300');
    expect(window.confirm.mock.calls[0][0]).toMatch(/This one takes its place: if the earlier one is saved, this one is not recorded as well\./);
    expect(await queued()).toEqual([[true, 300]]);
  });
  it('another amount: said to be recorded as well, and it is', async () => {
    client(); await show('/invoices/INV-1'); await pay('200');
    expect(window.confirm.mock.calls[0][0]).toMatch(/If it is saved after all, both are recorded\./);
    expect(await queued()).toEqual([[false, 200]]);
  });
  it.each([['of another bill', { bill: 'S9' }], ['tried with two amounts', { tried: [500] }]])('a note %s: nothing is promised, and the id is not used', async (_n, more) => {
    client(more); await show('/invoices/INV-1');
    expect(text()).toMatch(/If the earlier one is saved after all, both are recorded\./); expect(text()).not.toMatch(/only one of the two/);
    await pay('300'); expect(await queued()).toEqual([[false, 300]]);
  });
});

it('the page is loaded again while a payment is on its way: it is waited for, not judged', async () => {
  let fail; const settle = S.settle;
  await show('/invoices/INV-1');
  S.settle = (fn, p) => { S.sent.push(p); return new Promise((r) => { fail = () => r(LOST()); }); };
  await open(); await act(async () => props(byId('rp-amount')).onChange({ target: { value: '700' } })); await click(btns(/^Record ₹/)[0]); await wait(20);
  window.dispatchEvent({ type: 'pagehide' }); await act(async () => { fail(); }); await wait(20);   // the browser gives up what the old page had asked
  window.dispatchEvent({ type: 'pageshow' }); S.settle = settle;
  await reload('/invoices/INV-1');
  expect(text()).not.toMatch(/not on the server/); expect(props(btns(/^Record payment$/).at(-1)).disabled).toBe(true);
});
