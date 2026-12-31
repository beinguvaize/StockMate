import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../../test/calm';

/**
 * A credit purchase of ₹140 waits in this computer's queue; the server has another bill of ₹130 of the same supplier.
 * On the web a payment goes straight to the server, which does not know the waiting bill: it is not offered. On the
 * desktop app the payment waits behind the purchase. The real page, list, hooks, notices, device copy and queue.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({ waiting: 1, tell: new Set() }));
vi.mock('../../lib/supabase', () => {
  const from = (table) => {
    const q = { ids: null, id: null, one: false };
    const run = async () => {
      if (table === 'purchases' && !q.ids && !q.one) { S.reads += 1; if (S.down) return { data: null, error: { message: 'Failed to fetch' } }; return { data: [...S.bills.values()].map((b) => ({ ...b })), error: null }; }
      if (table === 'purchases') return { data: q.ids ? [...S.bills.values()].filter((b) => q.ids.includes(b.id)) : S.bills.get(q.id) || null, error: null };
      if (table === 'suppliers') return { data: [{ id: 'sup', tenant_id: 't1', name: 'Supplier', balance: 0 }], error: null };
      return { data: q.one ? null : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => tracked(run).then(ok, no);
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
      if (S.refuses) return { data: null, error: { code: '23503', status: 409, message: 'violates foreign key constraint' } };
      S.sent.push([fn, p.p_purchase_id || p.p_id, p.p_amount]);
      if (fn === 'process_purchase') { S.bills.set(p.p_id, bill(p.p_id, p.p_total_amount)); return { data: null, error: null }; }
      const b = S.bills.get(p.p_purchase_id);
      if (!b) return { data: null, error: { code: 'P0001', status: 400, message: 'Bill not found, or already deleted' } };
      b.paid_amount += p.p_amount;
      return { data: null, error: null };
    },
  };
});
vi.mock('../../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => true, outboxEnabled: () => true, isElectron: () => S.desktop }));
vi.mock('../../context/OfflineContext', async () => {
  const { useSyncExternalStore } = await import('react');
  return { useOffline: () => { const [pendingCount, failedCount] = useSyncExternalStore((f) => { S.tell.add(f); return () => S.tell.delete(f); }, () => `${S.waiting}|${S.failed || 0}`).split('|').map(Number); return { pendingCount, failedCount }; } };
});
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const NONE = [];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: NONE, inventoryLocations: NONE, loading: false }) }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const bill = (id, total, paid = 0) => ({ id, bill_id: id, bill_no: `N-${id}`, tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-20', created_at: `2026-12-20T10:00:0${id.length}Z`, payment_type: 'CREDIT', total_amount: total, paid_amount: paid, quantity: 1 });
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root; let outbox;
const find = (test, el = document.body) => all(el, test);
const buttons = (re, el) => find((_p, x) => x.nodeName === 'BUTTON' && re.test(x.textContent), el);
const wait = (ms = 80) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const click = async (el, e = {}) => { await act(async () => props(el).onClick({ currentTarget: el, target: el, preventDefault() {}, stopPropagation() {}, ...e })); };
const row = (id) => find((p) => p['data-testid'] === 'bill' && p['data-bill'] === id)[0];
const box = (id) => find((p) => p.type === 'checkbox', row(id))[0];
const tick = (id) => act(async () => { if (!props(box(id)).disabled) props(box(id)).onChange({}); });
const tickAll = () => act(async () => props(find((p) => p['aria-label'] === 'Select all shown bills')[0]).onChange({}));
const bulk = () => find((p) => p['data-testid'] === 'bulk-bar')[0];
const key = (id, k) => act(async () => {
  const list = find((p) => typeof p.onKeyDown === 'function' && p.role !== 'tablist' && all(row(id).parentNode, () => true).length)
    .filter((el) => find((p) => p['data-bill'] === id, el).length).at(-1);
  const at = { dataset: { id }, closest: () => at, querySelector: () => null };
  props(list).onKeyDown({ target: at, key: k, preventDefault() {} });
});
const amount = () => { const el = find((p) => p.id === 'pay-amount')[0]; return el && props(el).value; };
const pay = async () => { await click(buttons(/^Record payment/).at(-1)); await wait(); };
const menu = async (id) => { await click(find((p) => p['aria-label']?.startsWith('Actions for') && p.className === 'morebtn', row(id))[0]); return find((p) => p.role === 'menu')[0]; };
const payments = () => S.sent.filter(([fn]) => fn === 'settle_purchase_payment').map(([, id, sum]) => [id, sum]);
const failed = () => S.said.filter((t) => /could not be read|not found|Not saved/.test(t));
const REASON = /Not sent yet/;
const QUIET = 1500;   // hooks/useLeftQueue: one read once the queue is quiet
/** The queue is sent, and the header's count follows it. */
const push = async (count = 0) => {
  await act(async () => (await import('../../lib/offline/syncEngine')).pushOutbox());
  S.waiting = count; S.failed = (await outbox.allOps()).filter((o) => o.status === 'FAILED').length;
  await act(async () => S.tell.forEach((f) => f())); await wait(20);
};
const send = async () => { await push(); await wait(QUIET + 150); };
const queue = (id, sum = 140, more = {}) => outbox.enqueue({ table: 'process_purchase', type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_supplier_id: 'sup', p_product_id: 'X1', p_quantity: 1, p_total_amount: sum, p_payment_type: 'CREDIT', p_date: '2026-12-20', p_notes: null, p_bill_no: `N-${id}`, p_paid_amount: null, ...more } });

