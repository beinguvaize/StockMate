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
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (...a) => S.told.push(a[0]) }) }));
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
const change = (id, more) => outbox.enqueue({ table: 'edit_sale', type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_total_amount: 500, p_paid_amount: 450, p_payment_method: 'CASH', p_payment_status: 'PARTIAL', p_date: today, ...more } });
const reload = async () => { await act(async () => root.unmount()); root = (await import('react-dom/client')).createRoot(dom.container); await render(); await settle(); };
const refuse = async (id) => { for (const op of await outbox.allOps()) if (op.payload.p_id === id) await outbox.bumpAttempts(op.opId, { status: 'FAILED' }); };
/** The bill reaches the server: its money is in the cash book. */
const arrive = async (id, taken = 300) => {
  for (const op of await outbox.allOps()) if (op.payload.p_id === id) await outbox.removeOp(op.opId);
  pg.db.sales.push({ id, tenant_id: 't1', date: today, totalAmount: 500, paidAmount: taken, paymentMethod: 'CASH', created_at: `${today}T06:00:00Z`, deleted_at: null });
  pg.db.account_transactions.push({ id: `tx-${id}`, tenant_id: 't1', ref_type: 'SALE', ref_id: id, type: 'IN', amount: taken, payment_mode: 'CASH', date: today, created_at: `${today}T06:00:00Z`, deleted_at: null });
};

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { late: 'old', local: true, told: [], counts: { pendingCount: 0, failedCount: 0 }, syncNow: vi.fn(async () => null) });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  pg = fakePostgrest({
    day_book: [{ id: 'D1', tenant_id: 't1', location_id: ALL, date: today, deleted_at: null, opening_balance: 1000, is_closed: false }],
    sales: [], expenses: [], purchases: [], client_payments: [], supplier_payments: [], account_transactions: [], client_refunds: [],
  }, { rpc: {
    day_book_stamp: (_p, db) => JSON.stringify([db.sales, db.account_transactions]),
    save_day_book: (p, db) => { Object.assign(db.day_book[0], p.p_action === 'OPENING' ? { opening_balance: p.p_opening } : { is_closed: p.p_action === 'CLOSE', closing_balance: p.p_closing }); return { duplicate: false, day: db.day_book[0] }; },
  } });
  const { createClient } = await import('@supabase/supabase-js');
  // `S.late`: what day_book_late_cash answers; 'old' for a server without it (before 20270316), as PostgREST says so.
  const fetch = async (url, init) => {
    if (!String(url).includes('/rpc/day_book_late_cash')) return pg.fetch(url, init);
    if (S.late === 'silent') return new Promise(() => {});
    return S.late === 'old' ? new Response(JSON.stringify({ code: 'PGRST202', message: 'Could not find the function' }), { status: 404 })
      : S.late === 'down' ? new Response(JSON.stringify({ code: 'XX000', message: 'down' }), { status: 400 })
        : new Response(JSON.stringify(S.late), { status: 200, headers: { 'content-type': 'application/json' } });
  };
  S.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch } });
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
    // The count was typed before the cash of B2 was named: back to it.
    await press(/Close anyway/);
    expect(saved()).toHaveLength(0);
    expect(text()).toContain('Do not count the ₹600.00 cash taken on the bills left out.');
    await press(LOCK);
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

