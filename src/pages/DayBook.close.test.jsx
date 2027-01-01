import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { todayISOInAppTZ } from '../lib/utils';

/**
 * Opening, count and close go through save_day_book (20270269), with the page
 * and its hook as they are. The stand-in server follows the function's rule: a
 * closed day is refused, one request id is written once, a close from an old
 * page is refused, and a close with no count uses the saved one.
 */
const server = vi.hoisted(() => ({ client: null }));
vi.mock('../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
// `slowRows`: as the saved copy does after 3 seconds, answer with an error while the server's own answer is still out.
vi.mock('../lib/offline/hookAdapter', () => ({ fetchWithCache: async (table, run) => {
  if (table !== server.slowRows) return { ...(await run()), error: null };
  run();
  return { data: [], error: new Error('slow') };
} }));
let reread;
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: (f) => { reread = f; } }));
vi.mock('../hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => said.push(m) }) }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ inventoryLocations: [] }) }));
vi.mock('../components/daybook/BankReconciliation', () => ({ default: () => null }));
globalThis.React = React;

const ALL = '00000000-0000-0000-0000-000000000000';
const CLOSED = 'This day is already closed. Nothing was changed.';
const OLD_OPENING = 'The opening balance changed since this page read it, so the day was not closed. Check the figures and close again.';
const OLD_ENTRIES = 'A bill, a payment, an expense or a cash count was saved while you were closing, so the day was not closed. Check the figures and press Close again.';
const OLD_PAGE = 'The day changed since this page read it, so nothing was saved. Check the figures and save again.';
const today = todayISOInAppTZ();
const said = [];
let dom; let root; let act; let pg; let posted; let answer; let stampHolds; let saveHolds;

const asked = (p, db) => db.day_book.find((d) => d.date === p.p_date);
// Also the day's own opening and count, so saving one makes the page's last answer old.
const stamp = (_, db) => JSON.stringify([db.day_book[0]?.opening_balance ?? 'none', db.day_book[0]?.physical_cash ?? null, db.sales, db.expenses, db.account_transactions]);
const refusal = (p, db) => {
  const day = asked(p, db) || {};
  if (posted.has(p.p_op_id)) return null;
  if (day.is_closed) return ['DAY_CLOSED', CLOSED];
  // 20270316: an opening, and a count that makes the day's row, when they say what was read.
  if (p.p_action !== 'CLOSE') return p.p_seen && (p.p_action === 'OPENING' || !day.id) && p.p_seen !== stamp(p, db) ? ['DAY_CHANGED', OLD_PAGE] : null;
  if (day.id && p.p_opening !== day.opening_balance) return ['OPENING_CHANGED', OLD_OPENING];
  return p.p_seen === stamp(p, db) ? null : ['DAY_CHANGED', OLD_ENTRIES];
};
const saveDayBook = (sent, db) => {
  const p = { ...sent };
  if (!asked(p, db)) db.day_book.push({ id: 'D1', tenant_id: 't1', date: p.p_date, location_id: ALL, is_closed: false, deleted_at: null, opening_balance: p.p_opening });
  if (posted.has(p.p_op_id)) return { duplicate: true, day: asked(p, db), difference_posted: posted.get(p.p_op_id) };
  const day = asked(p, db);
  if (p.p_opening != null) day.opening_balance = p.p_opening;
  if (p.p_action === 'CLOSE' && p.p_physical == null) p.p_physical = p.p_count_cleared ? null : day.physical_cash ?? null;
  if (p.p_action === 'CLOSE' && p.p_physical == null) Object.assign(day, { physical_cash: null, variance: null });
  if (p.p_physical != null) Object.assign(day, { physical_cash: p.p_physical, variance: p.p_physical - p.p_closing });
  if (p.p_action === 'CLOSE') Object.assign(day, { is_closed: true, closing_balance: p.p_closing });
  posted.set(p.p_op_id, p.p_action === 'CLOSE' ? day.variance : null);
  return { duplicate: false, day, difference_posted: posted.get(p.p_op_id) };
};
const all = (el, test, out = []) => {
  if (el.nodeType === 1 && test(el)) out.push(el);
  for (const c of el.childNodes) all(c, test, out);
  return out;
};
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const text = () => document.body.textContent;
const button = (words) => all(document.body, (e) => e.nodeName?.toLowerCase() === 'button' && words.test(e.textContent || '')).at(-1);
const settle = (ms = 30) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const press = async (words) => { await act(async () => { props(button(words)).onClick({}); }); await settle(); };
const calls = () => pg.requests.filter((r) => r.table === 'rpc/save_day_book').map((r) => r.body);
const close = async (count) => {
  if (!button(/Confirm & Lock Day/)) await press(/^Close Day|Close & Lock|Lock Day/);
  if (count != null) await act(async () => { props(all(document.body, (e) => props(e)?.placeholder === 'Count cash in drawer')[0]).onChange({ target: { value: count } }); });
  await press(/Confirm & Lock Day/);
};

const open = async () => {
  const { createRoot } = await import('react-dom/client');
  const { default: DayBook } = await import('./DayBook.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><DayBook /></MemoryRouter>); });
  await settle(60);
};
const reopen = async () => { await act(async () => { root.unmount(); }); await open(); };

beforeEach(async () => {
  said.length = 0; posted = new Map(); answer = null; stampHolds = []; saveHolds = []; server.slowRows = null; server.failRows = false;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  pg = fakePostgrest({
    day_book: [{ id: 'D1', tenant_id: 't1', location_id: ALL, date: today, deleted_at: null, opening_balance: 100, is_closed: false }],
    sales: [], expenses: [], purchases: [], client_payments: [], supplier_payments: [], account_transactions: [],
  }, { rpc: { save_day_book: saveDayBook, day_book_stamp: stamp } });
  const { createClient } = await import('@supabase/supabase-js');
  // Refuses as PostgREST answers a raised error; `answer` changes the reply after the write.
  const fetch = async (url, init) => {
    // A stamp is taken as asked and its answer held back, as a slow one is.
    if (String(url).includes('/rpc/day_book_stamp')) {
      const res = await pg.fetch(url, init);
      await stampHolds.shift();
      return res;
    }
    if (server.failRows && String(url).includes('/rest/v1/sales')) return new Response(JSON.stringify({ message: 'down' }), { status: 500 });
    if (!String(url).includes('/rpc/save_day_book')) return pg.fetch(url, init);
    const no = refusal(JSON.parse(init.body), pg.db);
    if (no) return new Response(JSON.stringify({ code: 'P0001', message: no[1], hint: no[0], details: null }), { status: 400 });
    const res = await pg.fetch(url, init);
    await saveHolds.shift();
    return answer ? answer() : res;
  };
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch } });
  ({ act } = await import('react'));
  await open();
});
afterEach(async () => {
  // No plain write of the day, and no posting of its own: the server does both.
  expect(pg.requests.filter((r) => r.method !== 'GET' && !r.table.startsWith('rpc/'))).toEqual([]);
  await act(async () => { root.unmount(); }); dom.cleanup(); vi.restoreAllMocks();
});

