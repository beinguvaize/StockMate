import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';
import { pinClock } from '../test/pinClock.js';

// The rows below are dated December 2026; the ledger opens on "this month".
pinClock();
/**
 * Sent, the page left, and only then answered: the answer is said by name, once.
 * Real pages, dialogs and hooks; the server is a stand-in.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
vi.mock('../lib/supabase', () => {
  const q = (t) => { const st = { one: false, id: null, ids: null };
    const run = async () => {
      await new Promise((r) => { setTimeout(r, S.delay?.[t] || 2); });
      if (S.down?.[t]) return { data: null, error: { message: 'Failed to fetch' } };
      const rows = (S.rows[t] || []).filter((r) => !st.ids || st.ids.includes(r.id)).map((r) => ({ ...r }));
      return { data: st.one ? rows.find((r) => r.id === st.id) || null : rows, error: null }; };
    const px = new Proxy(() => px, { get: (_t, k) => (k === 'then' ? (ok, no) => (S.delay?.[t] ? run() : tracked(run)).then(ok, no)
      : k === 'url' ? (st.id || st.one ? undefined : new URL(`http://stand-in/${t}?tenant_id=eq.t1`)) : k === 'eq' ? (c, v) => { if (c === 'id') st.id = v; return px; } : k === 'in' ? (c, ids) => { if (c === 'id') st.ids = ids; return px; } : k === 'maybeSingle' ? () => { st.one = true; return px; } : () => px) });
    return px; };
  const write = async (fn, p) => {
    if (fn === 'client_refund_limit') return { data: 900, error: null }; if (fn === 'can_refund') return { data: true, error: null };
    if (!/settle_|refund_client|edit_client|delete_client|delete_sale|edit_supplier|delete_supplier|delete_purchase/.test(fn)) return { data: null, error: null };
    const { p_id, ...rest } = p; S.sent.push({ fn, ...rest }); S.ids.push(p_id);
    return S.answer ? S.answer() : { data: null, error: null }; };
  return { supabase: { from: q, rpc: write, channel: () => { const c = { on: () => c, subscribe: () => c }; return c; }, removeChannel() {} }, restRpc: write, restInsert: vi.fn(),
    restUpdate: async (table, change, at) => { S.sent.push({ fn: `update ${table}`, ...at }); return S.answer ? S.answer() : { data: null, error: null }; } };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => S.local, outboxEnabled: () => S.local, isElectron: () => S.desk }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, isOwner: true, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: S.add }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (t, el = document.body, out = []) => { for (const c of el.childNodes || []) if (c.nodeType === 1) { if (t(props(c), c)) out.push(c); find(t, c, out); } return out; };
let dom; let root; let R; let Ledger; let Client; let Invoice;
const btn = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const wait = (ms = 80) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const click = async (el) => { expect(el).toBeTruthy(); expect(props(el).disabled).toBeFalsy(); await act(async () => { props(el).onClick({ stopPropagation() {}, preventDefault() {} }); }); };
const set = (el, value) => act(async () => props(el).onChange({ target: { value } }));
const box = () => find((p) => ['acct-amount', 'payback-amount', 'edit-pay-amount', 'rp-amount'].includes(p.id))[0];
const text = () => document.body.textContent;
const go = async (to, o, ms) => { await act(async () => S.go(to, o)); await wait(ms); };
const said = () => S.told.map((x) => `${x.k}: ${x.t}`).join(' | ') || 'NOTHING SAID';


const cl = (id, name, bal) => ({ id, tenant_id: 't1', name, outstanding_balance: bal, created_at: '2026-12-01T10:00:00Z' });
const sale = (id, c) => ({ id, tenant_id: 't1', shopId: c, totalAmount: 3000, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING', date: '2026-12-20', timestamp: '2026-12-20T10:00:00Z', created_at: '2026-12-20T10:00:00Z', items: [] });
const inv = (n, c) => ({ id: `INV-${n}`, tenant_id: 't1', invoice_number: `INV-${n}`, client_id: c, sale_id: `S${n}`, invoice_date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', grand_total: 3000, paid_amount: 0, payment_status: 'UNPAID', items: [] });
const paid = (id, who, amount) => ({ id, tenant_id: 't1', ...who, amount, date: '2026-12-21', created_at: '2026-12-21T10:00:00Z', method: 'CASH', payment_method: 'CASH', purchase_id: null, notes: null, deleted_at: null });
const buy = (id, sup, name) => ({ id, bill_id: id, bill_no: `N-${id}`, tenant_id: 't1', linked_product_id: 'x', supplier_id: sup, supplier_name: name, date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1, status: 'RECEIVED' });
const byId = (id) => find((p) => p.id === id)[0];
const menu = async (label, item) => { await click(find((p) => p['aria-label'] && label.test(p['aria-label'])).at(-1)); await click(find((p, el) => p.role === 'menuitem' && item.test(el.textContent))[0]); };
const submitForm = () => act(async () => { props(find((p, el) => el.nodeName === 'FORM' && p.onSubmit)[0]).onSubmit({ preventDefault() {} }); });
const hold = async (el) => { await act(async () => props(el).onPointerDown({})); await wait(1560); };

const LEDGER = ['/suppliers/ledger/sup', '/suppliers/ledger/sup2']; const CLIENT = ['/clients/settle/c1', '/clients/settle/c2'];
const CHANGES = {
  'edit of a supplier payment': [LEDGER, async () => { await menu(/^Payment actions/, /Edit payment/); await set(byId('edit-pay-amount'), '33'); await click(btn(/^Save · /)); }, /^Change of a payment to First Traders, now ₹33: /],
  'delete of a supplier payment': [LEDGER, async () => { await menu(/^Payment actions/, /Delete payment/); await hold(btn(/^Hold to delete/)); }, /^Delete the payment of ₹70 to First Traders: /],
  'delete of a supplier bill': [LEDGER, async () => { await menu(/^Actions for bill/, /Delete bill/); await click(btn(/^Delete bill$/)); }, /^Delete bill N-B1 of First Traders: /],
  'edit of a receipt': [CLIENT, async () => { await menu(/^Payment actions/, /Edit payment/); await set(byId('edit-pay-amount'), '33'); await click(btn(/^Save changes/)); }, /^Change of a payment from First Stores, now ₹33\.00: /],
  'delete of a receipt': [CLIENT, async () => { await menu(/^Payment actions/, /Delete payment/); await click(btn(/^Delete payment/)); }, /^Delete the payment of ₹61\.00 from First Stores: /],
  'delete of a bill': [CLIENT, async () => { await menu(/^Bill actions/, /Delete/); await click(btn(/^Delete bill/)); }, /^Delete bill .+ of First Stores: /, () => { S.rows.invoices = []; }],   // a bill with an invoice cannot be deleted
  'delete of a refund': [CLIENT, async () => { await menu(/^Refund actions/, /Delete/); await click(btn(/^Delete/)); }, /^Delete the refund of ₹25\.00 to First Stores: /],
  'delete of a client': [CLIENT, () => deleteClient(), /^Delete client First Stores: /, () => settled()],
};
const settled = () => { S.rows.clients[0].outstanding_balance = 0; };
const deleteClient = async () => { await menu(/^More actions/, /^Delete client/); await hold(btn(/Hold to delete/)); };
const pays = async () => { await set(byId('acct-amount'), '700'); await submitForm(); await click(btn(/^Confirm ₹/)); };
const start = async ([one, two]) => {
  root = R.createRoot(dom.container); const Outside = () => { S.go = R.useNavigate(); S.path = R.useLocation().pathname; return null; };
  await act(async () => { root.render(<R.MemoryRouter initialEntries={[two]}><Outside /><R.Routes>
    <R.Route path="/suppliers/ledger/:id" element={<Ledger />} /><R.Route path="/clients/settle/:id" element={<Client />} /><R.Route path="/invoices/:invoiceId" element={<Invoice />} /><R.Route path="*" element={<p>elsewhere</p>} /></R.Routes></R.MemoryRouter>); });
  await wait(150); await go(one, undefined, 150);
};
/** `send` goes out and is held; then `leave`; then the answer comes. */
const late = async (send, answer, leave = () => go(-1)) => {
  let come; S.answer = () => new Promise((r) => { come = () => r(answer); });
  await send(); await wait(60); expect(S.sent).toHaveLength(1);
  await leave(); expect(S.told).toEqual([]);
  await act(async () => come()); await wait(200);
};
const REFUSED = { data: null, error: { code: 'P0001', status: 400, message: 'the day is closed' } }; const LOST = { data: null, error: new TypeError('Failed to fetch') };