describe('cash of the bills left out is not to be counted', () => {
  const NEXT = "Add it to the next day's opening.";
  it('waiting: said in the question and where the cash is counted, with the next opening', async () => {
    await bill('B1'); await press(CLOSE);
    const words = `Do not count the ₹300.00 cash taken on the bill left out. ${NEXT}`;
    expect(text()).toContain(words);
    await press(/Close anyway/);
    expect(button(LOCK)).toBeTruthy();
    expect(text()).toContain(words);
  });
  const RETRY = 'Retry what was refused before you close. If you close now, do not count the ';
  it('refused: retried first, or not counted and in the next opening, as what waits; here and where the cash is counted', async () => {
    await bill('B1'); await refuse('B1'); await press(CLOSE);
    const words = `${RETRY}₹300.00 cash taken on the bill left out. ${NEXT} What was refused is sent again by itself.`;
    expect(text()).toContain(words);
    expect(text()).not.toMatch(/enter it|do not retry/); // every sync sends it: both would be saved
    await press(/Close anyway/);
    expect(text()).toContain(words);
  });
  it('two refused', async () => {
    await bill('B1'); await bill('B2'); await refuse('B1'); await refuse('B2'); await press(CLOSE);
    expect(text()).toContain(`${RETRY}₹600.00 cash taken on the bills left out. ${NEXT} What was refused is sent again by itself.`);
  });
  it('changed before it was sent, both refused: the last change, which goes after it', async () => {
    await bill('B1'); await change('B1', { p_paid_amount: 400 }); await change('B1'); await refuse('B1'); await press(CLOSE);
    expect(text()).toContain('1 bill refused₹500.00 (₹450.00 taken)');
    expect(text()).toContain(`${RETRY}₹450.00 cash taken on the bill left out.`);
  });
  it('the bill refused, its change not tried yet: the change', async () => {
    await bill('B1'); await refuse('B1'); await change('B1'); await press(CLOSE);
    expect(text()).toContain(`${RETRY}₹450.00 cash taken on the bill left out.`);
  });
  it('the bill waits, only its change was refused: the bill as it was', async () => {
    await bill('B1'); await change('B1');
    for (const op of await outbox.allOps()) if (op.table === 'edit_sale') await outbox.bumpAttempts(op.opId, { status: 'FAILED' });
    await press(CLOSE);
    expect(text()).toContain('Do not count the ₹300.00 cash taken on the bill left out.');
  });
  it('refused, paid by UPI: no line', async () => {
    await bill('B1', { p_payment_method: 'UPI' }); await refuse('B1'); await press(CLOSE);
    expect(text()).toContain('1 bill refused');
    expect(text()).not.toContain('Retry what');
  });
  it('both: the cash of both goes to the next opening', async () => {
    await bill('B1'); await bill('B2', { p_paid_amount: 50 }); await refuse('B2'); await press(CLOSE);
    expect(text()).toContain("do not count the ₹350.00 cash taken on the bills left out. Add it to the next day's opening. What was refused is sent again by itself.");
  });
  it.each([
    ['UPI', { p_payment_method: 'UPI' }],
    ['nothing taken', { p_paid_amount: 0, p_payment_status: 'UNPAID' }],
    ['credit without a client', { p_payment_method: 'CREDIT' }],
  ])('%s: no line', async (_, more) => {
    await bill('B1', more); await press(CLOSE);
    expect(text()).toContain('1 bill waiting');
    expect(text()).not.toContain('Do not count');
    await press(/Close anyway/);
    expect(text()).not.toContain('Do not count');
  });
  it('cash taken at the counter on a credit bill of a client: the server posts it as a cash payment, so it counts', async () => {
    await bill('B1', { p_payment_method: 'CREDIT', p_shop_id: 'c1' }); await press(CLOSE);
    expect(text()).toContain('Do not count the ₹300.00 cash');
  });
  it('the bill goes while the cash is being counted: not closed on the old words', async () => {
    await bill('B1'); await press(CLOSE); await press(/Close anyway/);
    await type('Count cash in drawer', '1000'); await arrive('B1');
    await press(LOCK);
    expect(saved()).toHaveLength(0);
    expect(S.told.join()).toContain('the day was not closed');
    expect(text()).toContain('Expected Cash₹1,300');
    expect(text()).not.toContain('Do not count');
    await type('Count cash in drawer', '1300'); await press(LOCK);
    expect(saved()[0]).toMatchObject({ p_physical: 1300, p_closing: 1300 });
  });
});