const show = async () => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { NotificationProvider, useNotifications } = await import('../../context/NotificationContext');
  const { default: Page } = await import('./index.jsx');
  const Notices = () => { const { notifications } = useNotifications(); React.useEffect(() => { for (const n of notifications) if (!S.said.includes(n.message)) S.said.push(n.message); }, [notifications]); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/purchases']}><NotificationProvider><Notices /><Page /></NotificationProvider></MemoryRouter>); });
  await wait(150);
};

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { bills: new Map([['B1', bill('B1', 130)]]), sent: [], said: [], reads: 0, failed: 0, down: false, refuses: false, desktop: false, waiting: 1 });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  outbox = await import('../../lib/offline/outbox'); outbox.setActiveOwner('t1'); await outbox.clearOps();
  await queue('W1');
});
afterEach(async () => {
  const { wasSeen } = await import('../../lib/billPaymentNotes'); await act(async () => wasSeen('t1', ['B1', 'W1']));
  await act(async () => root.unmount()); await rest(); await outbox.clearOps(); outbox.setActiveOwner(null); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks();
});

describe('on the web, a purchase that waits to be sent is not paid', () => {
  const some = [['each one ticked', async () => { await tick('B1'); await tick('W1'); }], ['"select all"', tickAll], ['the X key', async () => { await key('B1', 'x'); await key('W1', 'x'); }]];
  it.each(some)('several bills, %s: the count, the total and what is sent are the server\'s bill alone', async (_w, choose) => {
    await show(); expect(row('W1')).toBeTruthy();
    await choose();
    expect(bulk().textContent).toMatch(/1 selected/); expect(bulk().textContent).toMatch(/130\.00/); expect(bulk().textContent).not.toMatch(/270|140/);
    await click(buttons(/^Record payment/, bulk())[0]);
    expect(amount()).toBe('130.00');
    await pay();
    expect(payments()).toEqual([['B1', 130]]); expect(failed()).toEqual([]); expect(amount()).toBeUndefined();
  });

  it('the closed row says "Not sent yet", the server\'s bill does not', async () => {
    await show(); expect(row('W1').textContent).toMatch(/Not sent yet/); expect(row('B1').textContent).not.toMatch(/Not sent yet/);
    await send(); expect(row('W1').textContent).not.toMatch(/Not sent yet/);
  });

  it('two with their own numbers that will be one bill: the closed row says there is one more, the opened one says both', async () => {
    await wait(10); await queue('W2', 60.5); await show(); const r = row('W1');
    expect(row('W2')).toBeFalsy(); expect(r.textContent).toMatch(/N-W1 \+1 more/); expect(r.textContent).toMatch(/200\.50/);
    await click(find((p) => p.className === 'chevbtn', r)[0]);
    expect(find((p) => p['data-testid'] === 'bill-line', row('W1')).map((l) => /Bill no\. (N-W\d)/.exec(l.textContent)?.[1])).toEqual(['N-W1', 'N-W2']);
    expect(row('B1').textContent).not.toMatch(/\+1 more|Bill no\./);
  });

  it('its box cannot be ticked and says why', async () => {
    await show(); expect(props(box('W1')).disabled).toBe(true); expect(props(box('W1')).title).toMatch(REASON); expect(props(box('B1')).disabled).toBeFalsy();
  });

  const lookAt = async () => { const { noticeOf } = await import('../../lib/billPaymentNotes'); noticeOf('t1', { about: 'after:B1', seen: ['B1'], ids: [], supplier: 'sup', onList: () => false, takeAway: () => {} }); };
  it.each([['part paid', 50, '80.00'], ['paid in full', 130, undefined]])('the open dialog follows the read, the bill %s by then: without the waiting one', async (_w, paid, left) => {
    await show(); await lookAt(); await tickAll();
    S.bills.get('B1').paid_amount = paid;   // elsewhere: the list here is still old
    await click(buttons(/^Record payment/, bulk())[0]); await wait(150);
    expect(amount()).toBe(left);
    if (left) { await pay(); expect(payments()).toEqual([['B1', 80]]); } else expect(S.said).toContain('Bill N-B1 is paid in full now.');
    expect(failed()).toEqual([]);
  });

  it('no "Record payment" in its menu, under the row or on the bill, and no Edit bill (it takes a payment too); each says why', async () => {
    await show();
    const m = await menu('W1'); expect(m.textContent).not.toMatch(/Record payment|Edit bill/); expect(m.textContent).toMatch(REASON); expect(m.textContent).toMatch(/Open bill/);
    await key('W1', 'Enter'); expect(buttons(/^Record payment/, row('W1'))).toEqual([]); expect(row('W1').textContent).toMatch(REASON);
    await key('B1', 'Enter'); expect(buttons(/^Record payment/, row('B1'))).toHaveLength(1); expect(row('B1').textContent).not.toMatch(REASON);
    await click(buttons(/^Open bill/, row('W1'))[0]);
    const footer = buttons(/^Print voucher/)[0].parentNode; expect(buttons(/^Record payment/, footer)).toEqual([]);
    const page = find((p) => p['data-testid'] === 'bill-detail')[0]; expect(page.textContent).toMatch(REASON); expect(buttons(/^Edit bill/, page)).toEqual([]);
  });

  it('the P key opens nothing and says why; on the other bill it opens the payment', async () => {
    await show(); await key('W1', 'p'); expect(amount()).toBeUndefined(); expect(document.body.textContent).toMatch(REASON);
    await key('W1', 'e'); expect(document.body.textContent).not.toMatch(/Save changes/);
    await key('B1', 'p'); expect(amount()).toBe('130.00');
  });

  it('just entered, before any reload: the same', async () => {
    await outbox.clearOps(); await show(); expect(row('W1')).toBeFalsy();
    await queue('W2', 140, { p_date: '2026-12-21' });   // another day: a bill of its own
    S.waiting = 2; await act(async () => S.tell.forEach((f) => f())); await wait();
    expect(props(box('W2')).disabled).toBe(true);
  });

  it('nothing holds it afterwards: once sent it is read, and paid like any bill', async () => {
    await show(); await tickAll(); await key('W1', 'p'); await wait();
    const before = S.reads; await send();
    expect(S.reads).toBe(before + 1);
    expect(props(box('W1')).disabled).toBeFalsy();
    await key('W1', 'p'); expect(amount()).toBe('140.00'); expect(find((p) => p['data-testid'] === 'pay-held')).toEqual([]);
    await pay(); expect(payments()).toEqual([['W1', 140]]); expect(failed()).toEqual([]);
  });

  it('five sent one after the other: one read, once the queue is quiet, and all can be paid', async () => {
    const ids = ['W1', 'W2', 'W3', 'W4', 'W5']; for (const id of ids.slice(1)) await queue(id);
    S.waiting = 5; await show(); const before = S.reads;
    for (const [n, op] of (await outbox.allOps()).entries()) {   // as the queue goes: the header's count after each
      S.bills.set(op.payload.p_id, bill(op.payload.p_id, 140)); await outbox.removeOp(op.opId);
      S.waiting = 4 - n; await act(async () => S.tell.forEach((f) => f())); await wait(120);
    }
    expect(S.reads).toBe(before);
    await wait(QUIET + 150); expect(S.reads).toBe(before + 1);
    for (const id of ids) expect(props(box(id)).disabled).toBeFalsy();
  });

  it('nothing leaves the queue: nothing is read, also when something is added to it', async () => {
    await show(); const before = S.reads;
    await queue('W2', 140, { p_date: '2026-12-21' }); S.waiting = 2; await act(async () => S.tell.forEach((f) => f())); await wait(QUIET + 300);
    expect(S.reads).toBe(before); expect(row('W2')).toBeTruthy();
  });

  it('refused for good, then taken by the queue\'s own next try with the page open: the row and the totals are there', async () => {
    vi.stubGlobal('navigator', { onLine: true });   // offline, no refusal counts as one
    await show(); S.refuses = true; for (let i = 0; i < 12; i += 1) await push(1);
    expect((await outbox.allOps()).map((o) => o.status)).toEqual(['FAILED']);
    await wait(QUIET + 300); expect(row('W1')).toBeFalsy();
    const still = S.reads; await push(1); await push(1); await wait(QUIET + 300); expect(S.reads).toBe(still);   // refused again: no read
    S.refuses = false; await send();
    expect(S.reads).toBe(still + 1); expect(row('W1')).toBeTruthy(); expect(props(box('W1')).disabled).toBeFalsy();
    await tickAll(); expect(bulk().textContent).toMatch(/270\.00/);
  }, 20000);

  it('that read fails: it is tried again, and then the bill can be paid', async () => {
    await show(); const before = S.reads; S.down = true; await send();
    expect(S.reads).toBe(before + 1); expect(row('W1')).toBeTruthy(); expect(props(box('W1')).disabled).toBe(true);
    S.down = false; await wait(2300); expect(S.reads).toBe(before + 2); expect(props(box('W1')).disabled).toBeFalsy();
  }, 20000);

  it('the server has it although it still waits here (its answer was lost): it can be paid', async () => {
    S.bills.set('W1', bill('W1', 140)); await show();
    await key('W1', 'p'); expect(amount()).toBe('140.00');
  });
});

it('on the desktop app it is paid as before: ticked, counted, and its payment waits behind the purchase', async () => {
  S.desktop = true; await show();
  expect(buttons(/^Record payment/, await menu('W1'))).toHaveLength(1);
  await tickAll(); expect(bulk().textContent).toMatch(/2 selected/); expect(bulk().textContent).toMatch(/270\.00/);
  await click(buttons(/^Record payment/, bulk())[0]); expect(amount()).toBe('270.00');
  await pay();
  const queued = (await outbox.allOps()).map((o) => [o.table, o.payload.p_purchase_id || o.payload.p_id, o.payload.p_amount]);
  expect(queued[0]).toEqual(['process_purchase', 'W1', undefined]);
  expect(queued.slice(1).sort()).toEqual([['settle_purchase_payment', 'B1', 130], ['settle_purchase_payment', 'W1', 140]]);
  expect(S.sent).toEqual([]); expect(failed()).toEqual([]);
});
