import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';
import { pinClock } from '../test/pinClock.js';

// The rows below are dated December 2026; the ledger opens on "this month".
pinClock();

/**
 * "Pay" for a whole supplier, on the supplier ledger, the Suppliers list and Purchases:
 * the real pages and dialog, usePurchases, usePeople, offline cache and notices.
 * The server is a stand-in for settle_supplier_payment: it takes an id once, answers a
 * second arrival like the first, pays the oldest bills first and keeps the rest as an advance.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({ count: 0, tell: new Set() }));
const row = (id, p, amount, bill) => S.pays.set(id, { id, tenant_id: 't1', amount, purchase_id: bill, supplier_id: p.p_supplier_id, supplier_name: 'Supplier', date: p.p_date, created_at: '2026-12-20T12:00:00Z', payment_method: p.p_method, deleted_at: null });
const settleWhole = (p) => {
  if (S.pays.has(p.p_id)) return null;
  let left = p.p_amount; let n = 0;
  for (const b of S.bills.filter((x) => x.supplier_id === p.p_supplier_id)) {
    const take = Math.min(left, b.total_amount - b.paid_amount);
    if (take <= 0) continue;
    b.paid_amount += take; left -= take;
    row(n ? `${p.p_id}-${n}` : p.p_id, p, take, b.id); n += 1;
  }
  if (left > 0) row(n ? `${p.p_id}-${n}` : p.p_id, p, left, null);
  return null;
};
const settleLine = (p) => {
  const b = S.bills.find((x) => x.id === p.p_purchase_id);
  if (S.pays.has(p.p_id)) return { code: '23505', status: 409, message: 'duplicate key value violates unique constraint "supplier_payments_pkey"' };
  if (p.p_amount > b.total_amount - b.paid_amount + 0.005) return { code: 'P0001', status: 400, message: 'more than this bill still owes' };
  b.paid_amount += p.p_amount; row(p.p_id, p, p.p_amount, b.id);
  return null;
};
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    const q = { ids: null, id: null, like: null, one: false };
    const run = async () => {
      const list = !q.ids && !q.id && !q.like;
      await new Promise((r) => { setTimeout(r, list ? S.listDelay : S.lookDelay); });
      if (list) S.reads.push(table);
      if (list ? S.listDown : S.down) return { data: null, error: { message: 'Failed to fetch' } };
      const old = list && S.old && (!S.oldOnce || S.oldOnce.delete(table)) ? S.old : S;   // oldOnce: only the next read of these is old
      if (table === 'purchases') return { data: q.ids ? S.bills.filter((b) => q.ids.includes(b.id)).map((b) => ({ id: b.id, paid_amount: b.paid_amount })) : old.bills.map((b) => ({ ...b })), error: null };
      if (table === 'suppliers') return { data: [{ id: 'sup', tenant_id: 't1', name: 'Supplier', balance: 0 }, { id: 'sup2', tenant_id: 't1', name: 'Other', balance: 0 }], error: null };
      if (table === 'supplier_payments') {
        if (q.one) return { data: S.pays.get(q.id) || null, error: null };
        if (q.like) return { data: [...S.pays.values()].filter((p) => p.id.startsWith(q.like.replace(/%$/, ''))), error: null };
        return { data: [...old.pays.values()].filter((p) => !p.deleted_at), error: null };
      }
      return { data: q.one ? null : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'url') return new URL(`https://x.test/rest/v1/${table}?${q.ids || q.id || q.like ? 'id=x&' : ''}tenant_id=eq.t1`);   // lib/listAnswers reads it
      if (k === 'then') return (ok, no) => (!q.ids && !q.id && !q.like ? tracked(run) : run()).then(ok, no);
      if (k === 'in') return (_c, ids) => { q.ids = ids; return chain; };
      if (k === 'eq') return (c, v) => { if (c === 'id') q.id = v; return chain; };
      if (k === 'like') return (_c, v) => { q.like = v; return chain; };
      if (k === 'maybeSingle') return () => { q.one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return {
    supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: S.refuse }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => {
      const settle = fn === 'settle_supplier_payment' ? settleWhole : fn === 'settle_purchase_payment' ? settleLine : null;
      if (!settle) return { data: null, error: null };
      S.sent.push(p); S.first?.();
      const lost = { data: null, error: new TypeError('Failed to fetch') };
      if (S.fault === 'never') { S.arrive = () => settle(p); return new Promise((ok) => { S.end = () => ok(lost); }); }
      if (S.fault === 'late') { S.arrive = () => settle(p); return lost; }
      if (S.fault === 'busy') return { data: null, error: { code: '57014', status: 500, message: 'canceling statement due to statement timeout' } };
      const error = settle(p);
      if (S.fault === 'refused') return { data: null, error: { code: '42501', status: 401, message: 'JWT expired' } };
      return S.fault === 'lost' ? lost : { data: null, error };
    },
  };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => S.local, outboxEnabled: () => S.local }));
vi.mock('../context/OfflineContext', async () => {   // the header's counts: they tell the page that the queue has changed
  const { useSyncExternalStore } = await import('react');
  return { useOffline: () => ({ pendingCount: useSyncExternalStore((f) => { S.tell.add(f); return () => S.tell.delete(f); }, () => S.count), failedCount: 0 }) };
});
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const NONE = [];
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ products: NONE, inventoryLocations: NONE, loading: false }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./purchases/components/BillRegister', () => ({ default: (p) => { S.register = p; return null; } }));
vi.mock('./purchases/components/BillEditForm', () => ({ default: (p) => { S.edit = p; return null; } }));
vi.mock('../components/suppliers/SupplierWorkspace', () => ({ default: (p) => { S.list = p; return null; } }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(document.body, test);
const button = (re) => find((p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const quiet = (ms) => new Promise((r) => { setTimeout(r, ms); });
const box = () => find((p) => p.id === 'pay-amount')[0];
const press = (re) => act(async () => { await props(button(re)).onClick({ stopPropagation() {}, preventDefault() {} }); });
const text = () => document.body.textContent;
const money = () => [...S.pays.values()].filter((p) => !p.deleted_at).reduce((t, p) => t + p.amount, 0);
const said = (re) => S.said.filter((n) => re.test(n.message));
const asked = (re) => globalThis.confirm.mock.calls.filter(([t]) => re.test(t)).length;
const SAME = /counts as that same payment/; const BOTH = /then both are recorded/;
const PAY = /^Pay ₹/;
const owed = (r = 'sup') => S.list.rows.find((x) => x.id === r)._payable;
const purchasesDue = () => S.register.bills.filter((b) => b.supplier_id === 'sup').reduce((t, b) => t + b.due, 0);

const show = async (where) => {
  S.where = where;
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route, useNavigate } = await import('react-router-dom');
  const { NotificationProvider, useNotifications } = await import('../context/NotificationContext');
  const { default: Ledger } = await import('./SupplierLedger.jsx');
  const { default: Suppliers } = await import('./Suppliers.jsx');
  const { default: Purchases } = await import('./purchases/index.jsx');
  const Notices = () => {
    const { notifications } = useNotifications(); S.go = useNavigate();
    React.useEffect(() => { S.screen = notifications; for (const n of notifications) if (!S.said.some((x) => x.id === n.id)) S.said.push(n); }, [notifications]);
    return null;
  };
  root = createRoot(dom.container);
  const at = { ledger: ['/suppliers/ledger/sup2', '/suppliers/ledger/sup'], list: ['/suppliers'], purchases: ['/purchases'] }[where];
  await act(async () => { root.render(<MemoryRouter initialEntries={at}><NotificationProvider><Notices /><Routes>
    <Route path="/suppliers/ledger/:id" element={<Ledger />} /><Route path="/suppliers" element={<Suppliers />} /><Route path="/away" element={null} /><Route path="*" element={<Purchases />} />
  </Routes></NotificationProvider></MemoryRouter>); });
  await wait(120);
};
const leave = () => act(async () => root.unmount());
const open = () => (S.where === 'ledger' ? press(/^Record payment/) : act(async () => S.list.onPay(S.list.rows.find((r) => r.id === 'sup'))));
const type = (v) => act(async () => props(box()).onChange({ target: { value: v } }));
const pay = async (v) => { await open(); await type(v); await press(PAY); await wait(120); };
/** The lists are read once more, as after any answer in another tab. */
const readAgain = async () => { await act(async () => { window.dispatchEvent({ type: 'storage', key: 'sm:bill-payment:t1:SUPP-NONE', oldValue: null, newValue: null }); }); await wait(120); };
/** From here on the list shows what it showed now, until S.old is taken away. */
const freeze = () => { S.old = { bills: S.bills.map((b) => ({ ...b })), pays: new Map(S.pays) }; };

