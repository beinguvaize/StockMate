import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom.js';
import { emptyDevice } from '../test/calm';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { todayISOInAppTZ } from '../lib/utils';

/**
 * Closing the day while bills of it are still in this browser: the page, its
 * hook and the real queue. The server and the sending are stand-ins. Made-up data.
 */
const S = vi.hoisted(() => ({}));
vi.mock('../lib/supabase', () => ({ supabase: { from: (...a) => S.client.from(...a), rpc: (...a) => S.client.rpc(...a) } }));
vi.mock('../lib/offline/hookAdapter', () => ({ fetchWithCache: async (_t, run) => ({ ...(await run()), error: null }) }));
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => S.local, outboxEnabled: () => S.local }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ ...S.counts, syncNow: S.syncNow }) }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ inventoryLocations: [] }) }));
vi.mock('../components/daybook/BankReconciliation', () => ({ default: () => null }));
globalThis.React = React;

const ALL = '00000000-0000-0000-0000-000000000000';
const today = todayISOInAppTZ();
let dom; let root; let pg; let outbox; let DayBook;

const all = (el, test, out = []) => { if (el.nodeType === 1 && test(el)) out.push(el); for (const c of el.childNodes) all(c, test, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const text = () => document.body.textContent;
const button = (words) => all(document.body, (e) => e.nodeName === 'BUTTON' && words.test(e.textContent || '')).at(-1);
const settle = (ms = 60) => act(async () => { await new Promise((r) => { setTimeout(r, ms); }); });
const press = async (words) => { await act(async () => { props(button(words)).onClick({}); }); await settle(); };
const type = (words, value) => act(async () => { props(all(document.body, (e) => props(e)?.placeholder === words)[0]).onChange({ target: { value } }); });
const saved = () => pg.requests.filter((r) => r.table === 'rpc/save_day_book').map((r) => r.body);
const render = () => act(async () => { root.render(<MemoryRouter><DayBook /></MemoryRouter>); });
const bill = (id, more) => outbox.enqueue({ table: 'process_sale', type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_shop_id: null, p_items: [], p_total_amount: 500, p_paid_amount: 300, p_payment_method: 'CASH', p_payment_status: 'PARTIAL', p_date: today, ...more } });
const refuse = async (id) => { for (const op of await outbox.allOps()) if (op.payload.p_id === id) await outbox.bumpAttempts(op.opId, { status: 'FAILED' }); };
/** The bill reaches the server: its money is in the cash book. */
const arrive = async (id, taken = 300) => {
  for (const op of await outbox.allOps()) if (op.payload.p_id === id) await outbox.removeOp(op.opId);
  pg.db.sales.push({ id, tenant_id: 't1', date: today, totalAmount: 500, paidAmount: taken, paymentMethod: 'CASH', created_at: `${today}T06:00:00Z`, deleted_at: null });
  pg.db.account_transactions.push({ id: `tx-${id}`, tenant_id: 't1', ref_type: 'SALE', ref_id: id, type: 'IN', amount: taken, payment_mode: 'CASH', date: today, created_at: `${today}T06:00:00Z`, deleted_at: null });
};

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { local: true, counts: { pendingCount: 0, failedCount: 0 }, syncNow: vi.fn(async () => null) });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  pg = fakePostgrest({
    day_book: [{ id: 'D1', tenant_id: 't1', location_id: ALL, date: today, deleted_at: null, opening_balance: 1000, is_closed: false }],
    sales: [], expenses: [], purchases: [], client_payments: [], supplier_payments: [], account_transactions: [], client_refunds: [],
  }, { rpc: {
    day_book_stamp: (_p, db) => JSON.stringify([db.sales, db.account_transactions]),
    save_day_book: (p, db) => { Object.assign(db.day_book[0], { is_closed: true, closing_balance: p.p_closing }); return { duplicate: false, day: db.day_book[0] }; },
  } });
  const { createClient } = await import('@supabase/supabase-js');
  S.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
  outbox = await import('../lib/offline/outbox');
  outbox.setActiveOwner('t1'); await outbox.clearOps();
  ({ default: DayBook } = await import('./DayBook.jsx'));
  root = (await import('react-dom/client')).createRoot(dom.container);
  await render(); await settle();
});
afterEach(async () => { await act(async () => root.unmount()); await outbox.clearOps(); outbox.setActiveOwner(null); dom.cleanup(); vi.restoreAllMocks(); });

const CLOSE = /Close & Lock Day/; const LOCK = /Confirm & Lock Day/;

describe('nothing of the day waits', () => {
  it('no bill at all: closes as before', async () => {
    await press(CLOSE);
    expect(text()).not.toContain('not reached the server');
    await press(LOCK);
    expect(saved()).toHaveLength(1);
    expect(S.syncNow).not.toHaveBeenCalled();
  });
  it.each([
    ['another day', () => bill('B1', { p_date: '2020-01-01' })],
    ['another shop', () => bill('B1', { p_tenant_id: 't2' })],
    ['not a bill', () => outbox.enqueue({ table: 'adjust_inventory_atomic', type: 'rpc', payload: { p_id: 'B1', p_tenant_id: 't1', p_date: today } })],
    ['this shop keeps no bills in the browser', async () => { await bill('B1'); S.local = false; }],
  ])('%s: not asked', async (_, put) => {
    await put(); await press(CLOSE);
    expect(button(LOCK)).toBeTruthy();
  });
  it('its answer was lost and the server has it: not asked', async () => {
    await arrive('B1'); await bill('B1');
    await act(async () => root.unmount()); root = (await import('react-dom/client')).createRoot(dom.container); await render(); await settle();
    await press(CLOSE);
    expect(button(LOCK)).toBeTruthy();
  });
});

