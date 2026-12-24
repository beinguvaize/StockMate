import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { todayISOInAppTZ } from '../lib/utils';

/**
 * Opening, count and close go through save_day_book (20270269), with the page
 * and its hook as they are. The stand-in server follows the function's rule: a
 * closed day is refused, one request id is written once.
 */
const server = vi.hoisted(() => ({ client: null }));
vi.mock('../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
vi.mock('../lib/offline/hookAdapter', () => ({ fetchWithCache: async (_, run) => ({ ...(await run()), error: null }) }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => said.push(m) }) }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ inventoryLocations: [] }) }));
vi.mock('../components/daybook/BankReconciliation', () => ({ default: () => null }));
globalThis.React = React;

const ALL = '00000000-0000-0000-0000-000000000000';
const CLOSED = 'This day is already closed. Nothing was changed.';
const today = todayISOInAppTZ();
const said = [];
let dom; let root; let act; let pg; let posted; let answer;

const saveDayBook = (p, db) => {
  if (posted.has(p.p_op_id)) return { duplicate: true, day: db.day_book[0], difference_posted: posted.get(p.p_op_id) };
  const day = db.day_book[0];
  if (p.p_opening != null) day.opening_balance = p.p_opening;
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

beforeEach(async () => {
  said.length = 0; posted = new Map(); answer = null;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  pg = fakePostgrest({
    day_book: [{ id: 'D1', tenant_id: 't1', location_id: ALL, date: today, deleted_at: null, opening_balance: 100, is_closed: false }],
    sales: [], expenses: [], purchases: [], client_payments: [], supplier_payments: [], account_transactions: [],
  }, { rpc: { save_day_book: saveDayBook } });
  const { createClient } = await import('@supabase/supabase-js');
  // Refuses a closed day as PostgREST answers a raised error; `answer` changes the reply after the write.
  const fetch = async (url, init) => {
    if (!String(url).includes('/rpc/save_day_book')) return pg.fetch(url, init);
    if (pg.db.day_book[0].is_closed && !posted.has(JSON.parse(init.body).p_op_id)) {
      return new Response(JSON.stringify({ code: 'P0001', message: CLOSED, hint: 'DAY_CLOSED', details: null }), { status: 400 });
    }
    const res = await pg.fetch(url, init);
    return answer ? answer() : res;
  };
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch } });
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: DayBook } = await import('./DayBook.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><DayBook /></MemoryRouter>); });
  await settle(60);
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
    expect(said).toEqual([`Close failed: ${CLOSED}`]);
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
    expect(said.at(-1)).toBe(`Close failed: ${CLOSED}`);
    expect([...posted.values()]).toEqual([-10]);
    expect(text()).toContain('Day Closed');
  });
});