describe('a server that keeps late cash for the next day (20270316)', () => {
  const ITSELF = 'Once it arrives, it is added to the next day by itself.';
  it.each([['nothing late', null], ['some late', 40]])('%s: nobody is told to add it to the opening as well', async (_, late) => {
    S.late = late; await reload();
    await bill('B1'); await press(CLOSE);
    const words = `Do not count the ₹300.00 cash taken on the bill left out. ${ITSELF}`;
    expect(text()).toContain(words);
    await press(/Close anyway/);
    expect(button(LOCK)).toBeTruthy();
    expect(text()).toContain(words);
    expect(text()).not.toContain("next day's opening");
  });
  it('refused: the same', async () => {
    S.late = null; await reload();
    await bill('B1'); await refuse('B1'); await press(CLOSE);
    expect(text()).toContain(`If you close now, do not count the ₹300.00 cash taken on the bill left out. ${ITSELF} What was refused is sent again by itself.`);
  });
  it('it did not answer: nothing is asked about the bill yet, the day is read again', async () => {
    S.late = 'down'; await reload();
    await bill('B1'); await press(CLOSE);
    expect(text()).not.toMatch(/next day|Do not count/);
    expect(button(LOCK)).toBeUndefined();
  });
  it('the late cash has its own line, and the closing sent has it', async () => {
    S.late = 40; await reload();
    expect(text()).toContain('Arrived after the close');
    expect(text()).toContain('Bills, payments or changes of earlier days, saved later.');
    await press(CLOSE); await press(LOCK);
    expect(saved()[0]).toMatchObject({ p_opening: 1000, p_closing: 1040 });
  });
  it.each([['none', 0], ['an older server', 'old']])('%s: no line, and the closing as before', async (_, late) => {
    S.late = late; await reload();
    expect(text()).not.toMatch(/after (the )?close/);
    await press(CLOSE); await press(LOCK);
    expect(saved()[0]).toMatchObject({ p_opening: 1000, p_closing: 1000 });
  });
});

describe('the server does not say what came late, and the rest of the day is read', () => {
  // 200 came late and the drawer has it: 1,200. Closed without it, that would be a false 200 over.
  beforeEach(async () => { S.late = 'down'; await reload(); });
  it('the close is refused and nothing is saved; the next read answers, and the close is right', async () => {
    S.late = 200;
    await press(CLOSE); await settle();
    expect(button(LOCK)).toBeUndefined();
    expect(saved()).toEqual([]);
    expect(S.told.at(-1)).toContain('This day could not be checked, so it was not closed. Close it again.');
    expect(text()).toContain('Arrived after the close');
    await press(CLOSE); await type('Count cash in drawer', '1200'); await press(LOCK);
    expect(saved()).toHaveLength(1);
    expect(saved()[0]).toMatchObject({ p_action: 'CLOSE', p_closing: 1200, p_physical: 1200 });
  });
  const MISSING = 'Cash that arrived after the close could not be read. The closing below may be without it, so the day cannot be closed yet.';
  it('the page says the figure is missing, until it is read', async () => {
    expect(text()).toContain(MISSING);
    S.late = 200; await press(/^Try again$/); await settle();
    expect(text()).not.toContain('could not be read'); expect(text()).toContain('Arrived after the close');
  });
  it('still no answer: still refused', async () => {
    for (let i = 0; i < 2; i += 1) { await press(CLOSE); await settle(); expect(button(LOCK)).toBeUndefined(); }
    expect(saved()).toEqual([]);
  });
  const NO_DIFFERENCE = 'The difference is shown once the cash that arrived after the close is read.';
  it('unread on the read after an opening was saved: said, and the dialog does not open', async () => {
    S.late = 200; await reload();
    S.late = 'down';
    await type('Enter opening amount', '1100'); await press(/Save Opening Balance/); await settle();
    expect(text()).toContain(MISSING);
    await press(CLOSE); await settle();
    expect(button(LOCK)).toBeUndefined();
    expect(saved().map((c) => c.p_action)).toEqual(['OPENING']);
  });
  it('no over or short, and no count to save', async () => {
    await type('Enter physical cash count', '1200');
    expect(text()).toContain(NO_DIFFERENCE);
    expect(button(/Save Count/)).toBeUndefined();
    expect(text()).not.toMatch(/Cash (Surplus|Over|Short)|Exact|Balanced|₹200\.00/i);
    S.late = 200; await press(/^Try again$/); await settle();
    expect(text()).not.toContain(NO_DIFFERENCE);
    await press(/Save Count/);
    expect(saved()[0]).toMatchObject({ p_action: 'COUNT', p_closing: 1200, p_physical: 1200 });
  });
  it('a closed day has it in its own row: shown, nothing missing', async () => {
    Object.assign(pg.db.day_book[0], { is_closed: true, closing_balance: 1200, physical_cash: 1200, variance: 0, late_cash: 200 });
    await reload();
    expect(text()).toContain('Arrived after the close'); expect(text()).not.toContain('could not be read');
    await press(/History/);
    expect(text()).not.toContain('₹200.00');
  });
  it('no answer at all: after 15 seconds the day is shown, and says so', async () => {
    S.late = 'silent';
    const later = globalThis.setTimeout; const waits = [];
    vi.spyOn(globalThis, 'setTimeout').mockImplementation((f, ms, ...a) => { if (ms === 15000) waits.push(f); return later(f, ms, ...a); });
    await reload();
    expect(text()).not.toContain('Cash Reconciliation');
    await act(async () => { waits.forEach((f) => f()); }); await settle();
    expect(text()).toContain(MISSING); expect(text()).toContain('Cash Reconciliation');
  });
  it('an opening is saved: it has no figure of the page, and the server works out its own', async () => {
    await type('Enter opening amount', '1100'); await press(/Save Opening Balance/);
    expect(saved()[0]).toMatchObject({ p_action: 'OPENING', p_opening: 1100 });
    expect('p_seen' in saved()[0]).toBe(false);
  });
});