describe('bills of the day are here', () => {
  it('says how many waiting and refused, their totals and what was taken; Wait changes nothing', async () => {
    await bill('B1'); await bill('B2', { p_total_amount: 200, p_paid_amount: null, p_payment_status: 'PAID' }); await bill('B3', { p_total_amount: 70, p_paid_amount: 900 });
    await refuse('B3'); const before = await outbox.allOps();
    await press(CLOSE);
    for (const w of ['3 bills have not reached the server', '2 bills waiting₹700.00 (₹500.00 taken)', '1 bill refused₹70.00 (₹70.00 taken)', 'If you close now, these bills are left out.']) expect(text()).toContain(w);
    expect(button(LOCK)).toBeUndefined();
    await press(/^Wait$/);
    expect(text()).not.toContain('not reached the server');
    expect(saved()).toHaveLength(0);
    expect(await outbox.allOps()).toEqual(before);
  });
  it('Send now: they go, the day is read again, and the close has their money', async () => {
    await bill('B1'); S.syncNow.mockImplementation(async () => { await arrive('B1'); return 'now'; });
    await press(CLOSE); await press(/Send now/);
    expect(text()).toContain('Expected Cash₹1,300');
    await press(LOCK);
    expect(saved()).toHaveLength(1);
    expect(saved()[0].p_closing).toBe(1300);
  });
  it('Send now and only 1 of 2 goes: the day is read again, and the close has the money of the one that went', async () => {
    await bill('B1'); await bill('B2'); S.syncNow.mockImplementation(async () => { await arrive('B1'); return 'now'; });
    await press(CLOSE); await press(/Send now/);
    expect(text()).toContain('1 bill has not reached the server');
    await press(/Close anyway/);
    expect(text()).toContain('Expected Cash₹1,300');
    await press(LOCK);
    expect(saved()[0].p_closing).toBe(1300);
  });
  it('one of two goes by itself while the question is open: the day is read again', async () => {
    await bill('B1'); await bill('B2'); await press(CLOSE);
    await arrive('B1'); S.counts = { pendingCount: 1, failedCount: 0 }; await render(); await settle();
    await press(/Close anyway/);
    expect(text()).toContain('Expected Cash₹1,300');
  });
  it('a bill changed twice before it was sent: the last change counts, whatever order the queue is stored in', async () => {
    const uuid = vi.spyOn(crypto, 'randomUUID');
    const change = (total) => outbox.enqueue({ table: 'edit_sale', type: 'rpc', payload: { p_id: 'B1', p_tenant_id: 't1', p_total_amount: total, p_paid_amount: total, p_payment_status: 'PAID', p_date: today } });
    // Stored by id: the last change comes first, the first one last.
    uuid.mockReturnValueOnce('b'); await bill('B1');
    uuid.mockReturnValueOnce('c'); await change(800);
    uuid.mockReturnValueOnce('a'); await change(900);
    expect((await outbox.outboxSummary()).mineRows.map((o) => o.payload.p_total_amount)).toEqual([900, 500, 800]);
    await press(CLOSE);
    expect(text()).toContain('1 bill waiting₹900.00 (₹900.00 taken)');
  });
  it('sent by itself while the question is open: on to the close, with its money', async () => {
    await bill('B1'); await press(CLOSE);
    await arrive('B1'); S.counts = { pendingCount: 1, failedCount: 0 }; await render(); await settle();
    expect(text()).toContain('Expected Cash₹1,300');
  });
  it('Send now and one is refused: says so, and the day can still be closed without it', async () => {
    await bill('B1'); S.syncNow.mockImplementation(async () => { await refuse('B1'); return 'now'; });
    await press(CLOSE); await press(/Send now/);
    expect(text()).toContain('1 bill refused');
    for (const w of ['1 bill has not reached the server', 'this bill is left out']) expect(text()).toContain(w);
    expect(text()).toContain('Tried to send. 1 bill still could not go.');
    expect(saved()).toHaveLength(0);
    await press(/Close anyway/); await press(LOCK);
    expect(saved()).toHaveLength(1);
    expect(saved()[0].p_closing).toBe(1000);
    expect(await outbox.allOps()).toHaveLength(1);
  });
  it('one more comes while the close dialog is open: asked again, and the count typed is kept', async () => {
    await bill('B1'); await press(CLOSE); await press(/Close anyway/);
    await type('Count cash in drawer', '990'); await bill('B2');
    await press(LOCK);
    expect(text()).toContain('2 bills have not reached the server');
    expect(saved()).toHaveLength(0);
    await press(/Close anyway/);
    expect(saved()).toHaveLength(1);
    expect(saved()[0]).toMatchObject({ p_physical: 990, p_closing: 1000 });
  });
  it('sent after the count was typed: back in the close dialog with the count and the new figure', async () => {
    await press(CLOSE); await type('Count cash in drawer', '1290'); await bill('B1');
    S.syncNow.mockImplementation(async () => { await arrive('B1'); return 'now'; });
    await press(LOCK); await press(/Send now/);
    expect(text()).toContain('Expected Cash₹1,300');
    await press(LOCK);
    expect(saved()[0]).toMatchObject({ p_physical: 1290, p_closing: 1300 });
  });
  it('the queue cannot be read: not taken as empty', async () => {
    const all0 = IDBObjectStore.prototype.getAll;
    IDBObjectStore.prototype.getAll = function broken(...a) { if (this.name === 'outbox') throw new Error('unreadable'); return all0.apply(this, a); };
    try {
      await press(CLOSE);
      expect(text()).toContain('Could not check for waiting bills');
      expect(saved()).toHaveLength(0);
      await press(/Close anyway/); await press(LOCK);
      expect(saved()).toHaveLength(1);
    } finally { IDBObjectStore.prototype.getAll = all0; }
  });
});