beforeEach(async () => {
  await emptyDevice();
  const b = { bill_id: 'B1', bill_no: 'N-7', tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 };
  Object.assign(S, {
    bills: [{ ...b, id: 'B1' }, { ...b, id: 'B3', bill_id: 'B3', bill_no: 'N-9', date: '2026-12-21', created_at: '2026-12-21T10:00:00Z', total_amount: 300 }, { ...b, id: 'B2', bill_id: 'B2', bill_no: 'N-8', supplier_id: 'sup2', supplier_name: 'Other' }],
    pays: new Map(), sent: [], said: [], fault: null, listDelay: 10, lookDelay: 1, down: false, listDown: false, old: null, oldOnce: null, reads: [], arrive: null, first: null, end: null, refuse: null, register: null, list: null, edit: null,
  });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
const noLine = async () => { const { supplierKey, wasSeen } = await import('../lib/billPaymentNotes'); await act(async () => wasSeen('t1', [supplierKey('sup')])); };   // not for the next test
afterEach(async () => { await noLine(); S.end?.(); await act(async () => root.unmount()); await rest(); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

const MODES = [['the server first', false], ['an ordinary web shop: this device\'s copy first', true]];
const cases = MODES.flatMap(([m, local]) => [['ledger', m, local], ['list', m, local]]);
describe.each(cases)('pay a whole supplier from the %s, %s', (where, _m, local) => {
  beforeEach(async () => { S.local = local; await show(where); });

  it('a plain yes: recorded once, and what is owed goes down', async () => {
    await pay('600');
    expect(money()).toBe(600);
    if (where === 'list') expect(owed()).toBe(200); else { await open(); expect(text()).toMatch(/Amount due ₹200/); }
    expect(said(/^Paid ₹600/)).toHaveLength(1);
  });

  it('answer lost, landed: the list is read again, shows it, and the dialog closes and says so', async () => {
    S.fault = 'lost'; await pay('200');
    expect(money()).toBe(200);
    expect(box()).toBeFalsy();
    expect(said(/^The earlier payment of ₹200.00 to Supplier is recorded/)).toHaveLength(1);
    if (where === 'list') expect(owed()).toBe(600); else { await open(); expect(text()).toMatch(/Amount due ₹600/); }
  });

  it('answer lost, landed, the list still old: "Try again" is the same payment', async () => {
    freeze(); S.fault = 'lost'; await pay('200');
    expect(text()).toMatch(/may have been saved/);
    S.fault = null; await press(/^Try again/); await wait(120);
    expect(money()).toBe(200);
    expect(S.sent).toHaveLength(2);
    expect(new Set(S.sent.map((p) => p.p_id)).size).toBe(1);
  });

  it('answer lost, not landed: "Try again" pays it, and the first arriving late changes nothing', async () => {
    S.fault = 'late'; await pay('200');
    S.fault = null; await press(/^Try again/); await wait(120); S.arrive();
    expect(money()).toBe(200);
    expect(said(/^Paid ₹200/)).toHaveLength(1);
  });

  it('landed, "Reload and check" while the list stays old, then Pay again: not sent, and said why', async () => {
    freeze(); S.fault = 'lost'; await pay('200'); S.fault = null;
    if (button(/^Reload and check/)) await press(/^Reload and check/);
    await wait(120);
    await pay('200');
    expect(money()).toBe(200);
    expect(S.sent).toHaveLength(1);
    expect(text()).toMatch(/Nothing was sent.*₹200/);
  });

  it('landed, cancelled, opened again with the same amount: not sent twice', async () => {
    freeze(); S.fault = 'lost'; await pay('200'); S.fault = null;
    await press(/^Cancel/); await pay('200');
    expect(money()).toBe(200);
  });

  it('"the same payment, not paid twice" holds after Cancel too: opened again, the same amount goes under the first id', async () => {
    S.fault = 'late'; await pay('200');
    expect(text()).toMatch(/try again: it is the same payment and will not be paid twice/);
    await press(/^Cancel/); S.fault = null; await pay('200');
    expect(asked(SAME)).toBe(1);
    expect(S.sent.map((p) => p.p_id)).toEqual([S.sent[0].p_id, S.sent[0].p_id]);
    S.arrive();
    expect(money()).toBe(200);
  });

  it('not landed, page left and opened again, the same amount: asked, sent under the first id, once', async () => {
    S.fault = 'late'; await pay('200'); await leave(); S.fault = null;
    await show(where); await pay('200');
    expect([asked(SAME), asked(BOTH)]).toEqual([1, 0]);
    S.arrive();
    expect(money()).toBe(200);
  });

  it('not landed, page left and opened again, another amount: asked first; "no" sends nothing', async () => {
    S.fault = 'late'; await pay('200'); await leave(); S.fault = null;
    globalThis.confirm.mockImplementation(() => false);
    await show(where); await pay('150');
    expect([asked(SAME), asked(BOTH)]).toEqual([0, 1]);
    expect(S.sent).toHaveLength(1);
    globalThis.confirm.mockImplementation(() => true);
    await press(PAY); await wait(120);
    expect(money()).toBe(150);
  });

  it('landed after the page was opened again: the next Pay finds it, sends nothing, and shows the rest', async () => {
    S.fault = 'late'; await pay('200'); await leave(); S.fault = null;
    await show(where); S.arrive();
    await pay('200');
    expect(money()).toBe(200);
    expect(S.sent).toHaveLength(1);
    await wait(100);
    if (where === 'list') expect(owed()).toBe(600);
    if (!box()) await open();
    expect(text()).toMatch(/(Amount due|You owe) ₹600/);
    await type('100'); await press(PAY); await wait(120);
    expect(money()).toBe(300);
  });

  it('the page is left before the answer: the next one looks for it', async () => {
    S.fault = 'never'; await open(); await type('200');
    act(() => { props(button(PAY)).onClick(); }); await wait(30); await leave();
    S.fault = null; await show(where); S.arrive(); await pay('200');
    expect(money()).toBe(200);
  });

  it('it cannot be looked up: nothing is sent, and said why; after a day the person decides', async () => {
    S.fault = 'late'; await pay('200'); await press(/^Cancel/);
    S.fault = null; S.down = true; await pay('200');
    expect(S.sent).toHaveLength(1);
    expect(text()).toMatch(/Nothing was sent/);
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 25 * 3600e3);
    await press(PAY); await wait(120);
    expect(asked(/cannot be asked about it now/)).toBe(1);
    expect(money()).toBe(200);
  });

  it('refused at its second arrival, though the first was recorded: never "not saved"', async () => {
    S.fault = 'refused'; await pay('200');
    expect(money()).toBe(200);
    expect(text()).not.toMatch(/not saved/i);
    expect(said(/^Paid ₹200/)).toHaveLength(1);
  });

  it('refused and not there: the server\'s words, and Pay again is not questioned', async () => {
    S.fault = 'busy'; await pay('200');
    S.fault = null;
    if (!button(PAY)) await press(/^Try again/); else await press(PAY);
    await wait(120);
    expect(money()).toBe(200);
    expect(globalThis.confirm).not.toHaveBeenCalled();
  });

  it('refused, and another device had paid: the list is read again, without a reload', async () => {
    S.bills[0].paid_amount = 200;
    S.fault = 'busy'; await pay('100');
    expect(money()).toBe(0);
    if (where === 'list') expect(owed()).toBe(600); else expect(text()).toMatch(/Amount due ₹600/);
  });

  it('the answer lost, Cancel, then Pay again with the old due still shown: not sent twice', async () => {
    freeze(); S.fault = 'lost'; await pay('20'); await press(/^Cancel/);
    S.fault = null; await open(); await type('20'); await press(PAY); await wait(120);
    expect([S.sent.length, money()]).toEqual([1, 20]);
    expect(text()).toMatch(/Nothing was sent: the earlier payment of ₹20\.00 to Supplier is recorded/);
  });

  it('two lost, of different amounts: the first amount again goes under its own first id, and the question says what the other may do', async () => {
    S.fault = 'late'; await pay('20'); const first = S.arrive; await press(/^Cancel/); await pay('30'); const second = S.arrive; await press(/^Cancel/);
    S.fault = null; globalThis.confirm.mockClear(); await pay('20');
    expect(asked(SAME)).toBe(1); expect(asked(BOTH)).toBe(0);
    expect(globalThis.confirm.mock.calls[0][0]).toMatch(/earlier payment of ₹20\.00 .*Another one, of ₹30\.00, had no answer either: it may still arrive, and is then recorded as well\./);
    expect(S.sent.map((p) => p.p_amount)).toEqual([20, 30, 20]); expect(S.sent[2].p_id).toBe(S.sent[0].p_id); expect(S.sent[1].p_id).not.toBe(S.sent[0].p_id);
    first(); expect(money()).toBe(20);
    await pay('20');                                         // a real second one of 20 is booked as its own
    expect(asked(SAME)).toBe(1); expect(asked(BOTH)).toBe(1); expect(money()).toBe(40);
    second(); expect(money()).toBe(70);
  });

  it('the second try is by another method: the question says that the first to arrive counts, and the page which it was', async () => {
    const byBank = () => act(async () => props(button(/^Bank$/)).onClick({ preventDefault() {} }));
    S.fault = 'late'; await pay('20'); await press(/^Cancel/); S.fault = null; S.first = S.arrive;
    globalThis.confirm.mockClear(); await open(); await type('20'); await byBank(); await press(PAY); await wait(120);
    expect(globalThis.confirm.mock.calls.map(([t]) => t)).toEqual([expect.stringMatching(/The earlier one was Cash on .*, this one is Bank on .*: the one that reaches the server first counts/)]);
    expect([S.sent.at(-1).p_method, money()]).toEqual(['BANK', 20]);
    expect(said(/^The payment of ₹20\.00 to Supplier is recorded as Cash on .*: the earlier one was there first, and Bank on .* was not recorded as well/)).toHaveLength(1);
  });

  it('the second try, by another method, arrives first: the page says so; the same method says nothing', async () => {
    const byBank = () => act(async () => props(button(/^Bank$/)).onClick({ preventDefault() {} }));
    S.fault = 'late'; await pay('20'); await press(/^Cancel/); S.fault = null;
    await open(); await type('20'); await byBank(); await press(PAY); await wait(120);
    expect(said(/^The payment of ₹20\.00 to Supplier is recorded as Bank on .*, not as Cash on /)).toHaveLength(1);
    S.fault = 'late'; await pay('30'); await press(/^Cancel/); S.fault = null; await pay('30');
    expect(said(/^The payment of ₹30\.00 to Supplier is recorded/)).toEqual([]);
  });

  it('two open, one notice for both: when one is settled it speaks of the other, and it goes with that one', async () => {
    const notice = () => S.screen.filter((n) => /is not on the server now/.test(n.message)).map((n) => n.message);
    S.fault = 'late'; await pay('20'); await press(/^Cancel/); await pay('30'); S.fault = null;
    await press(/^Reload and check/); await wait(120);
    expect(notice()).toEqual([expect.stringMatching(/^The payment of ₹50\.00 to Supplier is not on the server now\. It may still arrive/)]);
    if (box()) await press(/^Cancel/);
    await pay('20');
    expect(notice()).toEqual([expect.stringMatching(/^The payment of ₹30\.00 to Supplier is not on the server now\. It may still arrive/)]);
    await pay('30');
    expect(notice()).toEqual([]); expect(money()).toBe(50);
  });

  it('the same when the page was left before they were settled', async () => {
    const notice = () => S.screen.filter((n) => /is not on the server now/.test(n.message)).map((n) => n.message);
    S.fault = 'late'; await pay('20'); await press(/^Cancel/); await pay('30'); S.fault = null;
    await press(/^Reload and check/); await wait(120);
    await act(async () => S.go('/elsewhere')); await wait(120);
    const { dropNote } = await import('../lib/billPaymentNotes');
    await act(async () => dropNote('t1', S.sent[0].p_id));
    expect(notice()).toEqual([expect.stringMatching(/^The payment of ₹30\.00 to Supplier/)]);
    await act(async () => dropNote('t1', S.sent[1].p_id));
    expect(notice()).toEqual([]);
  });

  it('looked up and not there: asked about for a day from when it was sent, then never again, and the next one has its own id', async () => {
    S.fault = 'late'; await pay('200'); await press(/^Cancel/); S.fault = null;
    const real = Date.now; const at = (hours) => vi.spyOn(Date, 'now').mockImplementation(() => real() + hours * 3600e3);
    at(23); await pay('150'); expect(asked(BOTH)).toBe(1); expect(money()).toBe(150);
    at(25); globalThis.confirm.mockClear(); await pay('200');
    expect(globalThis.confirm).not.toHaveBeenCalled();
    expect(money()).toBe(350); expect(S.sent[2].p_id).not.toBe(S.sent[0].p_id);
  });

  it('looked up and not there, answered No, then it arrives: a day later nothing is sent, on a page left open with the old due', async () => {
    S.fault = 'late'; await pay('20'); await press(/^Cancel/); S.fault = null;
    globalThis.confirm.mockImplementation(() => false); await pay('20'); await press(/^Cancel/);
    globalThis.confirm.mockImplementation(() => true); globalThis.confirm.mockClear();
    freeze(); S.arrive();
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 24.1 * 3600e3);
    await pay('20');
    expect([S.sent.length, money()]).toEqual([1, 20]); expect(globalThis.confirm).not.toHaveBeenCalled();
    expect(text()).toMatch(/Nothing was sent: the earlier payment of ₹20\.00 to Supplier is recorded/);
  });

  it('the same, and the server cannot be asked a day later: the person decides', async () => {
    S.fault = 'late'; await pay('20'); await press(/^Cancel/); S.fault = null;
    globalThis.confirm.mockImplementation(() => false); await pay('20');
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 24.1 * 3600e3);
    S.down = true; globalThis.confirm.mockClear(); await press(PAY); await wait(120);
    expect(asked(/the server cannot be asked about it now/)).toBe(1); expect(S.sent).toHaveLength(1);
  });

  it('looked for the first time after more than a day: there is found, not there asks nothing', async () => {
    S.fault = 'late'; await pay('200'); await leave(); S.fault = null;
    const real = Date.now; vi.spyOn(Date, 'now').mockImplementation(() => real() + 25 * 3600e3);
    await show(where); await pay('150');
    expect(globalThis.confirm).not.toHaveBeenCalled(); expect(money()).toBe(150);
    freeze(); S.fault = 'lost'; await pay('40'); await leave(); S.fault = null;
    Date.now.mockImplementation(() => real() + 60 * 3600e3);
    await show(where); await pay('40');
    expect(text()).toMatch(/Nothing was sent: the earlier payment of ₹40\.00/); expect(money()).toBe(190);
  });

  it('another device paid it all meanwhile: taken as an advance, once, and the list says so', async () => {
    S.bills.filter((b) => b.supplier_id === 'sup').forEach((b, i) => { b.paid_amount = b.total_amount; row(`SUPP-X${i}Z`, { p_supplier_id: 'sup' }, b.total_amount, b.id); });
    await pay('200');
    expect(money()).toBe(1000);
    expect(S.pays.get(S.sent[0].p_id)).toMatchObject({ amount: 200, purchase_id: null });
    if (where === 'list') expect(owed()).toBe(0);
  });
});

it.each(MODES)('the ledger, "Delete payment" refused: the list is read again, %s', async (_m, local) => {
  S.local = local; row('SUPP-1A', { p_supplier_id: 'sup' }, 100, 'B1'); S.bills[0].paid_amount = 100;
  await show('ledger');
  S.bills[0].paid_amount = 300; S.refuse = { code: '42501', status: 403, message: 'not allowed' };
  await act(async () => props(find((p) => /^Payment actions/.test(p['aria-label'] || ''))[0]).onClick({ stopPropagation() {}, preventDefault() {}, currentTarget: { getBoundingClientRect: () => ({ top: 0, left: 0, right: 0, bottom: 0 }) } }));
  await act(async () => props(find((p, el) => p.role === 'menuitem' && /^Delete payment/.test(el.textContent))[0]).onClick({ stopPropagation() {}, preventDefault() {} }));
  await act(async () => props(button(/^Hold to delete/)).onPointerDown({})); await wait(1700);
  expect(text()).toMatch(/not allowed/);
  await press(/^(Cancel|Keep)/); await open();
  expect(text()).toMatch(/Amount due ₹500/);
});

describe.each(MODES)('a lost payment of one kind, then a payment of the other, %s', (_m, local) => {
  beforeEach(() => { S.local = local; });

  it('whole supplier landed, then a bill on Purchases with an old list: not sent', async () => {
    await show('ledger'); freeze(); S.fault = 'lost'; await pay('200'); await leave(); S.fault = null;
    await show('purchases');
    await act(async () => S.register.onPay(S.register.bills.find((b) => b.id === 'B1')));
    await type('200'); await press(/^Record payment/); await wait(120);
    expect(money()).toBe(200);
    expect(said(/^Nothing was sent/)).toHaveLength(1);
    S.old = null; await leave(); await show('purchases');
    expect(purchasesDue()).toBe(600);
  });

  it('whole supplier landed, then "Paid now" on Edit bill with an old list: nothing is saved', async () => {
    await show('ledger'); freeze(); S.fault = 'lost'; await pay('200'); await leave(); S.fault = null;
    await show('purchases');
    await act(async () => S.register.onEdit(S.register.bills.find((b) => b.id === 'B1')));
    await act(async () => { await S.edit.onSave({ billId: 'B1', supplierId: 'sup', paymentType: 'CREDIT', date: '2026-12-20', paidNow: 200, lines: [{ id: 'B1', total_amount: 500 }] }); });
    await wait(120);
    expect(money()).toBe(200);
    expect(said(/^Nothing was saved/)).toHaveLength(1);
  });

  it.each(['ledger', 'list'])('a bill on Purchases landed, then the whole supplier from the %s with an old list: not sent', async (where) => {
    await show('purchases'); freeze(); S.fault = 'lost';
    await act(async () => S.register.onPay(S.register.bills.find((b) => b.id === 'B1')));
    await type('200'); await press(/^Record payment/); await wait(120); await leave(); S.fault = null;
    await show(where); await pay('200');
    expect(money()).toBe(200);
    expect(text()).toMatch(/Nothing was sent/);
  });
});

describe.each(MODES)('the page shows another supplier while an earlier payment is looked up, %s', (_m, local) => {
  const back = async () => { await act(async () => S.go(-1)); };
  beforeEach(async () => {
    S.local = local; await show('ledger');
    await act(async () => S.go('/suppliers/ledger/sup2')); await act(async () => S.go('/suppliers/ledger/sup')); await wait();
  });

  it('a whole supplier: nothing is asked or sent, and the other supplier\'s page has no open payment', async () => {
    S.fault = 'late'; await pay('200'); await press(/^Cancel/); S.fault = null; S.lookDelay = 200;
    await open(); await type('150'); act(() => { props(button(PAY)).onClick(); }); await wait(50);
    await back(); await wait(400);
    expect(globalThis.confirm).not.toHaveBeenCalled();
    expect(S.sent).toHaveLength(1);
    expect(box()).toBeFalsy();
  });

  it('one bill line: nothing is asked or sent, and the other supplier\'s page has no open payment', async () => {
    const line = async (v) => { await press(/^Pay$/); await type(v); };
    S.fault = 'late'; await line('200'); await press(PAY); await wait(120);
    if (button(/^Cancel/)) await press(/^Cancel/);
    S.fault = null; S.lookDelay = 200;
    await line('150'); act(() => { props(button(PAY)).onClick(); }); await wait(50);
    await back(); await wait(400);
    expect(globalThis.confirm).not.toHaveBeenCalled();
    expect(S.sent).toHaveLength(1);
    expect(box()).toBeFalsy();
  });
});

describe.each(MODES)('a bill line and another supplier with the very same id, %s', (_m, local) => {
  // N-9 is a bill of "Supplier"; its line's id is the id of the supplier "Other".
  beforeEach(() => { S.local = local; Object.assign(S.bills[1], { id: 'sup2', bill_id: 'sup2' }); });
  const notes = () => Array.from({ length: localStorage.length }, (_, i) => localStorage.key(i)).filter((k) => k.startsWith('sm:bill-payment:')).map((k) => JSON.parse(localStorage.getItem(k)));
  const payLine = async (v) => { await act(async () => S.register.onPay(S.register.bills.find((b) => b.bill_no === 'N-9'))); await type(v); await press(/^Record/); await wait(120); };
  const payOther = async (v) => { await act(async () => S.list.onPay(S.list.rows.find((r) => r.id === 'sup2'))); await type(v); await press(PAY); await wait(120); };

  it('a lost payment on the line says nothing about the supplier, whose payment goes at once', async () => {
    await show('purchases'); S.fault = 'late'; await payLine('200'); await leave(); S.fault = null;
    expect(notes()).toEqual([expect.objectContaining({ line: 'sup2', amount: 200 })]); expect(notes()[0]).not.toHaveProperty('supplier');
    await show('list'); const before = globalThis.confirm.mock.calls.length; await payOther('200');
    expect(globalThis.confirm.mock.calls).toHaveLength(before);
    expect(S.sent.map((p) => [p.p_supplier_id, p.p_purchase_id])).toEqual([['sup', 'sup2'], ['sup2', undefined]]);
    expect(notes()).toEqual([expect.objectContaining({ line: 'sup2' })]);
  });

  it('a lost payment to the supplier says nothing about the line, which can be paid', async () => {
    await show('list'); S.fault = 'late'; await payOther('200'); await leave(); S.fault = null;
    expect(notes()).toEqual([expect.objectContaining({ supplier: 'sup2', amount: 200 })]); expect(notes()[0]).not.toHaveProperty('line');
    await show('purchases'); await payLine('200');
    expect([asked(SAME), asked(BOTH)]).toEqual([0, 0]);
    expect(S.sent.map((p) => [p.p_supplier_id, p.p_purchase_id])).toEqual([['sup2', undefined], ['sup', 'sup2']]);
    expect(notes()).toEqual([expect.objectContaining({ supplier: 'sup2' })]);
  });
});

describe.each(MODES)('another tab has a payment to this supplier on its way, %s', (_m, local) => {
  // The other tab holds the browser's lock and has written its note; it has no answer yet.
  const other = (lock, note) => {
    const taken = { ...lock };
    vi.stubGlobal('navigator', { ...globalThis.navigator, userAgent: 'Chrome', onLine: true, locks: { request: async (name, { mode }, fn) => {
      const what = name.replace('bookledger:pay:', '');
      const theirs = taken[what] || taken[what.replace(/:.*/, ':any')];
      return fn(theirs && (theirs === 'exclusive' || mode === 'exclusive') ? null : { name });
    } } });
    localStorage.setItem(`sm:bill-payment:t1:${note.id}`, JSON.stringify({ amount: 200, at: Date.now(), state: 'sent', ...note }));
  };
  const whole = () => other({ 'supplier:sup': 'exclusive' }, { id: 'SUPP-OTHERTAB', supplier: 'sup' });
  const line = () => other({ 'supplier:sup': 'shared', 'line:any': 'exclusive' }, { id: 'SUPP-OTHERLINE', line: 'B3' });   // whichever bill is first on the ledger
  const quietly = () => { expect(globalThis.confirm).not.toHaveBeenCalled(); expect(S.sent).toEqual([]); expect(text()).toMatch(/another payment here is still on its way/); };
  beforeEach(() => { S.local = local; });

  it.each(['ledger', 'list'])('to the whole supplier; the whole supplier here, from the %s: no question, nothing sent', async (where) => {
    await show(where); whole(); await pay('200'); quietly();
  });
  it.each(['ledger', 'list'])('on a bill line; the whole supplier here, from the %s: no question, nothing sent', async (where) => {
    await show(where); line(); await pay('200'); quietly();
  });
  it('to the whole supplier; one bill line here, on the ledger: no question, nothing sent', async () => {
    await show('ledger'); whole(); await press(/^Pay$/); await type('200'); await press(PAY); await wait(120); quietly();
  });
  it('on the same bill line, on the ledger: no question, nothing sent', async () => {
    await show('ledger'); line(); await press(/^Pay$/); await type('200'); await press(PAY); await wait(120); quietly();
  });
  it('its answer came: the same payment here is asked about as before, and "no" lets the supplier go again', async () => {
    await show('list'); other({}, { id: 'SUPP-OTHERTAB', supplier: 'sup' });
    globalThis.confirm.mockImplementation(() => false); await pay('200');
    expect(asked(SAME)).toBe(1); expect(S.sent).toEqual([]);
    globalThis.confirm.mockImplementation(() => true); await press(PAY); await wait(120);
    expect(S.sent.map((p) => p.p_id)).toEqual(['SUPP-OTHERTAB']); expect(money()).toBe(200);
  });
});

describe.each(cases)('a payment to a whole supplier without an answer is settled in another tab, from the %s, %s', (where, _m, local) => {
  const LINE = 'The earlier payment of ₹20.00 to Supplier has its answer now. Look at what is paid before you pay again.';
  const OPEN = expect.stringMatching(/^The payment of ₹20\.00 to Supplier is not on the server now\. It may still arrive/);
  const screen = () => S.screen.filter((n) => /to Supplier/.test(n.message)).map((n) => n.message);
  const to = async (path) => { await act(async () => S.go(path)); await wait(120); };
  const home = where === 'ledger' ? '/suppliers/ledger/sup' : '/suppliers';
  /** Lost, looked up and not there: the page says that it may still arrive. */
  const lost = async (amount = '20') => { S.fault = 'late'; await pay(amount); S.fault = null; await press(/^Reload and check/); await wait(120); if (box()) await press(/^Cancel/); };
  const settledElsewhere = async (n = 0) => {
    const key = `sm:bill-payment:t1:${S.sent[n].p_id}`; const oldValue = localStorage.getItem(key);
    if (n === 0) S.arrive?.();
    localStorage.removeItem(key);
    await act(async () => { window.dispatchEvent({ type: 'storage', key, oldValue, newValue: null }); }); await wait(120);
  };
  beforeEach(async () => { S.local = local; await show(where); });

  it('with the page left: said once, in place of "may still arrive"; it is still there on the page, and nothing is asked for', async () => {
    await lost(); await to('/away'); expect(screen()).toEqual([OPEN]);
    await settledElsewhere();
    expect(screen()).toEqual([LINE]);
    expect(said(/has its answer now/)).toHaveLength(1);
    if (where === 'list') { await to(home); expect(screen()).toEqual([LINE]); }
    expect([S.sent.length, money()]).toEqual([1, 20]);
  });
  it('with the page open: the same, and the list is read again', async () => {
    await lost(); await settledElsewhere();
    expect(screen()).toEqual([LINE]);
    await open(); expect(screen()).toEqual([LINE]);   // the Pay dialog alone does not take it away
  });
  it('it goes when the supplier is paid', async () => {
    await lost(); await settledElsewhere(); globalThis.confirm.mockClear();
    await pay('30');
    expect(screen().filter((m) => /has its answer/.test(m))).toEqual([]);
    expect(globalThis.confirm).not.toHaveBeenCalled(); expect(money()).toBe(50);
  });
  it('it stays when nothing was sent: another payment is on its way', async () => {
    await lost(); await settledElsewhere();
    vi.stubGlobal('navigator', { ...globalThis.navigator, userAgent: 'Chrome', onLine: true, locks: { request: async (_n, _o, fn) => fn(null) } });
    await pay('30');
    expect(S.sent).toHaveLength(1); expect(screen()).toEqual([LINE]);
  });
  it('it goes when that supplier is opened, not when another one is', async () => {
    await lost(); await to('/away'); await settledElsewhere();
    await to('/suppliers/ledger/sup2'); expect(screen()).toEqual([LINE]);
    await to('/suppliers/ledger/sup'); await readAgain(); expect(screen()).toEqual([]);
  });
  it('opened while the list is still old: it stays, and goes once the list shows the payment', async () => {
    await lost(); await to('/away'); freeze(); await settledElsewhere();
    await to('/suppliers/ledger/sup'); expect(screen()).toEqual([LINE]);
    await readAgain(); expect(screen()).toEqual([LINE]);
    S.old = null; await readAgain(); expect(screen()).toEqual([]);
  });
  it('opened with the old list and left again: it is still there when the list is right', async () => {
    await lost(); await to('/away'); freeze(); await settledElsewhere();
    await to('/suppliers/ledger/sup'); await to('/suppliers/ledger/sup2');
    S.old = null; await readAgain(); expect(screen()).toEqual([LINE]);
  });
  const ledgerOf = (id) => to(`/suppliers/ledger/${id}`);
  const panelOf = async (id) => { await to('/suppliers'); await act(async () => S.list.onOpen(S.list.rows.find((r) => r.id === id))); await wait(120); };
  describe.each([['the ledger', ledgerOf], ['the panel on the Suppliers list', panelOf]])('opening %s', (_o, arrive) => {
    const LISTS = ['purchases', 'suppliers', 'purchase_returns', 'supplier_payments'];
    const readsOf = async (id) => { await to('/away'); S.reads = []; await arrive(id); return LISTS.map((t) => S.reads.filter((x) => x === t).length); };
    it('with the line on the screen: its lists are read once more, so the figures are right and the line goes', async () => {
      await lost(); await to('/away'); freeze(); await settledElsewhere();
      S.oldOnce = new Set(['purchases', 'supplier_payments']);
      await arrive('sup');
      expect(screen()).toEqual([]);
      await open(); expect(text()).toMatch(/₹780/);
    });
    it('one more read of each list, and none for a supplier without a line, or once the line is gone', async () => {
      const usual = await readsOf('sup'); await to(home);
      await lost(); await to('/away'); freeze(); await settledElsewhere();
      expect(await readsOf('sup2')).toEqual(usual);
      expect(await readsOf('sup')).toEqual(usual.map((n) => n + 1));
      expect(screen()).toEqual([LINE]);   // the lists are still old
      S.old = null; await readAgain(); expect(screen()).toEqual([]);
      expect(await readsOf('sup')).toEqual(usual);
    });
    it('"may still arrive" asks for no read', async () => {
      const usual = await readsOf('sup'); await to(home);
      await lost(); expect(await readsOf('sup')).toEqual(usual); expect(screen()).toEqual([OPEN]);
    });
    it('the read fails: the line stays, and the supplier is still on the screen', async () => {
      await lost(); await to('/away'); freeze(); await settledElsewhere();
      if (arrive === panelOf) await to('/suppliers');
      S.listDown = true; await arrive('sup');
      expect(screen()).toEqual([LINE]);
      await act(() => quiet(1500)); await wait(120);   // its second try fails too
      expect(screen()).toEqual([LINE]);
      await act(() => quiet(4500)); await wait(120);   // the last one (lib/tableStore) must not fall into the next test
    }, 20000);
  });
  const readsNow = () => ['purchases', 'suppliers', 'purchase_returns', 'supplier_payments'].map((t) => S.reads.filter((x) => x === t).length);
  it('Pay pressed at once, the list still old: read once, the dialog\'s figure follows, what was typed stays, and the line too', async () => {
    freeze(); await lost(); await settledElsewhere();
    S.reads = []; S.old = null; await open(); await type('5'); await wait(120);
    expect(readsNow()).toEqual([1, 1, 1, 1]);
    expect(text()).toMatch(/₹780/); expect(props(box()).value).toBe('5');
    expect(screen()).toEqual([LINE]);
  });
  if (where === 'ledger') describe('Pay on a bill\'s row of the ledger', () => {
   const LATER = /when you opened this/;
   it.each([['not typed over', null, '480', 480], ['typed', '50', '50', 50]])('the amount %s: only a typed one is stopped, once', async (_a, typed, shown, sent) => {
    freeze(); await lost(); await settledElsewhere();
    S.reads = []; S.old = null; const n7 = find((p, el) => el.nodeName === 'BUTTON' && /^Pay$/.test(el.textContent))[0];
    await act(async () => props(n7).onClick({ stopPropagation() {} })); expect(props(box()).value).toBe('500');
    if (typed) await type(typed);
    await wait(120);
    expect(readsNow()).toEqual([1, 1, 1, 1]); expect(props(box()).value).toBe(shown);
    await press(PAY); await wait(120);
    if (typed) {
      expect(money()).toBe(20); expect(text()).toMatch(/₹20\.00 is paid on it now\. It was ₹0\.00 when you opened this/);
      await press(PAY); await wait(120);
    }
    expect(money()).toBe(20 + sent);
   });
   const openRow = async () => {
    freeze(); await lost(); await settledElsewhere(); S.old = null;
    const n7 = find((p, el) => el.nodeName === 'BUTTON' && /^Pay$/.test(el.textContent))[0];
    await act(async () => props(n7).onClick({ stopPropagation() {} })); expect(props(box()).value).toBe('500');
   };
   it.each([['typed', '30'], ['as filled in', null]])('paid in another tab after that read landed, the amount %s: stopped', async (_t, typed) => {
    await openRow(); if (typed) await type(typed); await wait(120);
    S.bills[0].paid_amount += 30; await readAgain(); await wait(120); expect(props(box()).value).toBe(typed || '480');
    await press(PAY); await wait(120);
    expect(S.sent).toHaveLength(1); expect(text()).toMatch(LATER);
   });
   it('that read fails, and another one later brings a change: the amount as filled in is stopped', async () => {
    freeze(); await lost(); await settledElsewhere(); S.listDown = true;
    const n7 = find((p, el) => el.nodeName === 'BUTTON' && /^Pay$/.test(el.textContent))[0];
    await act(async () => props(n7).onClick({ stopPropagation() {} })); await wait(120);
    S.listDown = false; S.old = null; await act(() => quiet(1500)); await readAgain(); await wait(120);
    expect(props(box()).value).toBe('500'); expect(text()).toMatch(/₹480/);
    await press(PAY); await wait(120); expect(S.sent).toHaveLength(1); expect(text()).toMatch(LATER);
    await act(() => quiet(4500));   // the last try of lib/tableStore must not fall into the next test
   }, 20000);
   it.each([['typed', '30'], ['as filled in', null]])('that read shows it paid in full, the amount %s: the dialog closes and says why', async (_t, typed) => {
    freeze(); await lost(); await settledElsewhere(); S.bills[0].paid_amount = 500; S.old = null;
    const n7 = find((p, el) => el.nodeName === 'BUTTON' && /^Pay$/.test(el.textContent))[0];
    await act(async () => props(n7).onClick({ stopPropagation() {} })); if (typed) await type(typed); await wait(120);
    expect(box()).toBeFalsy(); expect(said(/in full/).map((n) => n.message)).toEqual(['Bill N-7 is paid in full now.']);
    expect(screen()).toEqual([LINE]);
   });
  });
  it('Pay without a line, or with "may still arrive": nothing is read', async () => {
    S.reads = []; await open(); await wait(120); expect(readsNow()).toEqual([0, 0, 0, 0]); await press(/^Cancel/);
    await lost(); expect(screen()).toEqual([OPEN]);
    S.reads = []; await open(); await wait(120); expect(readsNow()).toEqual([0, 0, 0, 0]);
  });
  it('two open: the settled one is named, and the other may still arrive', async () => {
    await lost('20'); await lost('30'); await to('/away');
    await settledElsewhere();
    expect(screen().sort()).toEqual([LINE, expect.stringMatching(/^The payment of ₹30\.00 to Supplier is not on the server now\. It may still arrive/)]);
    await settledElsewhere(1);
    expect(screen()).toEqual([LINE.replace('20.00', '30.00')]);
  });
  it('it could not be looked up here, and is settled there: the same line in place of that notice', async () => {
    S.down = true; await lost(); S.down = false; await to('/away');
    expect(screen()).toEqual([expect.stringMatching(/could not be looked up/)]);
    await settledElsewhere();
    expect(screen()).toEqual([LINE]);
  });
  it('no notice on the screen: nothing is said', async () => {
    S.fault = 'late'; await pay('20'); S.fault = null; await press(/^Cancel/); await to('/away');
    await settledElsewhere();
    expect(screen()).toEqual([]);
  });
  it('looked up in another tab and not there: "may still arrive" stays as it is', async () => {
    await lost(); await to('/away');
    const key = `sm:bill-payment:t1:${S.sent[0].p_id}`; const oldValue = localStorage.getItem(key);
    await act(async () => { window.dispatchEvent({ type: 'storage', key, oldValue, newValue: oldValue }); }); await wait(60);
    expect(screen()).toEqual([OPEN]);
  });
  it('settled in this tab: the list says that it is recorded, and no second line', async () => {
    await lost(); S.arrive(); await to('/away'); await to(home);
    expect(screen()).toEqual([expect.stringMatching(/^The earlier payment of ₹20\.00 to Supplier is recorded, and the list shows it now/)]);
  });
});

it('on the Suppliers list, the line goes when the supplier\'s panel is opened', async () => {
  S.local = true; await show('list');
  S.fault = 'late'; await pay('20'); S.fault = null; await press(/^Reload and check/); await wait(120); if (box()) await press(/^Cancel/);
  const key = `sm:bill-payment:t1:${S.sent[0].p_id}`; const oldValue = localStorage.getItem(key); localStorage.removeItem(key);
  await act(async () => { window.dispatchEvent({ type: 'storage', key, oldValue, newValue: null }); }); await wait(120);
  freeze(); S.arrive();
  const line = () => S.screen.filter((n) => /has its answer now/.test(n.message)).length;
  const panel = (id) => act(async () => S.list.onOpen(S.list.rows.find((r) => r.id === id)));
  expect(line()).toBe(1);
  await panel('sup2'); expect(line()).toBe(1);
  await panel('sup'); expect(line()).toBe(1);   // the list is still old
  S.old = null; await readAgain(); expect(line()).toBe(0);
});

it('a credit purchase that waits in the queue: on the Purchases list, and not in what a supplier can be paid', async () => {
  S.local = true;
  const outbox = await import('../lib/offline/outbox');
  outbox.setActiveOwner('t1');
  await outbox.enqueue({ table: 'process_purchase', type: 'rpc', payload: { p_id: 'W1', p_tenant_id: 't1', p_supplier_id: 'sup', p_product_id: 'X1', p_quantity: 1, p_total_amount: 40, p_payment_type: 'CREDIT', p_date: '2026-12-22', p_notes: null, p_paid_amount: null } });
  try {
    await show('purchases'); expect(S.register.bills.map((b) => b.id).sort()).toEqual(['B1', 'B2', 'B3', 'W1']);
    expect(S.register.bills.find((b) => b.id === 'W1')).toMatchObject({ total: 40, paid: 0, due: 40 });
    await leave(); await show('list'); expect(owed()).toBe(800);
    // refused for good: it is not on the list, nor in what is due there
    const [op] = await outbox.allOps(); for (let i = 0; i < 12; i += 1) await outbox.bumpAttempts(op.opId, { status: 'FAILED' });
    expect((await outbox.allOps())[0].status).toBe('FAILED');
    await leave(); await show('purchases'); expect(S.register.bills.map((b) => b.id).sort()).toEqual(['B1', 'B2', 'B3']); expect(purchasesDue()).toBe(800);
  } finally { await outbox.clearOps(); outbox.setActiveOwner(null); }
});

describe.each(['ledger', 'list'])('unpaid bills that wait in the queue, on the %s', (where) => {
  let outbox;
  const op = (id, more) => outbox.enqueue({ table: 'process_purchase', type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_supplier_id: 'sup', p_product_id: 'X1', p_quantity: 1, p_total_amount: 40, p_payment_type: 'CREDIT', p_date: '2026-12-22', p_notes: null, p_paid_amount: null, ...more } });
  const figure = where === 'ledger' ? 'Amount due' : 'You owe';
  const note = () => (where === 'ledger' ? text() : renderToStaticMarkup(<Workspace {...S.list} />).replace(/<!-- -->|<[^>]*>/g, ''));
  const WAITS = /still waiting to be sent/;
  const due = () => (where === 'ledger' ? Number(/Amount due₹([\d,]+\.\d\d)/.exec(text())[1].replace(/,/g, '')) : owed());
  let Workspace; let renderToStaticMarkup;
  beforeEach(async () => {
    S.local = true;
    outbox = await import('../lib/offline/outbox'); outbox.setActiveOwner('t1');
    ({ default: Workspace } = await vi.importActual('../components/suppliers/SupplierWorkspace')); ({ renderToStaticMarkup } = await import('react-dom/server'));
  });
  afterEach(async () => { await outbox.clearOps(); outbox.setActiveOwner(null); });

  it('said in words, with what is due on them; the figure and what Pay offers stay the server\'s', async () => {
    await show(where); const before = due(); expect(note()).not.toMatch(WAITS); await leave();
    await op('W1'); await op('W2', { p_paid_amount: 15, p_date: '2026-12-23' }); await op('W3', { p_payment_type: 'CASH' }); await op('W4', { p_tenant_id: 't2' });
    const waiting = JSON.stringify(await outbox.allOps());
    await show(where);
    expect(note()).toContain(`2 unpaid bills of Supplier (₹65.00) are still waiting to be sent, so they are not in ${figure} yet. See them in Purchases.`);
    expect(due()).toBe(before);
    await open(); expect(text()).toContain(`₹${before}`); await press(/^Cancel/);
    expect(S.sent).toEqual([]); expect(JSON.stringify(await outbox.allOps())).toBe(waiting);
  });
  it('a bill line of it is nowhere to be paid', async () => {
    await op('W1'); await show(where);
    if (where === 'ledger') expect(find((p, el) => el.nodeName === 'BUTTON' && /^Pay$/.test(el.textContent))).toHaveLength(2);
    else expect(S.list.decorated.map((b) => b.id)).not.toContain('W1');
  });
  it('sent meanwhile: the words go and the figure has it', async () => {
    await op('W1'); await show(where); const before = due(); expect(note()).toMatch(WAITS);
    S.bills.push({ ...S.bills[0], id: 'W1', bill_id: 'W1', bill_no: null, total_amount: 40, paid_amount: 0, date: '2026-12-22' });
    await outbox.clearOps(); await readAgain();
    expect(note()).not.toMatch(WAITS); expect(due()).toBe(before + 40);
  });
  it('refused by the server for good: it does not wait, nothing is said and the figure stays', async () => {
    await op('W1'); await show(where); const before = due(); expect(note()).toMatch(WAITS);
    const [one] = await outbox.allOps(); await outbox.bumpAttempts(one.opId, { status: 'FAILED' }); await readAgain();
    expect(note()).not.toMatch(WAITS); expect(due()).toBe(before);
    await leave(); await show(where); expect(note()).not.toMatch(WAITS);
  });
  describe('it is sent while the page is open', () => {
    const SENT = /has left this computer.+ queue and is not in/; const UNREAD = /could not refresh its list\. Reload the page\./;
    let pauses; let READ;
    beforeEach(async () => { ({ READ_AGAIN_MS: READ } = await import('../hooks/useLeftQueue')); pauses = READ.splice(0, READ.length, 150, 150, 150); });
    afterEach(() => { READ.splice(0, READ.length, ...pauses); });
    const counts = () => act(async () => { S.count += 1; S.tell.forEach((f) => f()); });
    const send = async () => { S.bills.push({ ...S.bills[0], id: 'W1', bill_id: 'W1', bill_no: null, total_amount: 40, paid_amount: 0, date: '2026-12-22' }); await outbox.clearOps(); await counts(); };   // and the page reads 1.5 s later
    /** Until the figure has it something is said, at every moment. Answers how often it looked before that. */
    const never = async (before, end) => {
      let looks = 0;
      for (const until = Date.now() + 9000; Date.now() < until && !end();) { if (due() === before) { looks += 1; expect(note()).toMatch(/unpaid bill of Supplier/); } await act(async () => { await quiet(5); }); }
      expect(end()).toBe(true); return looks;
    };
    it('a slow read: said until the figure has it', async () => {
      await op('W1'); await show(where); const before = due(); S.listDelay = 300; S.reads = [];
      await send(); expect(await never(before, () => due() === before + 40)).toBeGreaterThan(5); await wait(100);
      expect(note()).not.toMatch(/unpaid bill of/); expect(S.reads.filter((t) => t === 'purchases')).toHaveLength(1);
    });
    it('one answer from before it was sent: read again, and said until then', async () => {
      await op('W1'); await show(where); const before = due(); freeze(); S.oldOnce = new Set(['purchases']);
      S.reads = []; await send(); await wait(60); expect(note()).toMatch(SENT); expect(due()).toBe(before);
      await never(before, () => due() === before + 40); await wait(100); expect(S.reads.filter((t) => t === 'purchases')).toHaveLength(2); expect(note()).not.toMatch(/unpaid bill of/);
    });
    it('no read comes through: four are tried, then the page says that it is old, until one does', async () => {
      await op('W1'); await show(where); const before = due(); S.listDown = true; S.reads = [];
      await send(); await wait(60); expect(note()).toMatch(SENT);
      await never(before, () => UNREAD.test(note())); expect(due()).toBe(before);
      expect(S.reads.filter((t) => t === 'purchases')).toHaveLength(4);
      await wait(400); expect(S.reads.filter((t) => t === 'purchases')).toHaveLength(4); expect(note()).toMatch(UNREAD);
      S.listDown = false; await readAgain(); expect(note()).not.toMatch(/unpaid bill of/); expect(due()).toBe(before + 40);
    });
    it('refused for good, and taken by a later try of the queue: nothing is said in between, then the figure has it', async () => {
      await op('W1'); await show(where); const before = due();
      const [one] = await outbox.allOps(); await outbox.bumpAttempts(one.opId, { status: 'FAILED' }); await counts(); await wait(1700);
      expect(note()).not.toMatch(/unpaid bill of/); expect(due()).toBe(before);
      await send(); await wait(1700);
      expect(due()).toBe(before + 40); expect(note()).not.toMatch(/unpaid bill of/);
    });
  });
  it('two entered together, each with its number: one bill here as on the Purchases list, since the server makes one of them; on another day it is a second one', async () => {
    const { groupPurchasesIntoBills } = await import('../lib/bills'); const { waitingPurchases } = await import('../lib/waitingPurchases');
    const onList = async () => groupPurchasesIntoBills(await waitingPurchases('t1')).length;
    await op('W1', { p_bill_no: 'INV 1' }); await op('W2', { p_bill_no: 'INV 2', p_total_amount: 60.5 }); await show(where);
    expect(note()).toContain('1 unpaid bill of Supplier (₹100.50) is still waiting'); expect(await onList()).toBe(1); await leave();
    await op('W4', { p_bill_no: 'INV 3', p_date: '2026-12-23' }); await show(where);
    expect(note()).toContain('2 unpaid bills of Supplier (₹140.50) are still waiting'); expect(await onList()).toBe(2);
  });
  it('only a cash purchase waits: nothing is said', async () => {
    await op('W3', { p_payment_type: 'CASH' }); await show(where); expect(note()).not.toMatch(WAITS);
  });
  it('of another supplier: said on the list with that name, not on this ledger', async () => {
    await op('W1', { p_supplier_id: 'sup2' }); await show(where);
    if (where === 'ledger') expect(note()).not.toMatch(WAITS); else expect(note()).toContain('1 unpaid bill of Other (₹40.00) is still waiting');
  });
});
