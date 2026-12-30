import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';

/**
 * The desktop app, a supplier owed ₹350. A payment made offline waits in this computer's queue: it is said, taken
 * off what is due, and not paid a second time. The real pages, dialogs, hooks, device copy, queue and sending; the
 * server is a stand-in that takes a whole-supplier payment's id once, as settle_supplier_payment does.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
const pay = (p, amount, bill) => S.pays.push({ id: p.p_id, tenant_id: 't1', amount, purchase_id: bill, supplier_id: 'sup', supplier_name: 'Kerala Traders', date: '2026-12-20', created_at: '2026-12-20T12:00:00Z', payment_method: 'CASH', deleted_at: null });
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    const q = { one: false, ids: null };
    const run = async () => {
      if (S.offline) return { data: null, error: { message: 'Failed to fetch' } };
      if (table === 'purchases') return { data: S.bills.filter((b) => !q.ids || q.ids.includes(b.id)).map((b) => ({ ...b })), error: null };
      if (table === 'suppliers') return { data: [{ id: 'sup', tenant_id: 't1', name: 'Kerala Traders', balance: 0 }], error: null };
      if (table === 'supplier_payments' && !q.one) return { data: S.pays.map((x) => ({ ...x })), error: null };
      return { data: q.one ? null : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => tracked(run).then(ok, no);
      if (k === 'in') return (_c, ids) => { q.ids = ids; return chain; };
      if (k === 'maybeSingle') return () => { q.one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return {
    supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => {
      if (S.offline) return { data: null, error: new TypeError('Failed to fetch') };
      S.sent.push([fn, p.p_id, p.p_amount]);
      if (S.refuse) return { data: null, error: Object.assign(new Error(S.refuse), { code: 'P0001', status: 400 }) };
      if (!S.pays.some((x) => x.id === p.p_id)) {
        const b = S.bills.find((x) => (p.p_purchase_id ? x.id === p.p_purchase_id : x.paid_amount < x.total_amount));
        if (b) b.paid_amount += p.p_amount;
        pay(p, p.p_amount, b?.id || null);
      }
      if (S.lost) return { data: null, error: new TypeError('Failed to fetch') };
      return { data: null, error: null };
    },
  };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => true, outboxEnabled: () => true, isElectron: () => true }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ pendingCount: 0, failedCount: 0 }) }));   // the page follows the queue itself
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const NONE = [];
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ products: NONE, inventoryLocations: NONE, loading: false }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const bill = (id, total, date = '2026-12-20') => ({ id, bill_id: id, bill_no: `N-${id}`, tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Kerala Traders', date, created_at: `${date}T10:00:00Z`, payment_type: 'CREDIT', total_amount: total, paid_amount: 0, quantity: 1 });
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root; let outbox; let online;
const find = (test, el = document.body) => all(el, test);
const buttons = (re, el) => find((_p, x) => x.nodeName === 'BUTTON' && re.test(x.textContent), el);
const wait = (ms = 80) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const press = async (re) => { await act(async () => { const b = buttons(re).at(-1); if (b && !props(b).disabled) await props(b).onClick({ stopPropagation() {}, preventDefault() {}, target: {}, currentTarget: {} }); }); await wait(); };
const type = (v) => act(async () => props(find((p) => p.id === 'pay-amount')[0]).onChange({ target: { value: String(v) } }));
const billRow = (id) => find((p) => p['data-testid'] === 'bill' && p['data-bill'] === id)[0];
const tick = async (id = 'B1') => { const box = find((p) => p.type === 'checkbox', billRow(id))[0]; await act(async () => { if (box && !props(box).disabled && !props(box).checked) props(box).onChange({}); }); };
const text = () => document.body.textContent;
const notes = () => find((p) => p['data-waiting-payment']).map((el) => [props(el)['data-waiting-payment'], el.textContent]);
const queue = async () => (await outbox.allOps()).map((o) => [o.table, o.payload.p_amount]);
const connect = (on) => { online = on; S.offline = !on; };
const sync = async () => { await act(async () => (await import('../lib/offline/syncEngine')).pushOutbox()); await wait(150); };

const show = async (page, path = '/x') => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route } = await import('react-router-dom');
  const { NotificationProvider, useNotifications } = await import('../context/NotificationContext');
  const { default: Page } = page === 'suppliers' ? await import('./Suppliers.jsx') : page === 'ledger' ? await import('./SupplierLedger.jsx') : await import('./purchases/index.jsx');
  const Notices = () => { const { notifications } = useNotifications(); React.useEffect(() => { for (const n of notifications) if (!S.said.includes(n.message)) S.said.push(n.message); }, [notifications]); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[path]}><NotificationProvider><Notices /><Routes><Route path={page === 'ledger' ? '/l/:id' : '*'} element={<Page />} /></Routes></NotificationProvider></MemoryRouter>); });
  await wait(150);
};
const leave = async () => { await act(async () => root.unmount()); await rest(); };
const enqueue = (table, id, amount, more) => outbox.enqueue({ table, type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_supplier_id: 'sup', p_amount: amount, p_method: 'CASH', p_date: '2026-12-29', ...more } });
const payAll = async (amount = 350) => { await press(/^Pay$/); await type(amount); await press(/^Pay ₹/); };

beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(S, { bills: [bill('B1', 350)], pays: [], sent: [], said: [], refuse: null, lost: false, offline: false });
  online = true;
  Object.defineProperty(globalThis.navigator, 'onLine', { get: () => online, configurable: true });
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  await emptyDevice();
  outbox = await import('../lib/offline/outbox'); outbox.setActiveOwner('t1'); await outbox.clearOps();
});
afterEach(async () => {
  online = true; await leave(); await outbox.clearOps(); outbox.setActiveOwner(null); delete globalThis.navigator.onLine; dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks();
});

describe('the whole supplier, paid offline on the desktop app', () => {
  it('is said, taken off what is owed, and cannot be paid again; sent once, and the state clears', async () => {
    await show('suppliers'); connect(false);
    expect(buttons(/^Pay$/)).toHaveLength(1);
    await payAll();
    expect(notes()).toEqual([['waiting', expect.stringMatching(/₹350\.00 to Kerala Traders is waiting to send/)]]);
    expect(text()).toMatch(/₹350\.00 waiting to send/); expect(text()).not.toMatch(/Settled/);
    expect(buttons(/^Pay$/)).toHaveLength(0);
    connect(true); await sync();
    expect(S.sent).toEqual([['settle_supplier_payment', expect.any(String), 350]]); expect(S.bills[0].paid_amount).toBe(350);
    expect(notes()).toEqual([]); expect(await queue()).toEqual([]); expect(buttons(/^Pay$/)).toHaveLength(0);
  });

  it('it is still there after the page is opened again, offline', async () => {
    await show('suppliers'); connect(false); await payAll(); await leave();
    await show('suppliers');
    expect(notes()).toHaveLength(1); expect(buttons(/^Pay$/)).toHaveLength(0);
  });

  it('a part: only the rest can be paid, not more', async () => {
    await show('suppliers'); connect(false); await payAll(250);
    await press(/^Pay$/); expect(text()).toMatch(/You owe ₹100\.00, after ₹250\.00 that waits to be sent/);
    await type(150); await press(/^Pay ₹/);
    expect(text()).toMatch(/only ₹100\.00 is still due/); expect(text()).not.toMatch(/may have been saved/);
    await type(100); await press(/^Pay ₹/);
    expect(await queue()).toEqual([['settle_supplier_payment', 250], ['settle_supplier_payment', 100]]);
  });

  it('refused by the server: due again, with the reason; the same amount again is one payment', async () => {
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.refuse = 'The books are closed for this date'; await sync();
    expect(notes()).toEqual([['refused', expect.stringMatching(/did not record.*The books are closed for this date\. It is due again/)]]);
    expect(buttons(/^Pay$/)).toHaveLength(1);
    window.confirm = vi.fn(() => false); await payAll(); expect(await queue()).toHaveLength(1);
    await press(/^Cancel$/);
    window.confirm = vi.fn(() => true); await payAll();
    expect(window.confirm.mock.calls[0][0]).toMatch(/books are closed.*only one of them is recorded/s);
    S.refuse = null; await sync();
    expect(S.pays.map((p) => p.amount)).toEqual([350]); expect(await queue()).toEqual([]); expect(notes()).toEqual([]);
  });

  it('no clear answer: goes on waiting, never "not saved", and can be read again; recorded after all, it is taken off once', async () => {
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.lost = true; await sync();
    connect(true);
    expect(S.pays).toHaveLength(1);
    expect(notes()).toEqual([['unsure', expect.stringMatching(/may be recorded already/)]]); expect(text()).not.toMatch(/not saved/i);
    expect(buttons(/^Pay$/)).toHaveLength(0);
    await press(/^Read again$/); await wait(150);
    expect(notes()).toEqual([]); expect(buttons(/^Pay$/)).toHaveLength(0);
    S.lost = false; await sync(); expect(S.pays).toHaveLength(1);
  });

  it('sent, and the list cannot be read after that: still taken off', async () => {
    await show('suppliers'); connect(false); await payAll();
    S.offline = false; await sync();   // it goes out, and no list is read: the browser says there is no network
    expect(await queue()).toEqual([]); expect(notes()).toEqual([['sent', expect.any(String)]]); expect(buttons(/^Pay$/)).toHaveLength(0);
    connect(true); await press(/^Read again$/); await wait(150);
    expect(notes()).toEqual([]); expect(buttons(/^Pay$/)).toHaveLength(0);
  });
});

describe('two tabs', () => {
  it('paid in the other tab: this one shows it, and holds the dialog that is open', async () => {
    await show('suppliers'); connect(false); await press(/^Pay$/); await type(350);
    await act(async () => { await enqueue('settle_supplier_payment', 'SUPP-OTHER', 350); }); await wait();
    expect(notes()).toHaveLength(1); expect(text()).toMatch(/already covered by a payment waiting to be sent from this computer\. Nothing more is due/);
    expect(await queue()).toHaveLength(1);
  });

  it('paid in the other tab a moment before this one is pressed: the queue is asked, and nothing is added', async () => {
    await show('suppliers'); connect(false); await press(/^Pay$/); await type(350);
    const go = props(buttons(/^Pay ₹/).at(-1)).onClick;   // the page has not heard of the other one
    await enqueue('settle_supplier_payment', 'SUPP-OTHER', 350);
    await act(async () => { await go(); }); await wait();
    expect(await queue()).toHaveLength(1);
  });
});

describe('one bill', () => {
  it('Purchases: paid offline it is not due, and the words are true; sent once', async () => {
    await show('purchases'); connect(false);
    await tick(); await press(/^Record payment/); await press(/^Record payment/);   // the bar's, then the dialog's
    expect(await queue()).toEqual([['settle_purchase_payment', 350]]);
    expect(S.said.join(' ')).toMatch(/saved on this computer/); expect(S.said.join(' ')).not.toMatch(/recorded/);
    expect(notes()).toHaveLength(1); expect(text()).toMatch(/Waiting to send/); await tick(); await press(/^Record payment/); expect(await queue()).toHaveLength(1);
    connect(true); await sync();
    expect(S.sent).toHaveLength(1); expect(S.bills[0].paid_amount).toBe(350); expect(notes()).toEqual([]);
  });

  it('Purchases: a payment to the whole supplier that waits is on its oldest bill', async () => {
    S.bills = [bill('B1', 350, '2026-12-01'), bill('B2', 90)];
    await enqueue('settle_supplier_payment', 'SUPP-W', 350); connect(true);
    await show('purchases');
    const row = (id) => billRow(id).textContent;
    expect(row('B1')).toMatch(/Waiting to send/); expect(row('B2')).not.toMatch(/Waiting to send/); expect(row('B2')).toMatch(/90\.00/);
  });

  it('money on account: the supplier is paid in full, and none of the bills is still to pay', async () => {
    S.bills = [bill('B1', 350, '2026-12-01'), bill('B2', 350)];
    pay({ p_id: 'SUPP-ADV' }, 350, null);
    await enqueue('settle_supplier_payment', 'SUPP-W', 350);
    await show('purchases');
    for (const id of ['B1', 'B2']) expect(billRow(id).textContent).toMatch(/Waiting to send/);
  });

  it('the supplier ledger: the amount due is without it, the closing balance is the server\'s, no Pay on the bill', async () => {
    await enqueue('settle_purchase_payment', 'SUPP-L', 350, { p_purchase_id: 'B1' });
    await show('ledger', '/l/sup');
    await press(/^All$/);
    expect(notes()).toHaveLength(1); expect(text()).toMatch(/Amount due₹0\.00after ₹350\.00 waiting to send/); expect(text()).toMatch(/Closing balance₹350\.00/);
    expect(buttons(/^Pay$/)).toHaveLength(0);
  });
});