describe('closing the day', () => {
  it('sends the figures once, and the page shows the day closed', async () => {
    await close('90');
    expect(calls()).toHaveLength(1);
    expect(calls()[0]).toMatchObject({ p_tenant_id: 't1', p_action: 'CLOSE', p_date: today, p_location_id: ALL, p_opening: 100, p_closing: 100, p_physical: 90, p_total_sales: 0, p_total_expenses: 0 });
    expect(calls()[0].p_op_id).toBeTruthy();
    expect(text()).toContain('Day Closed');
    expect(said).toEqual(['Day closed & locked']);
  });

  it('closed meanwhile on another device: refused, and shown as closed', async () => {
    pg.db.day_book[0].is_closed = true;
    await close('90');
    expect(said).toEqual(['Close failed: This day is already closed, without a count. The count you entered, ₹90.00, was not used.']);
    expect(text()).toContain('Day Closed');
    expect(posted.size).toBe(0);
  });

  it('the answer is lost: it says so, and pressing again is the same request', async () => {
    answer = () => { throw new TypeError('Failed to fetch'); };
    await close('90');
    expect(said[0]).toContain("Couldn't confirm the close");
    answer = null;
    await close('90');
    expect(calls().map((c) => c.p_op_id)).toEqual([calls()[0].p_op_id, calls()[0].p_op_id]);
    expect(posted.size).toBe(1);
    expect(said.at(-1)).toBe('Day closed & locked');
  });

  it('the answer is lost and another count is pressed: the first close stands, posted once', async () => {
    answer = () => { throw new TypeError('Failed to fetch'); };
    await close('90');
    answer = null;
    await close('95');
    expect(said.at(-1)).toBe('Close failed: This day is already closed, with a count of ₹90.00. The count you entered, ₹95.00, was not used.');
    expect([...posted.values()]).toEqual([-10]);
    expect(text()).toContain('Day Closed');
  });
});