describe('an opening counted over a day nobody closed, its cash entered later', () => {
  it('it is the same figure as the cash carried now: still told to save it again', async () => {
    const [d] = pg.db.day_book;
    pg.db.day_book = [{ ...d, opening_balance: 1200 }, { ...d, id: 'D0', date: '2020-01-02', is_closed: true, physical_cash: 1000, closing_balance: 1000, variance: 0 }];
    pg.db.account_transactions.push({ id: 'T1', tenant_id: 't1', date: '2020-01-03', direction: 'IN', amount: 200, mode: 'CASH', ref_type: 'SALE', ref_id: 'B9', note: null });
    S.late = 200; await reload();
    expect(text()).toContain('If your opening count already had this cash, save the opening again.');
  });
});

describe('a change to a bill the server already has', () => {
  beforeEach(async () => { await arrive('B1'); await reload(); });
  it('waiting: named, with what the close takes and the cash it adds', async () => {
    await change('B1'); await press(CLOSE);
    for (const w of ['1 change to a bill has not reached the server', '1 change to a bill is waiting', 'the changed bill keeps its old amount', 'Do not count the ₹150.00 cash added by the change left out.']) expect(text()).toContain(w);
    expect(button(LOCK)).toBeUndefined();
  });
  it('refused: named; sent again, it is posted on the day of the bill, so its cash goes with the next opening', async () => {
    await change('B1'); await refuse('B1'); await press(CLOSE);
    expect(text()).toContain("Retry what was refused before you close. If you close now, do not count the ₹150.00 cash added by the change left out. Add it to the next day's opening. What was refused is sent again by itself.");
    expect(text()).not.toContain('enter');
    expect(text()).toContain('1 change to a bill was refused');
    expect(text()).toContain('To see why a change was refused');
  });
  it('beside a bill that waits', async () => {
    await change('B1'); await bill('B2'); await press(CLOSE);
    expect(text()).toContain('1 bill and 1 change to a bill have not reached the server');
    expect(text()).toContain('this bill is left out and the changed bill keeps its old amount.');
    expect(text()).toContain('Do not count the ₹450.00 cash');
  });
  it('Send now sends it, and the close has the new amount', async () => {
    await change('B1');
    S.syncNow.mockImplementation(async () => {
      for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
      pg.db.sales[0].paidAmount = 450; pg.db.account_transactions[0].amount = 450; return 'now';
    });
    await press(CLOSE); await press(/Send now/);
    expect(text()).toContain('Expected Cash₹1,450');
    await press(LOCK);
    expect(saved()[0].p_closing).toBe(1450);
  });
  it.each([
    ['the received amount is left as it was', { p_paid_amount: null }],
  ])('%s: named, no line about cash', async (_, more) => {
    await change('B1', more); await press(CLOSE);
    expect(text()).toContain('1 change to a bill is waiting');
    expect(text()).not.toContain('Do not count');
  });
  const SEND = 'Press Send now before you count the cash.';
  it.each([
    ['less cash than before', { p_paid_amount: 100 }],
    ['to UPI', { p_payment_method: 'UPI' }],
    ['to another day', { p_date: '2020-01-01' }],
  ])('%s: no amount, press Send now first', async (_, more) => {
    await change('B1', more); await bill('B2'); await press(CLOSE);
    expect(text()).toContain(SEND);
    expect(text()).not.toContain('Do not count');
    await press(/Close anyway/);
    expect(text()).toContain('Cancel and press Send now before you count the cash.');
  });
  it('a bill of another day moved to this one: press Send now first', async () => {
    await change('B9'); await press(CLOSE);
    expect(text()).toContain(SEND);
  });
  it('the same with a UPI bill: nothing about cash', async () => {
    await change('B9', { p_payment_method: 'UPI' }); await press(CLOSE);
    expect(text()).toContain('1 change to a bill is waiting');
    expect(text()).not.toContain('count');
  });
  it('less cash, refused by the server: Send now would not help, so it is not said', async () => {
    await change('B1', { p_paid_amount: 100 }); await refuse('B1'); await press(CLOSE);
    expect(text()).toContain('1 change to a bill was refused');
    expect(text()).not.toContain('before you count');
  });
  it('of a bill of another day: not asked', async () => {
    await change('B9', { p_date: '2020-01-01' }); await press(CLOSE);
    expect(button(LOCK)).toBeTruthy();
  });
});