beforeEach(async () => {
  await emptyDevice();
  const one = { supplier_id: 'sup', supplier_name: 'First Traders' };
  Object.assign(S, { sent: [], ids: [], told: [], answer: null, delay: {}, down: {}, local: false, desk: false, add: (t, k, d) => S.told.push({ t, k, stays: d === 0 }),
    rows: { suppliers: [{ id: 'sup', tenant_id: 't1', name: 'First Traders', balance: 0 }, { id: 'sup2', tenant_id: 't1', name: 'Second Traders', balance: 0 }], purchases: [buy('B1', 'sup', 'First Traders'), buy('B2', 'sup2', 'Second Traders')], supplier_payments: [paid('SUPP-A1X', one, 70)],
      clients: [cl('c1', 'First Stores', 3000), cl('c2', 'Second Stores', 2500)], sales: [sale('S1', 'c1'), sale('S2', 'c2')], invoices: [inv(1, 'c1'), inv(2, 'c2')], client_payments: [paid('R1', { client_id: 'c1' }, 61)], client_refunds: [paid('F1', { client_id: 'c1' }, 25)] } });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; globalThis.localStorage?.clear?.();
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  R = { ...(await import('react-router-dom')), createRoot: (await import('react-dom/client')).createRoot };
  Ledger = (await import('./SupplierLedger.jsx')).default; Client = (await import('./ClientSettlement.jsx')).default; Invoice = (await import('./invoices/InvoiceDetail.jsx')).default;
});
afterEach(async () => { await act(async () => root.unmount()); await rest(); dom.cleanup(); vi.restoreAllMocks(); });