const type = (placeholder, value) => act(async () => { props(all(document.body, (e) => props(e)?.placeholder === placeholder)[0]).onChange({ target: { value } }); });
const field = (placeholder) => props(all(document.body, (e) => props(e)?.placeholder === placeholder)[0]).value;
const FIELD = 'Enter physical cash count';
const day = () => pg.db.day_book[0];

describe('closing from an old page', () => {
  it('the opening was changed on another device: refused, read again, and the next close uses it', async () => {
    day().opening_balance = 555;
    await close('555');
    expect(said).toEqual([`Close failed: ${OLD_OPENING}`]);
    expect(text()).toContain(OLD_OPENING);
    expect([day().is_closed, posted.size]).toEqual([false, 0]);
    await close('555');
    expect(calls().at(-1)).toMatchObject({ p_opening: 555, p_closing: 555, p_physical: 555 });
    expect([...posted.values()]).toEqual([0]);
  });

  it('cash was spent on another device: refused, read again, and the next close counts it', async () => {
    pg.db.expenses.push({ id: 'E1', tenant_id: 't1', date: today, amount: 30, payment_method: 'CASH', location_id: ALL, deleted_at: null });
    await close('70');
    expect(said).toEqual([`Close failed: ${OLD_ENTRIES}`]);
    expect([day().is_closed, posted.size]).toEqual([false, 0]);
    await close('70');
    expect(calls().at(-1)).toMatchObject({ p_closing: 70, p_physical: 70 });
    expect([...posted.values()]).toEqual([0]);
  });
});

describe('a shop still billing while it closes', () => {
  it('each bill that lands is refused once, and the press after it closes with that bill in', async () => {
    for (const n of [1, 2]) {
      pg.db.expenses.push({ id: `B${n}`, tenant_id: 't1', date: today, amount: 10, payment_method: 'CASH', location_id: ALL, deleted_at: null });
      await close('80');
      expect([said.at(-1), day().is_closed]).toEqual([`Close failed: ${OLD_ENTRIES}`, false]);
    }
    await close('80');   // nobody pressed anything else: the page read the day by itself
    expect(calls().at(-1)).toMatchObject({ p_closing: 80, p_physical: 80 });
    expect([day().is_closed, ...posted.values()]).toEqual([true, 0]);
  });
});

describe('a day nobody opened', () => {
  it('its own count makes the row; the page reads the day again, so its own close goes through', async () => {
    pg.db.day_book.length = 0;
    await reopen();
    await type(FIELD, '5'); await press(/Save Count/); posted.clear();
    await close();
    expect(calls().at(-1)).toMatchObject({ p_action: 'CLOSE', p_opening: 0, p_physical: 5 });
    expect([day().is_closed, ...posted.values()]).toEqual([true, 5]);
  });
});