describe('money collected that is still here', () => {
  const NEXT = "Add it to the next day's opening.";
  const collect = (id, more) => outbox.enqueue({ table: 'settle_client_payment', type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_client_id: 'c1', p_amount: 200, p_method: 'CASH', p_date: today, p_bills: ['OLD'], ...more } });
  const walkIn = (bill_, more) => outbox.enqueue({ table: 'settle_sale_payment', type: 'rpc', payload: { p_sale_id: bill_, p_op_id: `op-${bill_}`, p_tenant_id: 't1', p_amount: 200, p_method: 'CASH', p_date: today, ...more } });
  const fail = async (table) => { for (const op of await outbox.allOps()) if (op.table === table) await outbox.bumpAttempts(op.opId, { status: 'FAILED' }); };

  it('a cash collection: named with its amount, its cash not to be counted, here and where it is counted', async () => {
    await collect('P1'); await press(CLOSE);
    for (const w of ['1 collection has not reached the server', '1 collection waiting₹200.00', 'this collection is left out.', 'What is waiting goes by itself', `Do not count the ₹200.00 cash of the collection left out. ${NEXT}`]) expect(text()).toContain(w);
    expect(text()).not.toContain('taken)');
    await press(/Close anyway/);
    expect(text()).toContain('Do not count the ₹200.00 cash');
  });
  it('with bills: one title, one amount', async () => {
    await bill('B1'); await bill('B2'); await collect('P1'); await press(CLOSE);
    for (const w of ['2 bills and 1 collection have not reached the server', 'these bills and this collection are left out.', `Do not count the ₹800.00 cash of what is left out. ${NEXT}`]) expect(text()).toContain(w);
  });
  it('all three kinds: the title stays short', async () => {
    await arrive('B1'); await reload(); await change('B1'); await bill('B2'); await collect('P1'); await press(CLOSE);
    expect(text()).toContain('1 bill, 1 change and 1 collection have not reached the server');
  });
  it.each(['UPI', 'BANK', 'CHEQUE'])('%s: named, no line about cash', async (p_method) => {
    await collect('P1', { p_method }); await press(CLOSE);
    expect(text()).toContain('1 collection waiting₹200.00');
    expect(text()).not.toContain('count');
  });
  it('refused: retried first, or in the next opening', async () => {
    await collect('P1'); await fail('settle_client_payment'); await press(CLOSE);
    for (const w of ['1 collection refused₹200.00', `Retry what was refused before you close. If you close now, do not count the ₹200.00 cash of the collection left out. ${NEXT} What was refused is sent again by itself.`, 'To see why a collection was refused']) expect(text()).toContain(w);
    expect(text()).not.toMatch(/enter it|do not retry/);
  });
  it('on a bill the server refused: the server will refuse it too', async () => {
    await bill('B1'); await refuse('B1'); await collect('P1', { p_bills: ['B1'] }); await press(CLOSE);
    expect(text()).toContain('1 collection refused');
    expect(text()).toContain(NEXT);
  });
  it.each([
    ['another day', () => collect('P1', { p_date: '2020-01-01' })],
    ['another shop', () => collect('P1', { p_tenant_id: 't2' })],
    ['taken back before it was sent', async () => { await collect('P1'); await outbox.enqueue({ table: 'delete_client_payment', type: 'rpc', payload: { p_tenant_id: 't1', p_payment_id: 'P1' } }); }],
    ['its answer was lost and the server has it', async () => { pg.db.client_payments.push({ id: 'P1', tenant_id: 't1', client_id: 'c1', amount: 200, payment_method: 'CASH', date: today, created_at: `${today}T06:00:00Z`, deleted_at: null }); await reload(); await collect('P1'); }],
  ])('%s: not asked', async (_, put) => {
    await put(); await press(CLOSE);
    expect(button(LOCK)).toBeTruthy();
  });
  it('Send now: the close has it', async () => {
    await collect('P1');
    S.syncNow.mockImplementation(async () => {
      for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
      pg.db.client_payments.push({ id: 'P1', tenant_id: 't1', client_id: 'c1', amount: 200, payment_method: 'CASH', date: today, created_at: `${today}T06:00:00Z`, deleted_at: null }); return 'now';
    });
    await press(CLOSE); await press(/Send now/); await press(LOCK);
    expect(saved()[0].p_closing).toBe(1200);
  });
  it('one more is made while the cash is being counted: asked first', async () => {
    await press(CLOSE); await type('Count cash in drawer', '1200'); await collect('P1'); await press(LOCK);
    expect(saved()).toHaveLength(0);
    expect(text()).toContain('1 collection has not reached the server');
  });

  describe('on a bill of no client', () => {
    it('a cash bill of the day: its cash is not to be counted', async () => {
      await arrive('B1'); await reload(); await walkIn('B1'); await press(CLOSE);
      expect(text()).toContain('Do not count the ₹200.00 cash of the collection left out.');
    });
    describe('with a change to the same bill, which can have the same money in it', () => {
      const SEND = 'Press Send now before you count the cash.';
      it.each([
        ['a bill the server has', async () => { await arrive('B1'); await reload(); }],
        ['a bill that waits too', () => bill('B1')],
      ])('%s: no amount, press Send now first', async (_, put) => {
        await put(); await walkIn('B1'); await change('B1', { p_paid_amount: 500 }); await press(CLOSE);
        expect(text()).toContain(SEND);
        expect(text()).not.toContain('not count');
      });
      it('one of them refused: the same, the other waits', async () => {
        await arrive('B1'); await reload(); await walkIn('B1'); await change('B1', { p_paid_amount: 500 }); await fail('settle_sale_payment'); await press(CLOSE);
        expect(text()).toContain(SEND);
      });
      it('both refused: Send now would not help; the money is named once', async () => {
        await arrive('B1'); await reload(); await walkIn('B1'); await change('B1', { p_paid_amount: 500 }); await fail('settle_sale_payment'); await fail('edit_sale'); await press(CLOSE);
        expect(text()).toContain('do not count the ₹200.00 cash of what is left out.');
      });
      it('the change leaves the received amount: the collection is named', async () => {
        await arrive('B1'); await reload(); await walkIn('B1'); await change('B1', { p_paid_amount: null }); await press(CLOSE);
        expect(text()).toContain('Do not count the ₹200.00 cash of what is left out.');
      });
      it('a change to another bill: both are named', async () => {
        await arrive('B1'); await arrive('B2'); await reload(); await walkIn('B1'); await change('B2'); await press(CLOSE);
        expect(text()).toContain('Do not count the ₹350.00 cash of what is left out.');
      });
    });
    it('an older bill, known from the copy in this browser', async () => {
      const { putRecords } = await import('../lib/offline/cache');
      await putRecords('sales', [{ id: 'OLD', tenant_id: 't1', paymentMethod: 'UPI', date: '2020-01-01' }]);
      await walkIn('OLD'); await press(CLOSE);
      expect(text()).toContain('Do not count the ₹200.00 cash of the collection left out.');
    });
    it('a credit bill: the server posts no cash for it, so it is counted', async () => {
      await bill('B1', { p_payment_method: 'CREDIT', p_paid_amount: 0 }); await walkIn('B1'); await press(CLOSE);
      expect(text()).toContain('1 collection waiting');
      expect(text()).not.toContain('Do not count');
    });
    it('its bill is not known here: press Send now first', async () => {
      await walkIn('OLD'); await press(CLOSE);
      expect(text()).toContain('Press Send now before you count the cash.');
    });
    it('a receipt of the same amount is already on the bill, so it may be there: press Send now first', async () => {
      await arrive('B1');
      pg.db.account_transactions.push({ ...pg.db.account_transactions[0], id: 'tx-2', amount: 200, note: 'Collection on sale' });
      await reload(); await walkIn('B1'); await press(CLOSE);
      expect(text()).toContain('Press Send now before you count the cash.');
    });
  });
});