describe.each(Object.entries(CHANGES))('%s', (_n, [pages, send, words, before]) => {
  beforeEach(() => before?.());
  it('refused after the page was left: said by name, and stays', async () => {
    await start(pages); await late(send, REFUSED);
    expect(S.told).toEqual([{ t: expect.stringMatching(words), k: 'error', stays: true }]);
    expect(S.told[0].t).toMatch(/not done\. the day is closed/);
  });
  it('no answer after the page was left: said that it may have gone through', async () => {
    await start(pages); await late(send, LOST);
    expect(S.told).toEqual([{ t: expect.stringMatching(words), k: 'error', stays: true }]);
    expect(S.told[0].t).toMatch(/It may have gone through/);
  });
  it('refused on the page: the dialog says it, no notice', async () => {
    await start(pages); S.answer = async () => REFUSED; await send(); await wait(150);
    expect(text()).toMatch(/the day is closed/); expect(S.told).toEqual([]);
  });
});

describe('recorded after the page was left', () => {
  it('a client\'s payment is said by name, and the other page stays', async () => {
    await start(CLIENT); await late(pays, { data: {}, error: null }); await wait(1300);
    expect(S.told).toEqual([{ t: 'Payment of ₹700.00 from First Stores recorded.', k: 'success', stays: false }]);
    expect(S.path).toBe(CLIENT[1]);
  });
  it('a refund is said by name', async () => {
    S.rows.clients[0].outstanding_balance = -900; await start(CLIENT);
    await late(async () => { await click(btn(/^\s*Pay back credit/)); await wait(40); await set(byId('payback-amount'), '700'); await click(btn(/^Pay back ₹700/)); }, { data: {}, error: null });
    expect(S.told).toEqual([{ t: 'Refund of ₹700.00 to First Stores recorded.', k: 'success', stays: false }]);
  });
  it('a deleted client is said by name, and the other page stays, with its dialog open', async () => {
    settled(); await start(CLIENT);
    await late(deleteClient, { data: null, error: null }, async () => { await go(-1); await menu(/^More actions/, /^Delete client/); });
    expect(S.told).toEqual([{ t: 'First Stores was taken off the Clients list.', k: 'success', stays: false }]);
    expect(S.path).toBe(CLIENT[1]); expect(text()).toMatch(/Second Stores cannot be deleted yet/);
  });
  it('deleted, and the same client opened again before the answer: the page is read again and shows them no more', async () => {
    settled(); await start(CLIENT);
    await late(deleteClient, { data: null, error: null }, async () => { await go(-1); await go(CLIENT[0]); expect(text()).toMatch(/First Stores/); S.rows.clients = S.rows.clients.slice(1); });
    expect(S.path).toBe(CLIENT[0]); expect(text()).toMatch(/Client not found/); expect(btn(/^Confirm ₹|^Record/)).toBeFalsy();
  });
  it('a client deleted on the page itself: the Clients list opens', async () => {
    settled(); await start(CLIENT); await deleteClient(); await wait(150);
    expect(S.path).toBe('/clients');
  });
  it('on the page itself no notice is added', async () => {
    await start(CLIENT); await pays(); await wait(150);
    expect(S.told).toEqual([]);
  });
});

it('an invoice payment without an answer, another invoice, and back: the same payment again goes under the same id', async () => {
  const pay = async () => { await click(find((_p, el) => el.nodeName === 'BUTTON' && /^Record payment/.test(el.textContent))[0]); await set(byId('rp-amount'), '700'); await click(btn(/^Record ₹700/)); await wait(100); };
  await start(['/invoices/INV-1', '/invoices/INV-2']); S.answer = async () => LOST; await pay();
  await go(-1); await go(1); S.answer = null; await pay();
  expect(S.ids).toHaveLength(2); expect(S.ids[0]).toBeTruthy(); expect(S.ids[1]).toBe(S.ids[0]);
});