describe('an opening and a first count say what the page read', () => {
  const openingField = 'Enter opening amount';
  it('an opening saved twice in a row, each with the day as read by then', async () => {
    for (const amount of ['120', '130']) { await type(openingField, amount); await press(/Save Opening Balance/); await settle(60); }
    expect(calls().map((c) => [c.p_action, c.p_opening, JSON.parse(c.p_seen)[0]])).toEqual([['OPENING', 120, 100], ['OPENING', 130, 120]]);
    expect(day().opening_balance).toBe(130);
  });
  it('the day changed since: refused and said, the amount stays, and the next press saves it', async () => {
    await type(openingField, '120');
    pg.db.sales.push({ id: 'B1', tenant_id: 't1', date: today, totalAmount: 50, paidAmount: 0, paymentMethod: 'CREDIT', deleted_at: null });
    await press(/Save Opening Balance/); await settle(60);
    expect([day().opening_balance, said.at(-1)]).toEqual([100, `Could not save opening balance: ${OLD_PAGE}`]);
    await press(/Save Opening Balance/);
    expect(day().opening_balance).toBe(120);
  });
  it('the last count used from an old page: refused in the same words as a typed opening', async () => {
    pg.db.day_book.splice(0, 1, { id: 'D0', tenant_id: 't1', location_id: ALL, date: '2020-01-02', deleted_at: null, opening_balance: 900, closing_balance: 1000, physical_cash: 1000, is_closed: true });
    await reopen();
    pg.db.sales.push({ id: 'B1', tenant_id: 't1', date: today, totalAmount: 50, paidAmount: 0, paymentMethod: 'CREDIT', deleted_at: null });
    await press(/Use the last count/); await settle(60);
    expect(said.at(-1)).toBe(`Could not save opening balance: ${OLD_PAGE}`);
    await press(/Use the last count/);
    expect(calls().map((c) => c.p_opening)).toEqual([1000]); // the stand-in keeps no refused one
    expect(pg.db.day_book.find((d) => d.date === today).opening_balance).toBe(1000);
  });
  it('the count that makes the day\'s row sends it, a later one does not', async () => {
    pg.db.day_book.length = 0; await reopen();
    await type(FIELD, '5'); await press(/Save Count/); await settle(60);
    await type(FIELD, '6'); await press(/Save Count/);
    expect(calls().map((c) => [c.p_action, 'p_seen' in c])).toEqual([['COUNT', true], ['COUNT', false]]);
  });
  it('the server did not say what the day holds: saved as before, without it', async () => {
    stampHolds.push(Promise.reject(new Error('down'))); stampHolds[0].catch(() => {});
    await reopen();
    await type(openingField, '120'); await press(/Save Opening Balance/);
    expect('p_seen' in calls()[0]).toBe(false);
    expect(day().opening_balance).toBe(120);
  });
});

describe('a saved count and the close', () => {
  const saveCount = async () => { await type(FIELD, '90'); await press(/Save Count/); posted.clear(); };

  it('is sent with the close', async () => {
    await saveCount();
    await close();
    expect(calls().at(-1)).toMatchObject({ p_action: 'CLOSE', p_physical: 90, p_count_cleared: false });
    expect([...posted.values()]).toEqual([-10]);
  });

  it('taken out in the dialog, it is sent as cleared, and nothing is posted', async () => {
    await saveCount();
    await close('');
    expect(calls().at(-1)).toMatchObject({ p_physical: null, p_count_cleared: true });
    expect([day().physical_cash, ...posted.values()]).toEqual([null, null]);
  });

  it('taken out on the page, too', async () => {
    await saveCount();
    await type(FIELD, '');
    await close();
    expect(calls().at(-1)).toMatchObject({ p_physical: null, p_count_cleared: true });
  });

  it('saved on another device and not seen here: refused and shown, and the next close uses it', async () => {
    Object.assign(day(), { physical_cash: 90, variance: -10 });
    await close();
    expect(said).toEqual([`Close failed: ${OLD_ENTRIES}`]);
    expect([day().is_closed, field(FIELD)]).toEqual([false, '90']);
    await close();
    expect(calls().at(-1)).toMatchObject({ p_physical: 90, p_count_cleared: false });
    expect([...posted.values()]).toEqual([-10]);
  });

  it('changed on another device: the older one on this page does not win', async () => {
    await saveCount();
    Object.assign(day(), { physical_cash: 80, variance: -20 });
    await close();
    expect([day().is_closed, day().physical_cash, field(FIELD), posted.size]).toEqual([false, 80, '80', 0]);
    await close();
    expect([...posted.values()]).toEqual([-20]);
  });

  it('saved on another device, it fills the field once the day is read again, but never over typing', async () => {
    Object.assign(day(), { physical_cash: 90, variance: -10, opening_balance: 101 });
    await close();   // refused for the opening: the page reads the day
    expect(field(FIELD)).toBe('90');
    await type(FIELD, '95');
    Object.assign(day(), { physical_cash: 80, opening_balance: 102 });
    await close();
    expect(field(FIELD)).toBe('95');
  });
});

