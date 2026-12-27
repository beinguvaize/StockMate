import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../../test/calm';

/**
 * payAgain.test.jsx again, with the real usePurchases, the real offline cache and the
 * real notices. In an ordinary web shop the list shows this device's copy first, and
 * the server's rows come a moment later.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
const notes = () => Array.from({ length: window.localStorage.length }, (_, i) => window.localStorage.key(i)).filter((k) => k.startsWith('sm:bill-payment:')).map((k) => [k, JSON.parse(window.localStorage.getItem(k))]);
const settle = (p) => {
  const b = S.bills.find((x) => x.id === p.p_purchase_id);
  if (S.pays.has(p.p_id)) return { code: '23505', status: 409, message: 'duplicate key value violates unique constraint "supplier_payments_pkey"' };
  if (p.p_amount > b.total_amount - b.paid_amount + 0.005) return { code: 'P0001', status: 400, message: 'more than this bill still owes' };
  S.pays.set(p.p_id, { id: p.p_id, tenant_id: 't1', amount: p.p_amount, purchase_id: b.id, supplier_id: 'sup', payment_method: p.p_method, date: p.p_date, deleted_at: null });
  b.paid_amount += p.p_amount;
  return null;
};
vi.mock('../../lib/supabase', () => {
  const from = (table) => {
    const q = { ids: null, id: null, one: false };
    const run = async () => {
      const list = table === 'purchases' && !q.ids;
      await new Promise((r) => { setTimeout(r, list ? S.listDelay : 1); });
      if (!q.ids && !q.id && !q.one) S.reads.push(table);
      if (list) return { data: (S.oldList ? S.oldList() : S.bills).map((b) => ({ ...b })), error: null };
      if (S.lookDelay && q.one) await new Promise((r) => { setTimeout(r, S.lookDelay); });
      if (S.down && (q.ids || q.one)) return { data: null, error: { message: 'Failed to fetch' } };
      if (table === 'purchases') return { data: S.bills.filter((b) => q.ids.includes(b.id)).map((b) => ({ id: b.id, paid_amount: String(b.paid_amount) })), error: null };
      if (table === 'suppliers') return { data: [{ id: 'sup', tenant_id: 't1', name: 'Supplier', balance: 0 }], error: null };
      if (table === 'supplier_payments') return { data: q.one ? S.pays.get(q.id) || null : S.oldPays ? [] : [...S.pays.values()], error: null };
      return { data: q.one ? null : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => (!q.ids && !q.id && !q.one ? tracked(run) : run()).then(ok, no);
      if (k === 'in') return (_c, ids) => { q.ids = ids; return chain; };
      if (k === 'eq') return (c, v) => { if (c === 'id') q.id = v; return chain; };
      if (k === 'maybeSingle') return () => { q.one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return {
    supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => {
      if (fn !== 'settle_purchase_payment') { S.other.push(fn); return { data: null, error: null }; }
      S.sent.push(p);
      S.first?.();
      if (S.slow) await S.slow;
      const lost = { data: null, error: new TypeError('Failed to fetch') };
      S.noted = notes();
      if (S.fault === 'late') { S.arrive = () => settle(p); return lost; }
      if (S.fault === 'busy') return { data: null, error: { code: '57014', status: 500, message: 'canceling statement due to statement timeout' } };
      if (S.fault === 'no') return { data: null, error: { code: 'P0001', status: 400, message: 'the day is closed' } };
      const error = settle(p);
      return S.fault === 'lost' ? lost : { data: null, error };
    },
  };
});
vi.mock('../../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => S.local, outboxEnabled: () => S.local }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: S.shop, businessProfile: {} }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const NONE = [];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: NONE, inventoryLocations: NONE, loading: false }) }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./components/BillRegister', () => ({ default: (p) => { S.register = p; return null; } }));
const SUPPLIERS = [{ id: 'sup', name: 'Supplier' }, { id: 'sup2', name: 'Other' }];
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ suppliers: SUPPLIERS, loading: false }) }));
vi.mock('../../hooks/useSupplierBillsAnswer', () => ({ default: () => 'answered', useSupplierBillsAnswer: () => 'answered' }));
vi.mock('../../components/suppliers/PaySupplierDialog', () => ({ default: (p) => { S.dialog = p; return null; } }));
vi.mock('./components/BillEditForm', () => ({ default: (p) => { S.edit = p; return null; } }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(document.body, test);
const button = (word) => find((p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
// Many short acts: React draws nothing until an act ends, a browser draws at once.
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const bill = (id = 'B1') => S.register.bills.find((b) => b.id === id);
const box = () => find((p) => p.id === 'pay-amount')[0];
const held = () => find((p) => p['data-testid'] === 'pay-held')[0];
const open = (id) => act(async () => S.register.onPay(bill(id)));
const press = (word) => act(async () => { await props(button(word)).onClick(); });
const pay = async (amount, id) => { await open(id); await act(async () => props(box()).onChange({ target: { value: amount } })); await press('Record payment'); };
const money = () => [...S.pays.values()].reduce((t, p) => t + p.amount, 0);
const said = (re) => S.said.filter((n) => re.test(n.message));
const onScreen = (re) => S.screen.filter((n) => re.test(n.message));
const READ = /^Read again from the server/; const FAILED = /could not be read again/;

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, {
    bills: [{ id: 'B1', bill_id: 'B1', bill_no: 'N-7', tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 }].flatMap((b) => [b, { ...b, id: 'B2', bill_id: 'B2', bill_no: 'N-8', supplier_id: 'sup2', supplier_name: 'Other' }]),
    pays: new Map(), sent: [], other: [], said: [], screen: [], fault: null, listDelay: 20, lookDelay: 0, down: false, arrive: null, shop: 't1', oldList: null, oldPays: false, reads: [], slow: null, copy: null, noted: null, first: null, dialog: null, register: null, edit: null,
  });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
const noLine = async () => { const { wasSeen } = await import('../../lib/billPaymentNotes'); await act(async () => wasSeen('t1', ['B1', 'B2'])); };   // not for the next test
afterEach(async () => { await noLine(); await act(async () => root.unmount()); await rest(); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

const show = async (ledger = false) => {
  const { putRecords } = await import('../../lib/offline/cache.js');
  await putRecords('purchases', (S.copy || S.bills).map((b) => ({ ...b })));
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route, useNavigate } = await import('react-router-dom');
  const { NotificationProvider, useNotifications } = await import('../../context/NotificationContext');
  const { default: Page } = await import('./index.jsx'); const { default: Ledger } = await import('../SupplierLedger.jsx');
  const Notices = () => {
    const { notifications } = useNotifications();
    S.go = useNavigate();
    React.useEffect(() => { S.screen = notifications; for (const n of notifications) if (!S.said.some((x) => x.id === n.id)) S.said.push(n); }, [notifications]);
    return null;
  };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[ledger ? '/ledger/sup' : '/purchases']}><NotificationProvider><Notices /><Routes><Route path="/away" element={null} /><Route path="/ledger/:id" element={<Ledger />} /><Route path="*" element={<Page />} /></Routes></NotificationProvider></MemoryRouter>); });
  await wait(100);
};

describe.each([['the server first', false], ['an ordinary web shop: this device\'s copy first', true]])('%s', (_n, local) => {
  beforeEach(async () => { S.local = local; await show(); });

  it('the list comes later than the answer: read again is said once, with the bill, and never that it could not be read', async () => {
    S.listDelay = 150; S.fault = 'lost';
    await pay('200'); await open();
    expect(held()).toBeTruthy();
    await wait(400);
    expect(bill().paid).toBe(200);
    expect(props(box()).value).toBe('300.00');
    expect(said(READ).map((n) => n.message)).toEqual([expect.stringMatching(/₹200\.00 is paid on bill N-7 of 20 Dec 2026 \(Supplier\), ₹300\.00 is still due\.$/)]);
    expect(said(FAILED)).toEqual([]);
  });

  it('three failed reads leave one notice, and the good read takes its place', async () => {
    S.fault = 'lost'; S.down = true;
    await pay('200'); await wait(); await open();
    await press('Reload and check'); await wait(); await press('Reload and check'); await wait();
    expect(said(FAILED)).toHaveLength(3);
    expect(onScreen(FAILED).map((n) => n.message)).toEqual([expect.stringContaining('Bill N-7 of 20 Dec 2026 (Supplier) could not be read again')]);
    S.down = false;
    await press('Reload and check'); await wait(150);
    expect(onScreen(FAILED)).toEqual([]);
    expect(onScreen(READ)).toHaveLength(1);
  });

  it('the payment arrives after the read: the next Pay finds it, sends nothing and offers the rest', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100);
    expect(onScreen(READ)[0].message).toMatch(/₹0\.00 is paid.*payment of ₹200\.00 that had no answer is not there now, but it may still arrive/);
    S.fault = null; S.arrive();
    await pay('200'); await wait(150);
    expect(money()).toBe(200);
    expect(S.sent).toHaveLength(1);
    expect(props(box()).value).toBe('300.00');
    expect(said(/^Nothing was sent/)).toHaveLength(1);
    expect(onScreen(READ).map((n) => n.message)).toEqual([expect.stringMatching(/₹200\.00 is paid.*still due\.$/)]);
  });

  it('the payment is still not there: asked first, "no" sends nothing and keeps what was typed, "yes" pays', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100);
    S.fault = null;
    globalThis.confirm.mockImplementation((t) => !/may still arrive/.test(t));
    await pay('150'); await wait(100);
    expect(S.sent).toHaveLength(1);
    expect(props(box()).value).toBe('150');
    globalThis.confirm.mockImplementation(() => true);
    await press('Record payment'); await wait(100);
    expect(money()).toBe(150);
    expect(globalThis.confirm.mock.calls.filter(([t]) => /earlier payment of ₹200\.00/.test(t))).toHaveLength(2);
    expect(globalThis.confirm.mock.calls.at(-1)[0]).toMatch(/^An earlier payment of ₹200\.00 on bill N-7 of 20 Dec 2026 \(Supplier\) .*Pay ₹150\.00 now all the same\?$/);
  });

  describe('left while the earlier payment is looked up', () => {
    const asked = () => globalThis.confirm.mock.calls.filter(([t]) => /may still arrive/.test(t)).length;
    beforeEach(async () => {
      S.fault = 'late';
      await pay('200'); await wait(100);
      S.fault = null; S.lookDelay = 200;
      await open(); await act(async () => props(box()).onChange({ target: { value: '150' } }));
      act(() => { props(button('Record payment')).onClick(); }); await wait(50);
      expect(held()).toBeTruthy();
      S.said = []; S.screen = [];
    });

    it('Cancel: nothing is asked, sent or said', async () => {
      await press('Cancel'); await wait(400);
      expect([asked(), S.sent.length, S.said]).toEqual([0, 1, []]);
      expect(held() || box()).toBeFalsy();
    });

    it('Cancel, and it cannot be looked up: nothing is sent, and no word of the cancelled one', async () => {
      S.down = true;
      await press('Cancel'); await wait(400);
      expect([asked(), S.sent.length, said(/^Nothing was sent/)]).toEqual([0, 1, []]);
    });

    it('Cancel, then another bill: its dialog stays as typed and pays its own', async () => {
      await press('Cancel'); await open('B2');
      await act(async () => props(box()).onChange({ target: { value: '70' } })); await wait(400);
      expect(props(box()).value).toBe('70');
      await press('Record payment'); await wait();
      expect(asked()).toBe(0);
      expect(S.sent.slice(1).map((p) => [p.p_purchase_id, p.p_amount])).toEqual([['B2', 70]]);
    });

    it('Cancel, then the same bill again: only what is pressed now is paid', async () => {
      await press('Cancel'); await open(); await wait(400);
      expect([asked(), S.sent.length]).toEqual([0, 1]);
      await act(async () => props(box()).onChange({ target: { value: '60' } }));
      await press('Record payment'); await wait(400);
      expect(asked()).toBe(1);
      expect(S.sent.slice(1).map((p) => [p.p_purchase_id, p.p_amount])).toEqual([['B1', 60]]);
    });

    it('the page is left: nothing is asked, sent or said', async () => {
      await act(async () => root.unmount()); await new Promise((r) => { setTimeout(r, 500); });
      expect([asked(), S.sent.length, S.said]).toEqual([0, 1, []]);
    });
  });

  it('the page is left while Edit bill looks up an earlier payment: nothing is asked or saved', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100);
    S.fault = null; S.lookDelay = 200;
    await act(async () => S.register.onEdit(bill()));
    act(() => { S.edit.onSave({ billId: 'B1', supplierId: 'sup', paymentType: 'CREDIT', date: '2026-12-20', paidNow: 150, lines: [{ id: 'B1', total_amount: 500 }] }); });
    await wait(50); const edits = S.other.length;
    await act(async () => root.unmount()); await new Promise((r) => { setTimeout(r, 500); });
    expect(globalThis.confirm.mock.calls.filter(([t]) => /may still arrive/.test(t))).toHaveLength(0);
    expect([S.sent.length, S.other.length]).toEqual([1, edits]);
  });

  it('a payment is on its way: no bill can be opened over it, and a second press sends nothing', async () => {
    let answer; S.slow = new Promise((r) => { answer = r; });
    await open(); await act(async () => props(box()).onChange({ target: { value: '150' } }));
    await act(async () => { props(button('Record payment')).onClick(); }); await wait();
    for (const id of ['B1', 'B2']) {
      await open(id);
      expect(props(box()).value).toBe('150');
      expect(props(button('Recording')).disabled).toBe(true);
    }
    S.slow = null; answer(); await wait(150);
    expect(S.sent.map((p) => [p.p_purchase_id, p.p_amount])).toEqual([['B1', 150]]);
    expect(box()).toBeFalsy();
    await open(); expect(props(box()).value).toBe('350.00');
    expect(props(button('Record payment')).disabled).toBeFalsy();
  });

  it('the list is told while a pay dialog is open, so its P key does nothing then', async () => {
    expect(S.register.paying).toBe(false);
    await open(); expect(S.register.paying).toBe(true);
    await press('Cancel'); expect(S.register.paying).toBe(false);
  });

  it('another bill still waits for the list: this one is asked about and paid, the other stays held', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100);
    S.fault = 'lost'; S.oldList = () => S.bills.map((b) => ({ ...b, paid_amount: b.id === 'B2' ? 0 : b.paid_amount }));
    await pay('100', 'B2'); await wait(100);
    S.fault = null;
    await pay('50'); await wait(100);
    expect(globalThis.confirm.mock.calls.filter(([t]) => /earlier payment of ₹200\.00/.test(t))).toHaveLength(1);
    expect(S.sent.map((p) => [p.p_purchase_id, p.p_amount])).toEqual([['B1', 200], ['B2', 100], ['B1', 50]]);
    await open('B2');
    expect(held()).toBeTruthy();
  });

  it('the payment cannot be looked up: the next Pay sends nothing, and says so', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100);
    S.fault = null; S.down = true;
    await pay('200'); await wait(100);
    expect(S.sent).toHaveLength(1);
    expect(held()).toBeTruthy();
    expect(said(/^Nothing was sent/)).toHaveLength(1);
  });

  describe('the words of Edit bill, "being read again now, wait for that"', () => {
    const WAIT = /being read again now/;
    const save = async () => {
      await act(async () => S.register.onEdit(bill()));
      await act(async () => { await S.edit.onSave({ billId: 'B1', supplierId: 'sup', paymentType: 'CREDIT', date: '2026-12-20', paidNow: 200, lines: [{ id: 'B1', total_amount: 500 }] }); });
    };

    it('stay until the bill is read, then the figures take their place', async () => {
      S.fault = 'late'; S.down = true;
      await save(); await wait(100);
      expect(onScreen(WAIT)).toHaveLength(1);
      S.down = false; await open(); await press('Reload and check'); await wait(150);
      expect(onScreen(WAIT)).toEqual([]);
      expect(onScreen(READ)[0].message).toMatch(/payment of ₹200\.00 that had no answer is not there now, but it may still arrive/);
    });

    it('are gone once the bill is read and the payment was there', async () => {
      S.fault = 'lost';
      await save();
      expect(said(WAIT)).toHaveLength(1);
      await wait(150);
      expect(onScreen(WAIT)).toEqual([]);
      expect(onScreen(READ)).toHaveLength(1);
    });

    it('are gone after the same amount is paid again', async () => {
      S.fault = 'late';
      await save(); await wait(150);
      S.fault = null;
      await pay('200'); await wait(150);
      expect(money()).toBe(200);
      expect(onScreen(/being read again now|may still arrive/)).toEqual([]);
    });

    it('go too when the page was left before the bill was read', async () => {
      S.fault = 'late'; S.down = true;
      await save(); await wait(100);
      expect(onScreen(WAIT)).toHaveLength(1);
      S.down = false;
      await act(async () => S.go('/away')); await wait(); await act(async () => S.go('/purchases')); await wait(200);
      expect(onScreen(WAIT)).toEqual([]);
    });
  });

  it('a payment lost inside Edit bill: said that the bill is being read, and the next Save finds it', async () => {
    const save = () => act(async () => { await S.edit.onSave({ billId: 'B1', supplierId: 'sup', paymentType: 'CREDIT', date: '2026-12-20', paidNow: 200, lines: [{ id: 'B1', total_amount: 500 }] }); });
    const edit = () => act(async () => S.register.onEdit(bill()));
    S.fault = 'late';
    await edit(); await save();
    expect(said(/could not be confirmed/)[0].message).toMatch(/the bill is being read again now, wait for that/);
    expect(said(/has been read again/)).toEqual([]);
    await wait(100);
    S.fault = null; S.arrive();
    const edits = S.other.length;
    await edit(); await save(); await wait(150);
    expect(S.other).toHaveLength(edits);
    expect(money()).toBe(200);
    expect(said(/^Nothing was saved/)).toHaveLength(1);
  });
});

describe.each([['the server first', false], ['an ordinary web shop: this device\'s copy first', true]])('noted on this device, %s', (_n, local) => {
  const DAY = 24 * 60 * 60 * 1000;
  const unpaid = () => S.bills.map((b) => ({ ...b, paid_amount: 0 }));
  const leave = () => act(async () => root.unmount());
  const lost = (more = {}) => ({ id: 'SUPP-OTHER', line: 'B1', amount: 200, at: Date.now() - 60_000, state: 'lost', ...more });
  const put = (shop, note) => window.localStorage.setItem(`sm:bill-payment:${shop}:${note.id}`, JSON.stringify(note));
  const tell = (newValue) => act(async () => { window.dispatchEvent({ type: 'storage', key: 'sm:bill-payment:t1:SUPP-OTHER', newValue }); });
  beforeEach(async () => { S.local = local; await show(); });

  it('written before the payment is sent, with nothing but ids, amount, time, state, method and date; a plain yes removes it', async () => {
    await pay('200'); await wait(100);
    expect(S.noted).toEqual([[`sm:bill-payment:t1:${S.sent[0].p_id}`, { id: S.sent[0].p_id, line: 'B1', amount: 200, at: expect.any(Number), state: 'sent', ways: [{ method: 'CASH', date: S.sent[0].p_date }] }]]);
    expect(notes()).toEqual([]);
  });

  it('opened again with an old list while the bill cannot be read: held, then the rest is offered', async () => {
    S.fault = 'lost'; S.down = true;
    await pay('200'); await wait(); await leave();
    S.fault = null; S.copy = unpaid(); S.oldList = unpaid;
    await show(); await open();
    expect(held()).toBeTruthy();
    expect(box()).toBeFalsy();
    S.down = false; S.oldList = null;
    await press('Reload and check'); await wait(200);
    expect(props(box()).value).toBe('300.00');
    expect(notes()).toEqual([]);
  });

  it('the bill was read but the list stayed old: opened again, it is still held', async () => {
    S.fault = 'lost'; S.oldList = unpaid;
    await pay('200'); await wait(100); await leave();
    S.fault = null; S.copy = unpaid();
    await show(); await open();
    expect(held()).toBeTruthy();
    expect(money()).toBe(200);
  });

  it('reloaded before the answer: the next page looks for the payment before it pays', async () => {
    await leave();   // what a reload leaves behind: the note, and the payment on the server
    const p = { p_id: 'SUPP-OTHER', p_purchase_id: 'B1', p_supplier_id: 'sup', p_amount: 200 };
    put('t1', lost({ at: Date.now(), state: 'sent' })); S.sent.push(p); settle(p); S.copy = unpaid(); S.oldList = unpaid;
    await show(); await open(); await press('Record payment'); await wait();
    S.oldList = null;
    expect(S.sent).toHaveLength(1);
    expect(said(/^Nothing was sent/)).toHaveLength(1);
  });

  it('Purchases is left while a payment is on its way, and opened again: the bill is held until the answer, then the rest is offered', async () => {
    let answer; S.slow = new Promise((r) => { answer = r; });
    await open(); await act(async () => props(box()).onChange({ target: { value: '200' } }));
    act(() => { props(button('Record payment')).onClick(); }); await wait();
    expect(S.sent).toHaveLength(1); S.slow = null;
    await leave(); await show();
    await open();
    expect(held().textContent).toMatch(/Another payment here is still on its way/);
    expect(box()).toBeFalsy();
    answer(); await wait(200);
    expect(props(box()).value).toBe('300.00');
    expect([S.sent.length, money(), notes()]).toEqual([1, 200, []]);
  });

  it('reloaded before the answer, and the payment is not there yet: asked about, and "yes" sends the same id', async () => {
    await leave(); put('t1', lost({ at: Date.now(), state: 'sent' })); await show();
    await pay('200'); await wait(150);
    expect(globalThis.confirm.mock.calls.filter(([t]) => /still arrive/.test(t))).toHaveLength(1);
    expect(S.sent.map((p) => p.p_id)).toEqual(['SUPP-OTHER']);
    expect(settle(S.sent[0])?.code).toBe('23505');   // the one from before the reload arrives after all
    expect(money()).toBe(200);
  });

  it('another tab has a payment without an answer: read here too', async () => {
    S.pays.set('SUPP-OTHER', { id: 'SUPP-OTHER', amount: 200, purchase_id: 'B1', deleted_at: null }); S.bills[0].paid_amount = 200;
    put('t1', lost()); await tell(JSON.stringify(lost())); await wait(200);
    expect(bill().paid).toBe(200);
    expect(said(READ)).toHaveLength(1);
    expect(notes()).toEqual([]);
  });

  it('another tab settled one: the list is read again, and nothing is said', async () => {
    S.bills[0].paid_amount = 200;
    await tell(null); await wait(200);
    expect(bill().paid).toBe(200);
    expect(S.said).toEqual([]);
  });

  it('the next person signs in: to this shop, the bill is still held; to another shop, nothing of it is seen', async () => {
    S.fault = 'lost'; S.down = true;
    await pay('200'); await wait(); await leave();
    S.fault = null; S.said = []; S.screen = []; S.copy = unpaid(); S.oldList = unpaid; S.shop = 't2';
    await show(); await open();
    expect(held()).toBeFalsy();
    expect(box()).toBeTruthy();
    expect(S.said).toEqual([]);
    await leave(); S.shop = 't1';
    await show(); await open();
    expect(held()).toBeTruthy();
    expect(box()).toBeFalsy();
  });

  it('a note of another shop holds nothing and is not said', async () => {
    await leave(); put('t2', lost()); S.down = true;
    await show(); await open();
    expect(box()).toBeTruthy();
    expect(S.said).toEqual([]);
    expect(notes()).toHaveLength(1);
  });

  describe('"could not be read again, so it cannot be paid yet"', () => {
    const to = (path) => act(async () => S.go(path));
    beforeEach(async () => {
      S.fault = 'late'; S.down = true;
      await pay('200'); await wait(100);
      expect(onScreen(FAILED)).toHaveLength(1);
      S.fault = null;
    });

    it('goes once the bill is read after leaving and coming back', async () => {
      await to('/away'); await wait(); S.down = false;
      await to('/purchases'); await wait(200);
      expect(onScreen(FAILED)).toEqual([]);
      expect(onScreen(READ)).toHaveLength(1);
    });

    it('stays, once, while it still cannot be read', async () => {
      await to('/away'); await wait();
      expect(onScreen(FAILED)).toHaveLength(1);
      await to('/purchases'); await wait(200);
      expect(onScreen(FAILED)).toHaveLength(1);
      await open(); expect(held()).toBeTruthy();
    });

    it('on any page: goes when another tab has settled the payment', async () => {
      await to('/away'); await wait();
      const [key] = notes()[0]; window.localStorage.removeItem(key);
      await act(async () => { window.dispatchEvent({ type: 'storage', key, newValue: null }); });
      expect(onScreen(FAILED)).toEqual([]);
    });

    it('on any page: goes when another tab has read the bill and the payment is not there', async () => {
      await to('/away'); await wait();
      const [key, note] = notes()[0]; const newValue = JSON.stringify({ ...note, state: 'missing' }); window.localStorage.setItem(key, newValue);
      await act(async () => { window.dispatchEvent({ type: 'storage', key, newValue }); });
      expect(onScreen(FAILED)).toEqual([]);
    });

    describe('and one plain line takes its place', () => {
      const ANSWER = 'The earlier payment of ₹200.00 on bill N-7 of 20 Dec 2026 (Supplier) has its answer now. Look at what is paid on the bill before you pay it again.';
      const settledElsewhere = async () => {
        S.arrive(); S.down = false;
        const [key, note] = notes()[0]; const oldValue = JSON.stringify(note); window.localStorage.removeItem(key);
        await act(async () => { window.dispatchEvent({ type: 'storage', key, oldValue, newValue: null }); }); await wait(200);
      };
      const lines = () => onScreen(/N-7/).map((n) => n.message);
      const away = async () => { await to('/away'); await wait(); };

      it('settled in another tab while another page is open: said once, still there on Purchases, and nothing more is asked or sent', async () => {
        await away(); await settledElsewhere();
        expect(lines()).toEqual([ANSWER]);
        const sent = S.sent.length;
        await to('/purchases'); await wait(200); await open();
        expect(lines()).toEqual([ANSWER]);
        expect([props(box()).value, S.sent.length]).toEqual(['300.00', sent]);
      });
      it('it goes when the bill is paid', async () => {
        await away(); await settledElsewhere(); await to('/purchases'); await wait(200);
        globalThis.confirm.mockClear(); await pay('50'); await wait(100);
        expect(lines()).toEqual([]);
        expect(globalThis.confirm).toHaveBeenCalledTimes(1);
        expect(money()).toBe(250);
      });
      it.each([['opened', 'onOpenBill'], ['opened to edit', 'onEdit']])('it goes when the bill is %s', async (_w, press) => {
        await away(); await settledElsewhere(); await to('/purchases'); await wait(200);
        await act(async () => S.register[press](bill('B2'))); await wait();
        expect(lines()).toEqual([ANSWER]);
        if (press === 'onEdit') { await act(async () => S.edit.onCancel()); await wait(); }
        await act(async () => S.register[press](bill())); await wait();
        expect(lines()).toEqual([]);
      });
      it.each([['purchases', true, false], ['payments', false, true]])('opened while the list of %s is still old: it stays until both show the payment', async (_w, oldBills, oldPays) => {
        await away(); if (oldBills) S.oldList = unpaid; S.oldPays = oldPays; await settledElsewhere();
        await to('/purchases'); await wait(200);
        await act(async () => S.register.onOpenBill(bill())); await wait();
        expect(lines()).toEqual([ANSWER]);
        S.oldList = null; S.oldPays = false;
        await act(async () => { window.dispatchEvent({ type: 'storage', key: 'sm:bill-payment:t1:NONE', oldValue: null, newValue: null }); }); await wait(200);
        expect(lines()).toEqual([]);
      });
      const paidReads = () => ['purchases', 'suppliers', 'purchase_returns', 'supplier_payments'].map((t) => S.reads.filter((x) => x === t).length);
      it.each([['opened', 'onOpenBill'], ['opened to edit', 'onEdit']])('the bill is %s with the line on the screen: the lists are read once more; another bill asks for nothing', async (_w, press) => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        S.reads = []; await act(async () => S.register[press](bill('B2'))); await wait(200);
        expect(paidReads()).toEqual([0, 0, 0, 0]);
        if (press === 'onEdit') { await act(async () => S.edit.onCancel()); await wait(); }
        S.oldList = null; await act(async () => S.register[press](bill())); await wait(200);
        expect(paidReads()).toEqual([1, 1, 1, 1]);
        expect(lines()).toEqual([]);
        if (press === 'onEdit') { await act(async () => S.edit.onCancel()); await wait(); }
        expect(bill().paid).toBe(200);
      });
      const tick = () => act(async () => { window.dispatchEvent({ type: 'storage', key: 'sm:bill-payment:t1:NONE', oldValue: null, newValue: null }); });
      it('"Record payment" pressed on the row, the list still old: read once, and the due and the amount follow', async () => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        S.reads = []; await open('B2'); await wait(200); expect(paidReads()).toEqual([0, 0, 0, 0]); await press('Cancel');
        S.oldList = null; await open(); expect(props(box()).value).toBe('500.00'); await wait(200);
        expect(paidReads()).toEqual([1, 1, 1, 1]);
        expect(props(box()).value).toBe('300.00');
        expect(lines()).toEqual([ANSWER]);
      });
      const STOP = /^Nothing was sent: ₹\S+ is paid here now\. It was ₹\S+ when you opened this\./;
      const type = (v) => act(async () => props(box()).onChange({ target: { value: v } }));
      it.each([['before', true], ['after', false]])('the same, with an amount typed %s the read lands: it stays as typed, and Pay is stopped once', async (_t, first) => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        S.oldList = null; await open(); if (first) await type('50'); await wait(200); if (!first) await type('50');
        expect(props(box()).value).toBe('50'); expect(document.body.textContent).toMatch(/₹300\.00/);
        const sent = S.sent.length; await press('Record payment'); await wait(100);
        expect([S.sent.length, money()]).toEqual([sent, 200]);
        expect(said(STOP).map((n) => n.message)).toEqual([expect.stringMatching(/₹200\.00 is paid here now\. It was ₹0\.00 when/)]);
        await pay('50'); await wait(100); expect(money()).toBe(250); expect(said(STOP)).toHaveLength(1);
      });
      it.each([['typed', '30'], ['as filled in', null]])('paid in another tab after that read landed, the amount %s: stopped', async (_t, typed) => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        S.oldList = null; await open(); if (typed) await type(typed); await wait(200);
        S.bills[0].paid_amount += 30; await tick(); await wait(200); expect(props(box()).value).toBe(typed || '300.00');
        const sent = S.sent.length; await press('Record payment'); await wait(100);
        expect(S.sent).toHaveLength(sent); expect(said(STOP)).toHaveLength(1);
      });
      const bulk = async () => { S.bills[1].supplier_id = 'sup'; S.bills[1].supplier_name = 'Supplier'; await act(async () => S.register.onBulkPay([bill('B1'), bill('B2')])); await wait(20); };
      it.each([['changed', 200], ['paid in full', 500]])('several bills, one of them %s by then, an amount typed: stopped before the first one', async (_w, paid) => {
        await away(); S.oldList = unpaid; await settledElsewhere(); S.bills[0].paid_amount = paid; await to('/purchases'); await wait(200);
        S.oldList = null; await bulk(); await type('350'); await wait(200); expect(props(box()).value).toBe('350');
        const sent = S.sent.length; await press('Record payment'); await wait(100);
        expect(S.sent).toHaveLength(sent); expect(said(STOP)).toHaveLength(1);
      });
      it('several bills, the amount as filled in: it follows, and is paid', async () => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        S.oldList = null; await bulk(); await wait(200);
        const due = bill('B1').due + bill('B2').due; expect(props(box()).value).toBe(due.toFixed(2));
        await press('Record payment'); await wait(100);
        expect(money()).toBe(200 + due); expect(said(STOP)).toEqual([]);
      });
      it('that read shows the bill paid in full: the dialog closes and says why, the line stays', async () => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        S.oldList = null; S.bills[0].paid_amount = 500; await open(); await wait(200);
        expect(box()).toBeFalsy(); expect(S.screen.map((n) => n.message)).toEqual(expect.arrayContaining([ANSWER, 'Bill N-7 is paid in full now.']));
      });
      it('that read brings nothing new: the dialog, its amount and the line stay', async () => {
        await away(); S.oldList = unpaid; await settledElsewhere(); await to('/purchases'); await wait(200);
        await open(); await wait(200);
        expect(props(box()).value).toBe('500.00'); expect(lines()).toEqual([ANSWER]);
      });
      it('without a line the list may change behind the dialog: it stays as it was opened', async () => {
        await away(); await settledElsewhere(); await to('/purchases'); await wait(200);
        await open('B2'); const was = props(box()).value; S.bills.find((b) => b.id === 'B2').paid_amount = 10; await tick(); await wait(200);
        expect(props(box()).value).toBe(was);
      });
      it('arriving on the ledger of that bill\'s supplier: the lists are read once more, and only with the line', async () => {
        await away(); await wait(100); S.reads = []; await to('/ledger/sup'); await wait(250); const usual = paidReads();
        await away(); await settledElsewhere(); expect(lines()).toEqual([ANSWER]);
        S.reads = []; await to('/ledger/sup'); await wait(250);
        expect(paidReads()).toEqual(usual.map((n) => n + 1));
      });
      it('settled with the page open: read here, with what is paid', async () => {
        await settledElsewhere();
        expect(lines()).toEqual([expect.stringMatching(/^Read again from the server: ₹200\.00 is paid on bill N-7/)]);
      });
      it('it arrived meanwhile: read on coming back, with what is paid', async () => {
        await away(); S.arrive(); S.down = false;
        await to('/purchases'); await wait(200);
        expect(lines()).toEqual([expect.stringMatching(/^Read again from the server: ₹200\.00 is paid on bill N-7/)]);
      });
      it('read in another tab and not there: said that it may still arrive; settled later, that it has its answer', async () => {
        await away();
        const [key, note] = notes()[0]; const newValue = JSON.stringify({ ...note, state: 'missing' }); window.localStorage.setItem(key, newValue);
        await act(async () => { window.dispatchEvent({ type: 'storage', key, newValue }); });
        expect(onScreen(/may still arrive/).map((n) => n.message)).toEqual(['The payment of ₹200.00 on bill N-7 of 20 Dec 2026 (Supplier) that had no answer is not there now, but it may still arrive: check this bill again before you pay.']);
        await settledElsewhere();
        expect(lines()).toEqual([ANSWER]);
      });
      it('with the page open, "may still arrive" on the screen: that it has its answer', async () => {
        S.down = false; await open(); await press('Reload and check'); await wait(150);
        expect(lines()).toEqual([expect.stringMatching(/₹0\.00 is paid.*may still arrive/)]);
        await settledElsewhere();
        expect(lines()).toEqual([ANSWER]);
        expect(bill().paid).toBe(200);
      });
      it('said on the supplier ledger as well', async () => {
        await act(async () => S.go('/ledger/sup')); await wait(250); // read there, still down
        expect(onScreen(FAILED)).toHaveLength(1);
        await away(); await settledElsewhere();
        await act(async () => S.go('/ledger/sup')); await wait(250);
        expect(lines()).toEqual([ANSWER]);
        await act(async () => { await S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: 50, method: 'CASH' }); }); await wait();
        expect(lines()).toEqual([]);
      });
    });

    it('with the page open: another tab has read the bill, so it is read here too and can be paid', async () => {
      S.down = false;
      const [key, note] = notes()[0]; const newValue = JSON.stringify({ ...note, state: 'missing' }); window.localStorage.setItem(key, newValue);
      await act(async () => { window.dispatchEvent({ type: 'storage', key, newValue }); }); await wait(200);
      expect(onScreen(FAILED)).toEqual([]);
      expect(onScreen(READ)).toHaveLength(1);
      await open(); expect(box()).toBeTruthy();
    });

    it('with the page open and still no connection: another tab settling another bill changes nothing', async () => {
      await tell(null); await wait(150);
      expect(onScreen(FAILED)).toHaveLength(1);
      await open(); expect(held()).toBeTruthy();
    });
  });

  it('left before the bill was read, and another tab has settled it: the same line, once', async () => {
    S.fault = 'late'; S.lookDelay = 300;
    await pay('200'); await act(async () => S.go('/away')); await wait();
    const [key, note] = notes()[0]; const oldValue = JSON.stringify(note); window.localStorage.removeItem(key);
    await act(async () => { window.dispatchEvent({ type: 'storage', key, oldValue, newValue: null }); }); await wait(400);
    expect(onScreen(/N-7|recorded/).map((n) => n.message)).toEqual([expect.stringMatching(/^The earlier payment of ₹200\.00 on bill N-7 .* has its answer now/)]);
  });

  it('a bill that could not be read on Purchases and is read on the supplier ledger: the notice goes', async () => {
    S.fault = 'late'; S.down = true;
    await pay('200'); await wait(100);
    S.fault = null; S.down = false;
    await act(async () => S.go('/ledger/sup')); await wait(250);
    expect(onScreen(FAILED)).toEqual([]);
  });

  it('older than a day while the server cannot be asked: no hold, the person decides', async () => {
    await leave(); put('t1', lost({ at: Date.now() - DAY - 60_000 })); S.down = true;
    await show(); await open();
    expect(held()).toBeFalsy();
    globalThis.confirm.mockImplementation((t) => !/cannot be asked about it now/.test(t));
    await press('Record payment'); await wait();
    expect(S.sent).toHaveLength(0);
    expect(box()).toBeTruthy();
    globalThis.confirm.mockImplementation(() => true);
    await press('Record payment'); await wait();
    expect(S.sent).toHaveLength(1);
  });

  it('older than a day, not to be asked about, and the same amount: the question says that it counts as that same payment', async () => {
    const question = async (amount) => {
      globalThis.confirm.mockClear(); globalThis.confirm.mockImplementation((t) => /^Pay /.test(t));
      await pay(amount); await wait();
      return globalThis.confirm.mock.calls.map(([t]) => t).join('|');
    };
    const note = lost({ at: Date.now() - DAY - 60_000 });
    await leave(); put('t1', note); S.down = true; await show();
    expect(await question(String(note.amount))).toMatch(/cannot be asked about it now.*counts as that same payment: if that one is recorded, this one is not recorded as well/);
    await leave(); await show();
    expect(await question(String(note.amount - 50))).toMatch(/cannot be asked about it now(?!.*same payment)/);
    expect(S.sent).toHaveLength(0);
  });

  it('the device refuses to store it: as without a note, and nothing false is said', async () => {
    vi.spyOn(window.localStorage, 'setItem').mockImplementation(() => { throw new Error('full'); });
    S.fault = 'late';
    await pay('200'); await wait(100);
    expect(onScreen(READ)[0].message).toMatch(/may still arrive/);
    S.fault = null; S.arrive();
    await pay('200'); await wait(150);
    expect(S.sent).toHaveLength(1);
    expect(money()).toBe(200);
  });

  it('a payment lost on the Purchases page is looked for before a line is paid on the supplier ledger', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100); await leave();
    S.fault = null; S.arrive();
    await show(true);
    let res;
    await act(async () => { res = await S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: 200, method: 'CASH' }); });
    expect(res.stopped).toMatch(/^Nothing was sent/);
    expect(S.sent).toHaveLength(1);
  });

  it('the supplier ledger is left while an earlier payment is looked up: nothing is asked or sent', async () => {
    S.fault = 'late';
    await pay('200'); await wait(100); await leave();
    S.fault = null; S.lookDelay = 200;
    await show(true); await wait(300);
    act(() => { S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: 150, method: 'CASH' }); });
    await wait(50); await leave(); await new Promise((r) => { setTimeout(r, 500); });
    expect(globalThis.confirm.mock.calls.filter(([t]) => /may still arrive/.test(t))).toHaveLength(0);
    expect(S.sent).toHaveLength(1);
  });

  it('a payment lost on the supplier ledger holds the bill on the Purchases page', async () => {
    await leave(); await show(true);
    S.fault = 'lost'; S.down = true;
    await act(async () => { await S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: 200, method: 'CASH' }); });
    expect(S.sent).toHaveLength(1);
    await wait(); await leave();
    S.fault = null; S.copy = unpaid(); S.oldList = unpaid;
    await show(); await open();
    expect(held()).toBeTruthy();
  });
});

describe.each([['the server first', false], ['an ordinary web shop: this device\'s copy first', true]])('the same amount again after a lost payment, %s', (_n, local) => {
  const ids = () => S.sent.map((p) => p.p_id);
  const asked = (re) => globalThis.confirm.mock.calls.filter(([t]) => re.test(t));
  const SAME = /counts as that same payment/; const BOTH = /then both are recorded/;
  beforeEach(async () => { S.local = local; await show(); S.fault = 'late'; await pay('200'); await wait(100); S.fault = null; });

  it('goes under the lost one\'s id, and says so first: the earlier one arriving after it changes nothing', async () => {
    await pay('200'); await wait(100);
    expect(asked(SAME)).toHaveLength(1);
    expect(asked(BOTH)).toHaveLength(0);
    expect(ids()[1]).toBe(ids()[0]);
    expect(S.arrive()?.code).toBe('23505');
    expect(money()).toBe(200);
    expect(notes()).toEqual([]);
  });

  it('the earlier one arrives while the question is open: seen before anything is sent, and said', async () => {
    globalThis.confirm.mockImplementation((t) => { if (SAME.test(t)) S.arrive(); return true; });
    await pay('200'); await wait(200);
    expect(ids()).toHaveLength(1);
    expect(money()).toBe(200);
    expect(said(/^Nothing was sent: ₹200\.00 is paid here now/)).toHaveLength(1);
    expect(said(/not saved|not recorded|duplicate key/i)).toEqual([]);
    expect(bill().paid).toBe(200);
  });

  it('answered No, then it arrives: a day later nothing is sent, on a page left open with the old due', async () => {
    globalThis.confirm.mockImplementation((t) => !SAME.test(t)); await pay('200'); await wait(100);
    globalThis.confirm.mockImplementation(() => true); S.oldList = () => [{ ...S.bills[0], paid_amount: 0 }, S.bills[1]]; S.arrive();
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 24.1 * 3600e3);
    await press('Record payment'); await wait(100);
    expect([S.sent.length, money()]).toEqual([1, 200]); expect(said(/^Nothing was sent/)).toHaveLength(1);
  });

  it('answered No, and it never arrives: a day later nothing is asked, and the next one has its own id', async () => {
    globalThis.confirm.mockImplementation((t) => !SAME.test(t)); await pay('200'); await wait(100);
    globalThis.confirm.mockImplementation(() => true); globalThis.confirm.mockClear();
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 24.1 * 3600e3);
    await press('Record payment'); await wait(100);
    expect(asked(/earlier payment/)).toEqual([]); expect(money()).toBe(200); expect(ids()[1]).not.toBe(ids()[0]); expect(notes()).toEqual([]);
  });

  it('answered No, and a day later the server cannot be asked: the person decides', async () => {
    globalThis.confirm.mockImplementation((t) => !SAME.test(t)); await pay('200'); await wait(100);
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 24.1 * 3600e3);
    globalThis.confirm.mockImplementation((t) => !/earlier payment/.test(t)); S.down = true; await press('Record payment'); await wait(100);
    expect(asked(/the server cannot be asked about it now/)).toHaveLength(1); expect(S.sent).toHaveLength(1);
  });

  it('"no" sends nothing', async () => {
    globalThis.confirm.mockImplementation((t) => !SAME.test(t));
    await pay('200'); await wait(100);
    expect(S.sent).toHaveLength(1);
  });

  it('another amount is another payment: a new id, and the question says that both may be recorded', async () => {
    await pay('150'); await wait(100);
    expect(asked(BOTH)).toHaveLength(1);
    expect(asked(SAME)).toHaveLength(0);
    expect(ids()[1]).not.toBe(ids()[0]);
  });

  it('refused the second time: the first may still arrive, and is still looked for', async () => {
    S.fault = 'busy';
    await pay('200'); await wait(150);
    S.fault = null; S.arrive();
    await pay('200'); await wait(150);
    expect(S.sent).toHaveLength(2);
    expect(money()).toBe(200);
    expect(said(/^Nothing was sent/)).toHaveLength(1);
  });

  it('a second payment of the same amount after it is a payment of its own', async () => {
    await pay('200'); await wait(100); await pay('200'); await wait(100);
    expect(money()).toBe(400);
    expect(new Set(ids()).size).toBe(2);
    expect(asked(SAME)).toHaveLength(1);
  });

  it('on the supplier ledger too', async () => {
    await act(async () => root.unmount()); await show(true);
    await act(async () => { await S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: 200, method: 'CASH' }); });
    expect(asked(SAME)).toHaveLength(1);
    expect(ids()[1]).toBe(ids()[0]);
    expect(money()).toBe(200);
  });
});

describe.each([['the server first', false], ['an ordinary web shop: this device\'s copy first', true]])('a second try by another method or date, %s', (_n, local) => {
  const leave = () => act(async () => root.unmount());
  const line = (more) => act(async () => { S.res = await S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: 200, method: 'CASH', date: '2026-12-20', ...more }); });
  const question = () => globalThis.confirm.mock.calls.map(([t]) => t).filter((t) => /counts as that same payment/.test(t));
  const which = /^The payment of ₹200\.00 on bill N-7 of 20 Dec 2026 \(Supplier\) is recorded/;
  const lost = async (more) => { S.fault = 'late'; await line(more); await wait(100); S.fault = null; };
  beforeEach(async () => { S.local = local; await show(true); });

  it('the question says that the first to arrive counts; the earlier one arrives first: said, with what was not recorded', async () => {
    await lost(); S.first = S.arrive;
    await line({ method: 'BANK', date: '2026-12-21' }); await wait(100);
    expect(question()).toEqual([expect.stringMatching(/The earlier one was Cash on 20 Dec 2026, this one is Bank on 21 Dec 2026: the one that reaches the server first counts, and you are told which it was\./)]);
    expect(S.res.error).toBeFalsy(); expect(money()).toBe(200);
    expect(onScreen(which).map((n) => n.message)).toEqual([expect.stringMatching(/is recorded as Cash on 20 Dec 2026: the earlier one was there first, and Bank on 21 Dec 2026 was not recorded as well\. If the money went that way, change the payment on the supplier's ledger\.$/)]);
  });

  it('the second one arrives first: said, by which method it is recorded', async () => {
    await lost(); await line({ method: 'BANK' }); await wait(100);
    expect(onScreen(which).map((n) => n.message)).toEqual([expect.stringMatching(/is recorded as Bank on 20 Dec 2026, not as Cash on 20 Dec 2026\.$/)]);
  });

  it('only the date differs: said too', async () => {
    await lost(); S.first = () => { S.first = null; S.arrive(); };
    await line({ date: '2026-12-22' }); await wait(100);
    expect(onScreen(which)[0].message).toMatch(/recorded as Cash on 20 Dec 2026: .*Cash on 22 Dec 2026 was not recorded/);
  });

  it('the same method and date: neither asked about nor said', async () => {
    await lost(); await line(); await wait(100);
    expect(question()[0]).not.toMatch(/reaches the server first/); expect(onScreen(which)).toEqual([]);
  });

  it('two tries lost, then a third: both are named, and the server\'s one is said', async () => {
    await lost(); const first = S.arrive; await lost({ method: 'BANK' }); S.first = first;
    await line({ method: 'UPI' }); await wait(100);
    expect(question().at(-1)).toMatch(/The earlier one was Cash on 20 Dec 2026 or Bank on 20 Dec 2026, this one is UPI/);
    expect(onScreen(which)[0].message).toMatch(/recorded as Cash on 20 Dec 2026: .*UPI on 20 Dec 2026 was not recorded/);
  });

  it('a second try that was refused is not named as one that may arrive', async () => {
    await lost(); S.fault = 'no'; await line({ method: 'BANK' }); await wait(100); S.fault = null;
    expect(notes()[0][1].ways).toEqual([{ method: 'CASH', date: '2026-12-20' }]);
  });

  it('two lost on one line, of different amounts: paying one of them again is said to be that one, and the other may still arrive', async () => {
    await lost(); await lost({ amount: 50 }); globalThis.confirm.mockClear();
    await line(); await wait(100);
    expect(globalThis.confirm).toHaveBeenCalledTimes(1);
    expect(question()[0]).toMatch(/^An earlier payment of ₹200\.00 on bill .* counts as that same payment.* Another one, of ₹50\.00, had no answer either: it may still arrive, and is then recorded as well\. Go on\?$/);
    expect(S.sent.at(-1).p_id).toBe(S.sent[0].p_id);
  });

  it('the notice about the lost payment goes when that payment is settled', async () => {
    await lost(); expect(onScreen(/had no answer is not there now/)).toHaveLength(1);
    await line(); await wait(100);
    expect(onScreen(/had no answer is not there now/)).toEqual([]);
  });

  it('and when it is settled from another page, or in another tab', async () => {
    await lost(); expect(onScreen(/had no answer is not there now/)).toHaveLength(1);
    const { dropNote } = await import('../../lib/billPaymentNotes');
    if (local) await act(async () => { window.dispatchEvent({ type: 'storage', key: `sm:bill-payment:t1:${S.sent[0].p_id}`, newValue: null }); });
    else await act(async () => dropNote('t1', S.sent[0].p_id));
    expect(onScreen(/had no answer is not there now/)).toEqual([]);
  });

  it('a payment over several lines: the question says what is paid now and how much of it is the lost one', async () => {
    await leave(); S.bills.push({ ...S.bills[0], id: 'B1b' });
    await show(); S.fault = 'late'; await pay('200'); await wait(100); S.fault = null; globalThis.confirm.mockClear();
    const first = S.sent[0].p_purchase_id; S.bills.find((b) => b.id === first).total_amount = 200;
    await leave(); await show(); await pay('350'); await wait(100);
    expect(question()).toEqual([expect.stringMatching(/^An earlier payment of ₹200\.00 .* You are paying ₹350\.00 now\. ₹200\.00 of it counts as that same payment, so that part is recorded once, also when the earlier one still arrives; the other ₹150\.00 is recorded as well\./)]);
    expect(money()).toBe(350);
  });
});

describe.each([['the server first', false], ['an ordinary web shop: this device\'s copy first', true]])('two payments without an answer on one bill, %s', (_n, local) => {
  const OPEN = /had no answer is not there now/;
  const lost = async (amount) => { S.fault = 'late'; await pay(amount); await wait(150); S.fault = null; };
  const left = [expect.stringMatching(/^The payment of ₹30\.00 on bill N-7 of 20 Dec 2026 \(Supplier\) that had no answer is not there now, but it may still arrive: check this bill again before you pay\.$/)];
  beforeEach(async () => { S.local = local; });

  it.each([['Purchases', false], ['the supplier ledger\'s bill line', true]])('%s: one is paid again, the notice then speaks of the other; it goes with that one', async (_p, ledger) => {
    await show(ledger);
    const line = (amount) => (ledger ? act(async () => { await S.dialog.payPurchase({ supplierId: 'sup', purchaseId: 'B1', amount: Number(amount), method: 'CASH', date: '2026-12-20' }); }) : pay(amount));
    S.fault = 'late'; await line('20'); await wait(150); await line('30'); await wait(150); S.fault = null;
    expect(onScreen(OPEN).map((n) => n.message)).toEqual([expect.stringMatching(/The payment of ₹50\.00 that had no answer/)]);
    await line('20'); await wait(150);
    expect(onScreen(OPEN).map((n) => n.message)).toEqual(left);
    await line('30'); await wait(150);
    expect(onScreen(OPEN)).toEqual([]); expect(money()).toBe(50);
  });

  it('settled one by one from another page: the same', async () => {
    await show(); await lost('20'); await lost('30');
    const { dropNote, notesOf } = await import('../../lib/billPaymentNotes');
    const id = (amount) => notesOf('t1').find((n) => n.amount === amount).id;
    await act(async () => dropNote('t1', id(20)));
    expect(onScreen(OPEN).map((n) => n.message)).toEqual(left);
    await act(async () => dropNote('t1', id(30)));
    expect(onScreen(OPEN)).toEqual([]);
  });

  it('"Couldn\'t confirm" on Purchases stays while its payment is open, and goes when that one is settled', async () => {
    const RED = /It may have been recorded: check the bill's payments before paying again/;
    await show(); await lost('20'); expect(onScreen(RED)).toHaveLength(1);
    await lost('30'); expect(onScreen(RED)).toHaveLength(2);
    await pay('20'); await wait(150); expect(onScreen(RED)).toHaveLength(1);
    await pay('30'); await wait(150); expect(onScreen(RED)).toEqual([]);
    expect(onScreen(/^Payment of ₹30\.00 recorded$/)).toHaveLength(1);
  });

  it('it was saved after all and the list shows it: "Couldn\'t confirm" goes, what is paid is said', async () => {
    await show(); S.fault = 'lost'; await pay('20'); await wait(200);
    expect(onScreen(/It may have been recorded/)).toEqual([]); expect(onScreen(/₹20\.00 is paid on bill N-7/)).toHaveLength(1);
  });
});
