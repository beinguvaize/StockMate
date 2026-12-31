import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';

/**
 * The desktop app, a supplier owed ₹350. A payment made offline waits in this computer's queue: it is said, taken
 * off what is due, and not paid a second time, whatever page is open, after a restart too, until a list read from the
 * server has it. The real pages, dialogs, hooks, device copy, notes, queue and sending; the server is a stand-in that
 * takes a whole-supplier payment's id once, and refuses more than a bill line owes, as the two functions do.
 *   S.offline   nothing is answered          S.lists = false   payments go out, no list is read
 *   S.payList = false   only the list of payments is not read
 *   S.lookups = false   a payment cannot be looked up by its id      S.lost   recorded, the answer is lost
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
const pay = (p, amount, bill) => S.pays.push({ id: p.p_id, tenant_id: 't1', amount, purchase_id: bill, supplier_id: 'sup', supplier_name: 'Kerala Traders', date: '2026-12-20', created_at: new Date().toISOString(), payment_method: 'CASH', deleted_at: null });
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    const q = { one: false, ids: null, id: null, like: null };
    const run = async () => {
      if (S.offline) return { data: null, error: { message: 'Failed to fetch' } };
      if (q.id || q.like) {
        if (!S.lookups) return { data: null, error: { message: 'Failed to fetch' } };
        const rows = table === 'supplier_payments' ? S.pays.filter((x) => (q.id ? x.id === q.id : x.id.startsWith(q.like))) : [];
        return { data: q.one ? rows[0] || null : rows, error: null };
      }
      if (!S.lists) return { data: null, error: { message: 'Failed to fetch' } };
      if (table === 'supplier_payments' && !S.payList) return { data: null, error: { message: 'Failed to fetch' } };
      if (table === 'purchases' && !q.ids) S.reads = (S.reads || 0) + 1;
      if (table === 'purchases') return { data: S.bills.filter((b) => !q.ids || q.ids.includes(b.id)).map((b) => ({ ...b })), error: null };
      if (table === 'suppliers') return { data: [{ id: 'sup', tenant_id: 't1', name: 'Kerala Traders', balance: 0 }], error: null };
      if (table === 'supplier_payments' && !q.one) return { data: S.pays.filter((x) => !x.deleted_at).map((x) => ({ ...x })), error: null };
      return { data: q.one ? null : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => tracked(run).then(ok, no);
      if (k === 'in') return (_c, ids) => { q.ids = ids; return chain; };
      if (k === 'eq') return (c, v) => { if (c === 'id') q.id = v; return chain; };
      if (k === 'like') return (_c, v) => { q.like = v.replace(/%$/, ''); return chain; };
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
      const no = (words) => ({ data: null, error: Object.assign(new Error(words), { code: 'P0001', status: 400 }) });
      const at = p.p_purchase_id && S.bills.find((x) => x.id === p.p_purchase_id);
      if (at && p.p_amount > at.total_amount - at.paid_amount) return no(`Payment is more than this bill still owes: ${(at.total_amount - at.paid_amount).toFixed(2)} due`);
      if (!S.pays.some((x) => x.id === p.p_id)) {
        const b = S.bills.find((x) => (p.p_purchase_id ? x.id === p.p_purchase_id : x.paid_amount < x.total_amount));
        pay(p, p.p_amount, b?.id || null);
        if (b) Object.assign(b, { paid_amount: b.paid_amount + p.p_amount, updated_at: S.pays.at(-1).created_at });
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

const bill = (id, total, date = '2026-12-20') => ({ id, bill_id: id, bill_no: `N-${id}`, tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Kerala Traders', date, created_at: `${date}T10:00:00Z`, updated_at: `${date}T10:00:00Z`, payment_type: 'CREDIT', total_amount: total, paid_amount: 0, quantity: 1 });
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root; let outbox; let journal; let online;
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
/** Without a connection: a sync that starts by itself cannot send it in the middle of the test. */
const queueOffline = async (...a) => { connect(false); await act(async () => { await enqueue(...a); }); await wait(); };
const payAll = async (amount = 350) => { await press(/^Pay$/); await type(amount); await press(/^Pay ₹/); };
const kept = async () => (await journal.readNotes('t1')).filter((n) => !n.dropped).map((n) => n.amount);
const move = async (page, path) => { await leave(); await show(page, path); };
/** The whole program again: every module is loaded anew, only what is on the device is left. */
const restart = async (page, path) => {
  await leave(); vi.resetModules();
  outbox = await import('../lib/offline/outbox'); outbox.setActiveOwner('t1'); journal = await import('../lib/supplierPaymentJournal');
  await show(page, path);
};
const payBill = async () => { await tick(); await press(/^Record payment/); await press(/^Record payment/); };

beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(S, { bills: [bill('B1', 350)], pays: [], sent: [], said: [], refuse: null, lost: false, offline: false, lists: true, payList: true, lookups: true });
  online = true;
  Object.defineProperty(globalThis.navigator, 'onLine', { get: () => online, configurable: true });
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  await emptyDevice();
  journal = await import('../lib/supplierPaymentJournal');
  for (const n of await journal.readNotes('t1')) await journal.forgetNote(n.id);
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
    expect(notes()).toEqual([['waiting', expect.stringMatching(/₹350\.00 to Kerala Traders \(CASH.*\) is waiting to send/)]]);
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

  it('refused by the server: due, with its reason, and nothing else can be paid to them while it is in the queue', async () => {
    S.bills = [bill('B1', 900)];
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.refuse = 'The books are closed for this date'; await sync(); await sync();
    expect(notes()).toEqual([['refused', expect.stringMatching(/did not record.*₹350\.00.*CASH.*The books are closed for this date\. It is not taken off what is due/)]]);
    expect(text()).not.toMatch(/due again/); expect(text()).toMatch(/900\.00/);
    await press(/^Pay$/); await type(100);
    expect(text()).toMatch(/Paying waits: the payment of ₹350\.00 to Kerala Traders \(CASH.*books are closed.*tried again at each sync/);
    expect(props(buttons(/^Pay ₹/).at(-1)).disabled).toBeTruthy();
    expect(await queue()).toHaveLength(1);
  });

  it('refused: a second payment of the same amount is not taken for it, also when the dialog was open before the refusal', async () => {
    S.bills = [bill('B1', 900)];
    await show('suppliers'); connect(false); await payAll();
    await press(/^Pay$/); await type(350);
    const go = props(buttons(/^Pay ₹/).at(-1)).onClick;
    connect(true); S.refuse = 'The books are closed for this date'; await sync();
    await act(async () => { await go(); }); await wait();
    expect(await queue()).toHaveLength(1); expect(window.confirm).not.toHaveBeenCalled();
  });

  it('refused, taken out of the queue: asked first, then it can be paid again, once', async () => {
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.refuse = 'The books are closed for this date'; await sync(); S.refuse = null;
    await press(/^Take it out of the queue$/);
    expect(window.confirm).toHaveBeenCalledTimes(1);
    expect(await queue()).toEqual([]); expect(notes()).toEqual([]); expect(await kept()).toEqual([]);
    await payAll(); await sync();
    expect(S.pays.map((p) => p.amount)).toEqual([350]);
  });

  it('taken out with a double click: asked once, whether the answer is yes or no', async () => {
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.refuse = 'The books are closed for this date'; await sync();
    const twice = async (second) => { await act(async () => { const click = props(buttons(/^Take it out of the queue$/)[0]).onClick; const at = performance.now(); await Promise.all([click({ detail: 1, timeStamp: at }), click(second(at))]); }); await wait(); };
    window.confirm = vi.fn(() => false);
    await twice((at) => ({ detail: 2, timeStamp: at + 9999 })); expect(window.confirm).toHaveBeenCalledTimes(1);
    await act(async () => { const at = performance.now(); await props(buttons(/^Take it out of the queue$/)[0]).onClick({ detail: 1, timeStamp: at }); await props(buttons(/^Take it out of the queue$/)[0]).onClick({ detail: 1, timeStamp: at }); });
    expect(window.confirm).toHaveBeenCalledTimes(2); expect(await queue()).toHaveLength(1);
    window.confirm = vi.fn(() => true);
    await twice((at) => ({ detail: 1, timeStamp: at + 9999 })); expect(window.confirm).toHaveBeenCalledTimes(1); expect(await queue()).toEqual([]);
  });

  it('refused, and the server cannot be asked, or has it after all: it is not taken out', async () => {
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.refuse = 'The books are closed for this date'; await sync();
    S.lookups = false; await press(/^Take it out of the queue$/);
    expect(await queue()).toHaveLength(1); expect(text()).toMatch(/Nothing was changed for the payment of ₹350\.00.*could not be asked/);
    S.lookups = true; pay({ p_id: (await outbox.allOps())[0].payload.p_id }, 350, 'B1');
    await press(/^Take it out of the queue$/);
    expect(await queue()).toHaveLength(1); expect(text()).toMatch(/the server has this payment/);
  });

  it('no clear answer: goes on waiting, never "not saved", and can be read again; recorded after all, it is taken off once', async () => {
    await show('suppliers'); connect(false); await payAll();
    connect(true); S.lost = true; await sync();
    connect(true);
    expect(S.pays).toHaveLength(1);
    expect(notes()).toEqual([['unsure', expect.stringMatching(/may already be recorded/)]]); expect(text()).not.toMatch(/not saved/i);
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

describe('sent, and the lists are not read again: taken off until a list from the server has it', () => {
  const sentUnread = async () => { await show('suppliers'); connect(false); await payAll(); connect(true); S.lists = false; await sync(); expect(S.pays).toHaveLength(1); expect(await queue()).toEqual([]); };
  const heldEverywhere = async (go) => {
    await go('suppliers'); expect(notes()).toEqual([['sent', expect.stringMatching(/was sent.*taken off/)]]); expect(buttons(/^Pay$/)).toHaveLength(0);
    await go('purchases'); expect(notes()).toHaveLength(1); expect(billRow('B1').textContent).toMatch(/Waiting to send/); await payBill(); expect(await queue()).toEqual([]);
    await go('ledger', '/l/sup'); expect(text()).toMatch(/Amount due₹0\.00/); await press(/^All$/); expect(buttons(/^Pay$/)).toHaveLength(0);
    await go('suppliers'); expect(notes()).toHaveLength(1); expect(buttons(/^Pay$/)).toHaveLength(0);
  };
  const seen = async (page) => { S.lists = true; await move(page); expect(notes()).toEqual([]); expect(buttons(/^Pay$/)).toHaveLength(0); expect(S.pays).toHaveLength(1); };

  it('other pages, and back', async () => { await sentUnread(); await heldEverywhere(move); await seen('suppliers'); });
  it('the program closed and opened again', async () => { await sentUnread(); await heldEverywhere(restart); await seen('suppliers'); });
  it('a page that shows none of it was open when it was sent', async () => {
    await show('suppliers'); connect(false); await payAll(); await leave();
    connect(true); S.lists = false; await (await import('../lib/offline/syncEngine')).pushOutbox();
    expect(S.pays).toHaveLength(1);
    await show('suppliers'); expect(notes()).toHaveLength(1); expect(buttons(/^Pay$/)).toHaveLength(0);
    await seen('purchases'); await move('suppliers'); expect(notes()).toEqual([]); expect(await kept()).toEqual([]);
  });
  it('the notes go once the device copy has it, and only then', async () => {
    await sentUnread(); expect(await kept()).toEqual([350]);
    await move('purchases'); expect(await kept()).toEqual([350]);
    S.lists = true; await press(/^Read again$/); await wait(150); await move('suppliers');
    expect(await kept()).toEqual([]); expect(notes()).toEqual([]);
  });
  it('it left the queue without being recorded: held, and due again only when the person says so', async () => {
    await show('suppliers'); connect(false); await payAll(); await act(async () => { for (const o of await outbox.allOps()) await outbox.removeOp(o.opId); });
    connect(true); await move('suppliers'); await wait(150);
    expect(notes()).toEqual([['missing', expect.stringMatching(/the server does not have it.*still taken off/)]]); expect(buttons(/^Pay$/)).toHaveLength(0);
    await press(/^Make it due again$/); await wait(150);
    expect(notes()).toEqual([]); expect(buttons(/^Pay$/)).toHaveLength(1);
  });
  it('the lists on the screen have it, the device copy does not: the note stays, and it is held after a restart', async () => {
    await show('suppliers'); connect(false); await payAll(); connect(true);
    const real = IDBObjectStore.prototype.put;
    const spy = vi.spyOn(IDBObjectStore.prototype, 'put').mockImplementation(function put(v) { if (this.name === 'supplier_payments' || v?.table === 'supplier_payments' || this.name === 'purchases' || v?.table === 'purchases') throw new Error('disk'); return real.call(this, v); });
    await sync(); await press(/^Read again$/);
    expect(S.pays).toHaveLength(1); expect(notes()).toEqual([]); expect(await kept()).toEqual([350]);
    spy.mockRestore(); S.lists = false; await restart('suppliers');
    expect(notes()).toEqual([['sent', expect.any(String)]]); expect(buttons(/^Pay$/)).toHaveLength(0);
  });
  it('just sent, and only the bills were read after that: nothing more is paid until the list of payments was', async () => {
    S.bills = [bill('B1', 900)];
    await show('suppliers'); connect(false); await payAll(); connect(true); S.payList = false; await sync();
    expect(S.pays).toHaveLength(1); expect(notes()).toHaveLength(1);
    await payAll(100);
    expect(await queue()).toEqual([]); expect(text()).toMatch(/was just sent, and this computer has not read it back/);
    S.payList = true; await press(/^Cancel$/); await press(/^Read again$/); await payAll(100);
    expect(await queue()).toEqual([['settle_supplier_payment', 100]]);
  });
  it('the notes cannot be read: nothing is paid', async () => {
    await show('suppliers'); connect(false); await press(/^Pay$/); await type(350);
    const real = IDBIndex.prototype.getAll;
    vi.spyOn(IDBIndex.prototype, 'getAll').mockImplementation(function getAll(...a) { if (this.objectStore.name === 'payments') throw new Error('disk'); return real.apply(this, a); });
    await press(/^Pay ₹/);
    expect(await queue()).toEqual([]); expect(text()).toMatch(/already paid could not be read, so this could be paid twice/);
  });
  it('the notes cannot be written: nothing is paid', async () => {
    await show('suppliers'); connect(false); await press(/^Pay$/); await type(350);
    const real = IDBObjectStore.prototype.put;
    vi.spyOn(IDBObjectStore.prototype, 'put').mockImplementation(function put(v) { if (this.name === 'payments') throw new Error('disk'); return real.call(this, v); });
    await press(/^Pay ₹/);
    expect(await queue()).toEqual([]); expect(text()).toMatch(/could not store the payment/);
  });
});

describe('a bill payment whose answer is lost, refused when it is sent again', () => {
  const lostThenRefused = async () => {
    await show('purchases'); connect(false); await payBill();
    connect(true); S.lists = false; S.lost = true; await sync();
    expect(S.pays).toHaveLength(1);
  };
  it('looked up: it is recorded. Never called unrecorded or due, on any page; not paid twice', async () => {
    await lostThenRefused(); S.lost = false; await sync();
    expect((await outbox.allOps())[0].lastError).toMatch(/more than this bill still owes: 0\.00 due/);
    for (const page of ['purchases', 'suppliers']) {
      await move(page);
      expect(notes()).toEqual([['unsure', expect.stringMatching(/may already be recorded/)]]);
      expect(text()).not.toMatch(/did not record|due again/); expect(buttons(/^Pay$/)).toHaveLength(0);
    }
    S.lists = true; await move('suppliers'); expect(notes()).toEqual([]); expect(S.pays).toHaveLength(1); expect(buttons(/^Pay$/)).toHaveLength(0);
  });
  it('recorded, and deleted on the server later: due again after the next try, not held for ever', async () => {
    await lostThenRefused(); S.lost = false; S.lists = true; await sync();
    S.pays[0].deleted_at = new Date().toISOString(); Object.assign(S.bills[0], { paid_amount: 0, updated_at: S.pays[0].deleted_at }); S.refuse = 'duplicate key value';
    await sync(); await move('suppliers');
    expect(notes()).toEqual([]); expect(buttons(/^Pay$/)).toHaveLength(1);
  });
  it('it cannot be looked up: held, and can be read again', async () => {
    S.lookups = false; await lostThenRefused(); S.lost = false; await sync(); await move('suppliers');
    expect(notes()).toEqual([['unsure', expect.stringMatching(/refused the last try.*may already be recorded/)]]);
    expect(buttons(/^Read again$/)).toHaveLength(1); expect(buttons(/^Pay$/)).toHaveLength(0);
  });
  it('looked up and not there: refused, with the reason', async () => {
    await show('purchases'); connect(false); await payBill(); connect(true); S.refuse = 'Bill is locked'; await sync();
    expect(notes()).toEqual([['refused', expect.stringMatching(/Bill is locked/)]]);
    await tick(); await press(/^Record payment/); expect(text()).toMatch(/Paying waits: the payment of ₹350\.00/); await press(/^Record payment/);
    expect(await queue()).toHaveLength(1);
  });
  it('refused because it was paid from elsewhere: the page that is open reads the bill again, once, and says it is settled', async () => {
    await show('purchases'); connect(false); await payBill();
    pay({ p_id: 'SUPP-ELSEWHERE' }, 350, 'B1'); Object.assign(S.bills[0], { paid_amount: 350, updated_at: S.pays[0].created_at });
    connect(true); await sync(); await wait(150);
    expect(notes()).toEqual([['refused', expect.stringMatching(/^This bill is settled, but a refused payment/)]]);
    const reads = S.reads; await sync(); await sync(); expect(S.reads).toBe(reads);
  });
  it('refused, then the bill is paid from elsewhere: still said, with the button, not in the way; taken out, it is never sent', async () => {
    S.bills = [bill('B1', 350, '2026-12-01'), bill('B2', 90)];
    await show('purchases'); connect(false); await payBill(); connect(true); S.refuse = 'Bill is locked'; await sync();
    expect(notes()).toHaveLength(1);
    pay({ p_id: 'SUPP-ELSEWHERE' }, 350, 'B1'); Object.assign(S.bills[0], { paid_amount: 350, updated_at: S.pays[0].created_at });
    for (const page of ['purchases', 'suppliers']) {
      await move(page); await sync();
      expect(notes()).toEqual([['refused', expect.stringMatching(/^This bill is settled, but a refused payment of ₹350\.00.*Bill is locked.*Take it out\./)]]);
      expect(buttons(/^Take it out of the queue$/)).toHaveLength(1); expect(text()).not.toMatch(/Payment refused/);
    }
    await payAll(90); expect((await queue()).map((q) => q[1])).toEqual([350, 90]);
    await press(/^Take it out of the queue$/); expect((await queue()).map((q) => q[1])).toEqual([90]);
    S.pays = []; Object.assign(S.bills[0], { paid_amount: 0, updated_at: new Date().toISOString() }); S.refuse = null;   // the other device takes its payment back
    await sync(); expect(S.pays.map((p) => p.amount)).toEqual([90]);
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
    await show('purchases'); await queueOffline('settle_supplier_payment', 'SUPP-W', 350);
    const row = (id) => billRow(id).textContent;
    expect(row('B1')).toMatch(/Waiting to send/); expect(row('B2')).not.toMatch(/Waiting to send/); expect(row('B2')).toMatch(/90\.00/);
  });

  it('money on account: the supplier is paid in full, and none of the bills is still to pay', async () => {
    S.bills = [bill('B1', 350, '2026-12-01'), bill('B2', 350)];
    pay({ p_id: 'SUPP-ADV' }, 350, null);
    await show('purchases'); await queueOffline('settle_supplier_payment', 'SUPP-W', 350);
    for (const id of ['B1', 'B2']) expect(billRow(id).textContent).toMatch(/Waiting to send/);
  });

  it('the supplier ledger: the amount due is without it, the closing balance is the server\'s, no Pay on the bill', async () => {
    await show('ledger', '/l/sup'); await queueOffline('settle_purchase_payment', 'SUPP-L', 350, { p_purchase_id: 'B1' });
    await press(/^All$/);
    expect(notes()).toHaveLength(1); expect(text()).toMatch(/Amount due₹0\.00after ₹350\.00 waiting to send/); expect(text()).toMatch(/Closing balance₹350\.00/);
    expect(buttons(/^Pay$/)).toHaveLength(0);
  });
});