describe('a close waits for the page\'s own save', () => {
  const closeButton = () => props(button(/Lock Day/));
  const wait = (ms) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
  const click = (words) => act(async () => { props(button(words)).onClick({}); });
  // The stamp answers only when let go, as a slow one does.
  const slowStamp = () => {
    let release;
    stampHolds.push(new Promise((r) => { release = r; }));
    return () => release();
  };

  for (const [name, start] of [
    ['Save Count', async () => { await type(FIELD, '90'); await click(/Save Count/); }],
    ['Save Opening', async () => { await type('Enter opening amount', '120'); await click(/Save Opening Balance/); }],
  ]) {
    it(`${name}: Close is off until the day is read again, then closes on the first press`, async () => {
      const held = slowStamp();
      await start();
      await wait(30);
      expect(closeButton().disabled).toBe(true);
      await act(async () => { held(); });
      await settle(60);
      expect(closeButton().disabled).toBe(false);
      await close('90');
      expect(said.filter((m) => m.startsWith('Close failed'))).toEqual([]);
      expect(day().is_closed).toBe(true);
    });
  }

  it('an opening saved: Save Count waits too, its closing would be the one before', async () => {
    const held = slowStamp();
    await type(FIELD, '130');
    await type('Enter opening amount', '120'); await click(/Save Opening Balance/);
    await wait(30);
    expect(props(button(/Save Count/)).disabled).toBe(true);
    await click(/Save Count/);
    expect(calls().map((c) => c.p_action)).toEqual(['OPENING']);
    await act(async () => { held(); });
    await settle(60);
    await press(/Save Count/);
    expect(calls().at(-1)).toMatchObject({ p_action: 'COUNT', p_closing: 120, p_physical: 130 });
  });

  it('a focus or refresh read that takes over is waited for too', async () => {
    const first = slowStamp();
    await type(FIELD, '90');
    await click(/Save Count/);
    await wait(30);
    const second = slowStamp();
    await act(async () => { reread(); });
    await act(async () => { first(); });
    await settle(60);
    expect(closeButton().disabled).toBe(true);
    await act(async () => { second(); });
    await settle(60);
    expect(closeButton().disabled).toBe(false);
  });

  it('rows slower than the saved copy waits are waited for too', async () => {
    server.slowRows = 'sales';
    const release = pg.hold((r) => r.table === 'sales');
    await type(FIELD, '90');
    await click(/Save Count/);
    await wait(30);
    expect(closeButton().disabled).toBe(true);
    server.slowRows = null;
    await act(async () => { release(); });
    await settle(60);
    expect(closeButton().disabled).toBe(false);
    await close('90');
    expect(day().is_closed).toBe(true);
  });

  const LINE = 'Reading the day again. You can close it when this finishes.';
  const goTo = async (date) => {
    await act(async () => { props(all(document.body, (e) => props(e)?.['aria-label'] === 'Day')[0]).onChange({ target: { value: date } }); });
    await settle(60);
  };
  const writes = () => calls().map((c) => c.p_action);

  it('a long hold says why, and the line goes with the hold', async () => {
    const held = slowStamp();
    await type(FIELD, '90');
    await click(/Save Count/);
    await wait(1000);
    expect([closeButton().disabled, text().includes(LINE)]).toEqual([true, false]);
    await wait(2200);
    expect(text()).toContain(LINE);
    await act(async () => { held(); });
    await settle(60);
    expect([closeButton().disabled, text().includes(LINE)]).toEqual([false, false]);
  }, 15000);

  it('to another date and back reads the day afresh: Close is free while the old read is still out', async () => {
    const held = slowStamp();
    await type(FIELD, '90');
    await click(/Save Count/);
    await wait(30);
    await goTo('2000-01-01');
    await goTo(today);
    expect(closeButton().disabled).toBe(false);
    await close('90');
    expect(writes()).toEqual(['COUNT', 'CLOSE']);
    expect(said).toEqual(['Day closed & locked']);
    await act(async () => { held(); });
    await settle(60);
    expect(writes()).toEqual(['COUNT', 'CLOSE']);
  });

  it('a read started before the save was confirmed does not free it', async () => {
    let confirm;
    saveHolds.push(new Promise((r) => { confirm = r; }));
    await type(FIELD, '90');
    await click(/Save Count/);
    await wait(30);
    await goTo('2000-01-01');
    await goTo(today);   // read, and on screen, with the save still unanswered
    expect(closeButton().disabled).toBe(true);
    await goTo('2000-01-01');
    const early = slowStamp();
    await goTo(today);   // started before the answer, lands after it
    const own = slowStamp();
    await act(async () => { confirm(); });
    await act(async () => { early(); });
    await settle(60);
    // The save's own read has taken over from it, and the day is still being read.
    expect(button(/Lock Day/) ? closeButton().disabled : true).toBe(true);
    await act(async () => { own(); });
    await settle(60);
    expect(closeButton().disabled).toBe(false);
  });

  it('the re-read failed: a close does not go out with what the page saw before its save', async () => {
    server.failRows = true; server.slowRows = 'sales';   // the saved copy answers with the error
    await type(FIELD, '90');
    await click(/Save Count/);
    await settle(60);
    await close('90');
    expect(writes()).toEqual(['COUNT']);
    expect(said.at(-1)).toContain('This day could not be checked');
    server.failRows = false; server.slowRows = null;
    await settle(60);
    await close('90');
    await close('90');
    expect(day().is_closed).toBe(true);
    expect(said.filter((m) => m.includes('while you were closing'))).toEqual([]);
  });

  it('another date is not held, and coming back after the save closes', async () => {
    const held = slowStamp();
    await type(FIELD, '90');
    await click(/Save Count/);
    await wait(30);
    const dayField = () => props(all(document.body, (e) => props(e)?.['aria-label'] === 'Day')[0]);
    await act(async () => { dayField().onChange({ target: { value: '2000-01-01' } }); });
    await act(async () => { held(); });
    await settle(60);
    await act(async () => { dayField().onChange({ target: { value: today } }); });
    await settle(60);
    expect(closeButton().disabled).toBe(false);
    await close('90');
    expect(day().is_closed).toBe(true);
  });
});