/** The day before was not closed, the one before it was: 1000 in the drawer then. */
describe('a day before that nobody closed', () => {
  const back = (n) => { const d = new Date(`${today}T00:00:00Z`); d.setUTCDate(d.getUTCDate() - n); return d.toISOString().slice(0, 10); };
  const gapDay = back(1);
  const D0 = { id: 'D0', tenant_id: 't1', location_id: ALL, date: back(2), deleted_at: null, closing_balance: 1000, is_closed: true };
  const purchase = (more) => outbox.enqueue({ table: 'process_purchase', type: 'rpc', payload: { p_id: 'P1', p_tenant_id: 't1', p_total_amount: 100, p_payment_type: 'CASH', p_date: gapDay, ...more } });
  const drop = async () => {
    await outbox.clearOps();
    pg.db.account_transactions.push({ id: 'tx-P1', tenant_id: 't1', ref_type: 'PURCHASE', ref_id: 'P1', direction: 'OUT', amount: 100, mode: 'CASH', date: gapDay });
  };
  const USE = /^\s*Use the/;
  const fresh = async () => { pg.db.day_book = [D0]; await reload(); await settle(); };

  describe('its opening', () => {
    it('closed the day before: no days between, so nothing is read or asked for them', async () => {
      const reads = async (n) => {
        pg.db.day_book = [{ ...D0, date: back(n) }]; await reload(); pg.requests.length = 0; await reload();
        expect(button(USE).textContent).toContain('1,000');
        return pg.requests.filter((r) => r.method === 'GET' && r.table !== 'day_book').length;
      };
      await outbox.enqueue({ table: 'expenses', type: 'delete', payload: { id: 'E1' } });
      expect(await reads(1)).toBe(10);
      expect(S.syncNow).not.toHaveBeenCalled();
      await outbox.clearOps();
      expect(await reads(2)).toBe(20);
    });
    it('nothing waits: offered as before, nothing sent', async () => {
      await fresh();
      expect(button(USE).textContent).toContain('1,000');
      expect(props(button(USE)).disabled).toBe(false);
      expect(S.syncNow).not.toHaveBeenCalled();
    });
    it('a purchase waits: sent first, and the opening has it', async () => {
      await purchase(); S.syncNow.mockImplementation(drop);
      await fresh();
      expect(S.syncNow).toHaveBeenCalledTimes(1);
      expect(button(USE).textContent).toContain('900');
    });
    it('it cannot be sent: nothing offered, the reason said, and Try again sends it', async () => {
      await purchase(); await bill('B1', { p_date: gapDay });
      await fresh();
      expect(button(USE)).toBeUndefined();
      expect(text()).toContain('not on the server yet: 1 purchase and 1 bill.');
      expect(S.syncNow).toHaveBeenCalledTimes(1);
      S.syncNow.mockImplementation(drop);
      await press(/^Try again$/); await settle();
      expect(button(USE).textContent).toContain('900');
    });
    it('it goes by itself: offered with it', async () => {
      await purchase(); S.counts = { pendingCount: 1, failedCount: 0 };
      await fresh();
      expect(button(USE)).toBeUndefined();
      await drop(); S.counts = { pendingCount: 0, failedCount: 0 };
      await render(); await settle(); await settle();
      expect(button(USE).textContent).toContain('900');
    });
    it.each([
      ['of the closed day', () => purchase({ p_date: back(2) })],
      ['of the day itself', () => purchase({ p_date: today })],
      ['of another shop', () => purchase({ p_tenant_id: 't2' })],
      ['a new client', () => outbox.enqueue({ table: 'clients', type: 'insert', payload: { id: 'C9', tenant_id: 't1' } })],
      ['refused', async () => { await purchase(); await refuse('P1'); }],
    ])('%s: does not hold it', async (_, put) => {
      await put(); await fresh();
      expect(button(USE).textContent).toContain('1,000');
      expect(S.syncNow).not.toHaveBeenCalled();
    });
  });

  describe('an entry of it the server refused is named where the cash is counted', () => {
    const openedWith = async (opening) => {
      pg.db.day_book = [{ id: 'D1', tenant_id: 't1', location_id: ALL, date: today, deleted_at: null, opening_balance: opening, is_closed: false }, D0];
      await reload(); await press(CLOSE);
    };
    const refusedBill = async () => { await bill('B1', { p_date: gapDay, p_paid_amount: 500 }); await refuse('B1'); };
    it('the opening is the cash carried: put its cash in the opening first', async () => {
      await refusedBill(); await openedWith(1000);
      expect(text()).toMatch(/The server refused 1 bill of ₹500\.00 \(.+\), of a day nobody closed\. Its cash is not in this day's opening\. Press Cancel, add ₹500\.00 to the opening and save it, then close\. It goes to its own day when sent again\./);
      await press(LOCK);
      expect(saved()[0].p_closing).toBe(1000);
    });
    it('the opening has it: the drawer is counted as it is', async () => {
      await refusedBill(); await openedWith(1500);
      expect(text()).toContain("Its cash is in this day's opening already: count the drawer as it is.");
    });
    it('a server that adds it later: not in the opening, not in the count', async () => {
      S.late = null; await refusedBill(); await openedWith(1000);
      expect(text()).toContain("Its cash is not in this day's opening. Do not count the ₹500.00 cash: once sent again, it is added to the next day by itself.");
      expect(text()).not.toContain('to the opening');
    });
    it('any other opening: only the person knows', async () => {
      await refusedBill(); await openedWith(1200);
      expect(text()).toContain("If this day's opening was counted in the drawer, count it now as it is. If not, press Cancel, add ₹500.00 to the opening");
    });
    it('changed before it was sent, both refused: the last change', async () => {
      await bill('B1', { p_date: gapDay }); await change('B1', { p_date: gapDay }); await refuse('B1'); await openedWith(1000);
      expect(text()).toContain('add ₹450.00 to the opening');
    });
    it('changed to the day that is closed now: named as that day\'s, not as one nobody closed', async () => {
      await bill('B1', { p_date: gapDay }); await change('B1'); await refuse('B1'); await openedWith(1000);
      expect(text()).toContain('do not count the ₹450.00 cash taken on the bill left out.');
      expect(text()).not.toContain('The server refused');
    });
    it('paid out as well: one amount', async () => {
      await refusedBill(); await purchase(); await refuse('P1'); await openedWith(1000);
      expect(text()).toMatch(/refused 1 bill of ₹500\.00 \(.+\) and 1 purchase of ₹100\.00 \(.+\), of a day nobody closed\. Their cash is not/);
      expect(text()).toContain('add ₹400.00 to the opening');
    });
    it('paid by UPI: named, nothing about cash', async () => {
      await bill('B1', { p_date: gapDay, p_payment_method: 'UPI' }); await refuse('B1'); await openedWith(1000);
      expect(text()).toMatch(/of a day nobody closed\./);
      expect(text()).not.toContain("day's opening");
    });
    it('of the closed day: not named', async () => {
      await bill('B1', { p_date: back(2) }); await refuse('B1'); await openedWith(1000);
      expect(button(LOCK)).toBeTruthy();
      expect(text()).not.toContain('The server refused');
    });
    it('refused while the cash is being counted: shown before anything is saved', async () => {
      await openedWith(1000); await refusedBill(); await press(LOCK);
      expect(saved()).toHaveLength(0);
      expect(text()).toContain('The server refused 1 bill');
      await press(LOCK);
      expect(saved()).toHaveLength(1);
    });
  });
});