describe('another device saved a count while one is typed here', () => {
  it('the refusal names the other count, and the typed one stays', async () => {
    await type(FIELD, '290');
    Object.assign(day(), { physical_cash: 285, variance: 185 });
    await close();
    expect(said).toEqual(['Close failed: Another device saved a count of ₹285.00, so the day was not closed. Check the figures and press Close again.']);
    expect([field(FIELD), day().is_closed]).toEqual(['290', false]);
  });
});

describe('the opening offered for a day nobody opened', () => {
  const book = (more) => ({ id: 'D0', tenant_id: 't1', location_id: ALL, date: '2020-01-02', deleted_at: null, opening_balance: 900, closing_balance: 1000, physical_cash: 1000, is_closed: true, ...more });
  const paid = (id, date, type, direction, amount, ref) => ({ id, tenant_id: 't1', date, direction, amount, mode: 'CASH', ref_type: type, ref_id: ref, note: null });

  it.each([
    ['a day since, never opened', []],
    ['a day since, opened and not closed', [book({ id: 'D9', date: '2020-01-03', opening_balance: 1000, closing_balance: 0, physical_cash: null, is_closed: false })]],
  ])('%s: the last count, plus what moved since', async (_, more) => {
    pg.db.day_book.splice(0, 1, book(), ...more);
    pg.db.account_transactions.push(paid('T1', '2020-01-03', 'SALE', 'IN', 540, 'S1'), paid('T2', '2020-01-03', 'PURCHASE', 'OUT', 40, 'P1'));
    pg.db.purchases.push({ id: 'P1', tenant_id: 't1', date: '2020-01-03', deleted_at: null, total_amount: 100, payment_type: 'CREDIT' });
    await reopen();
    expect(button(/Use the/).textContent.trim()).toBe('Use the cash carried forward (₹1,500.00)');
    expect(text()).toContain('from the count on Thu 2 Jan 2020, plus every day since.');
    await press(/Use the cash/);
    expect(calls()[0]).toMatchObject({ p_action: 'OPENING', p_date: today, p_opening: 1500 });
    expect(text()).not.toContain('Carried forward');
  });

  it('nothing moved since: the count, not the closing it differs from', async () => {
    pg.db.day_book.splice(0, 1, book({ physical_cash: 980 }));
    await reopen();
    expect(button(/Use the/).textContent.trim()).toBe('Use the last count (₹980.00)');
    expect(text()).not.toContain('plus every day since');
  });

  it('never closed: no button', async () => {
    pg.db.day_book.splice(0, 1, book({ is_closed: false }));
    await reopen();
    expect(button(/Use the/)).toBeUndefined();
  });
});

it('the part paid now on a credit purchase is in the closing sent', async () => {
  pg.db.purchases.push({ id: 'P1', tenant_id: 't1', date: today, deleted_at: null, total_amount: 100, payment_type: 'CREDIT', created_at: `${today}T06:00:00Z` });
  pg.db.account_transactions.push({ id: 'T1', tenant_id: 't1', date: today, direction: 'OUT', amount: 40, mode: 'CASH', ref_type: 'PURCHASE', ref_id: 'P1', note: null });
  await reopen();
  await close('60');
  expect(calls()[0]).toMatchObject({ p_opening: 100, p_closing: 60, p_physical: 60 });
});

describe('cash that moved the drawer outside the other lists', () => {
  const moved = (id, date, more) => ({ id, tenant_id: 't1', account_id: 'CASH1', date, direction: 'OUT', amount: 40, mode: null, ref_type: 'TRANSFER', ref_id: null, counter_account_id: 'BANK1', note: 'Transfer out', ...more });
  beforeEach(() => {
    pg.db.accounts = [
      { id: 'BANK1', tenant_id: 't1', name: 'Main bank', type: 'BANK', is_default: true, deleted_at: null, created_at: '2020-01-01T00:00:00Z' },
      { id: 'CASH1', tenant_id: 't1', name: 'Shop cash', type: 'CASH', is_default: false, deleted_at: null, created_at: '2020-01-01T00:00:00Z' },
    ];
  });

  it('cash put in the bank is in the closing sent, and named', async () => {
    pg.db.account_transactions.push(moved('T1', today), moved('T2', today, { account_id: 'BANK1', counter_account_id: 'CASH1', direction: 'IN' }));
    await reopen();
    expect(text()).toContain('Other cash out (1)');
    expect(text()).toContain('Transfer to Main bank');
    expect(text()).not.toContain('Other cash in');
    await close('60');
    expect(calls()[0]).toMatchObject({ p_opening: 100, p_closing: 60, p_physical: 60, p_total_expenses: 0 });
  });

  it('of a day since the last count, it is in the opening offered', async () => {
    pg.db.day_book.splice(0, 1, { id: 'D0', tenant_id: 't1', location_id: ALL, date: '2020-01-02', deleted_at: null, opening_balance: 900, closing_balance: 1000, physical_cash: 1000, is_closed: true });
    pg.db.account_transactions.push(moved('T1', '2020-01-03'), moved('T3', '2020-01-02'));
    await reopen();
    expect(button(/Use the/).textContent.trim()).toBe('Use the cash carried forward (₹960.00)');
  });
});
