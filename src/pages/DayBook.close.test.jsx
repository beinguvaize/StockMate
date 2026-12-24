/**
 * Closing a day when the server saves it and the answer is lost: the cash
 * difference is still posted, once. And a count writes only the count.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../test/miniDom';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { todayISOInAppTZ } from '../lib/utils';

const ui = vi.hoisted(() => ({ client: null, book: null, open: null, close: null, reread: null }));
vi.mock('../lib/supabase', () => ({
  supabase: { from: (...a) => ui.client.from(...a), rpc: (...a) => ui.client.rpc(...a) },
  // The cash book, with its primary key.
  restInsert: async (table, row) => {
    if (ui.book.some((r) => r.id === row.id)) return { error: Object.assign(new Error('duplicate key'), { code: '23505' }) };
    ui.book.push(row);
    return { error: null };
  },
}));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ inventoryLocations: [] }) }));
vi.mock('../components/daybook/CloseDayDialog', () => ({ default: (p) => { ui.close = p.onConfirm; return null; } }));
// Keeps the page's "Close & Lock Day" button, which opens the dialog.
vi.mock('../components/ui/button', async () => {
  const { useEffect } = await import('react');
  const Button = (p) => {
    useEffect(() => {
      if (p.size !== 'lg') return undefined;
      ui.open = p.onClick;
      return () => { ui.open = null; };
    });
    return null;
  };
  return { Button };
});
vi.mock('../components/invoices/WriteFailure', () => ({ default: (p) => { ui.reread = p.onReread; return null; } }));
vi.mock('../components/daybook/BankReconciliation', () => ({ default: () => null }));
vi.mock('../components/reports/DailyLedgerDetail', () => ({ default: () => null }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { MemoryRouter } = await import('react-router-dom');
const { default: DayBook } = await import('./DayBook.jsx');

const ALL = '00000000-0000-0000-0000-000000000000';
const today = todayISOInAppTZ();
let dom; let root; let pg; let fault; let writes;

const wait = () => act(async () => { for (let i = 0; i < 20; i += 1) await new Promise((r) => setTimeout(r, 5)); });
const answer = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
// The stand-in reads; day_book writes are done here.
const server = async (input, init) => {
  const url = new URL(String(input?.url || input));
  const method = init?.method || 'GET';
  if (!url.pathname.endsWith('/day_book') || method === 'GET') return pg.fetch(input, init);
  writes.push({ method, body: JSON.parse(init.body) });
  if (fault === 'not saved') { fault = null; return answer({ message: 'bad gateway' }, 502); }
  const body = JSON.parse(init.body);
  Object.assign(pg.db.day_book[0], body, method === 'PATCH' ? {} : { id: 'D1' });
  if (fault === 'answer lost') { fault = null; return answer({ message: 'bad gateway' }, 502); }
  return answer([{ id: 'D1' }], method === 'PATCH' ? 200 : 201);
};

beforeEach(async () => {
  dom = installMiniDom(); sessionStorage.clear(); fault = null; writes = []; ui.book = []; ui.open = null; ui.close = null; ui.reread = null;
  pg = fakePostgrest({
    day_book: [{ id: 'D1', tenant_id: 't1', location_id: ALL, date: today, deleted_at: null, opening_balance: 100, is_closed: false, closed_at: null }],
    accounts: [{ id: 'CASH1', tenant_id: 't1', type: 'CASH', is_default: true, deleted_at: null }],
    sales: [], expenses: [], purchases: [], client_payments: [], supplier_payments: [], account_transactions: [],
  }, {});
  ui.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: server } });
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><DayBook /></MemoryRouter>); });
  await wait();
});
afterEach(async () => { await act(async () => { root.unmount(); }); });

// Press Close, then confirm with a count; nothing to press once the day shows closed.
const press = async (count = 90) => {
  ui.close = null;
  if (ui.open) await act(async () => { ui.open(); });
  if (ui.close) await act(async () => { await ui.close(count, ''); });
  await wait();
};
const rows = () => ui.book.map((r) => [r.direction, r.amount, r.ref_type]);
const ONE = [['OUT', 10, 'DAY_CLOSE_VARIANCE']];

describe('closing a day', () => {
  it('posts the difference once', async () => {
    await press(); await press();
    expect(rows()).toEqual(ONE);
  });

  it('saved with its answer lost, Close again: one row, also on a third press', async () => {
    fault = 'answer lost';
    await press();
    expect(rows()).toEqual([]);
    await press(95);                 // the difference of the close that was saved
    expect(rows()).toEqual(ONE);
    expect(dom.container.textContent).toContain('a count of ₹90.00. The count of ₹95.00 was not used');
    await press();
    expect(rows()).toEqual(ONE);
    expect(writes).toHaveLength(1);
  });

  it('saved with its answer lost, Check again: one row', async () => {
    fault = 'answer lost';
    await press();
    await act(async () => { ui.reread(); }); await wait();
    expect(rows()).toEqual(ONE);
    await press();
    expect(rows()).toEqual(ONE);
  });

  it('not saved the first time: written again with the same closed_at, one row', async () => {
    fault = 'not saved';
    await press();
    await press();
    expect(writes.map((w) => w.body.closed_at)).toEqual([writes[0].body.closed_at, writes[0].body.closed_at]);
    expect(rows()).toEqual(ONE);
  });

  it('closed by another tab: nothing from this one', async () => {
    Object.assign(pg.db.day_book[0], { is_closed: true, closed_at: '2026-01-01T00:00:00+00:00', variance: -10 });
    await press();
    expect(rows()).toEqual([]);
    expect(writes).toHaveLength(0);
  });
});

// Another tab on the same day, saving through the same hook.
const otherTab = async (save) => {
  const { useDayBookData } = await import('../hooks/useDayBookData');
  let hook;
  const Probe = () => { hook = useDayBookData('t1', today); return null; };
  const tab = createRoot(document.createElement('div'));
  await act(async () => { tab.render(<Probe />); });
  await wait();
  await act(async () => { await save(hook); });
  await act(async () => { tab.unmount(); });
};

describe('closing from a tab with an old opening', () => {
  it('is refused and re-read; the next close uses the opening of the other tab', async () => {
    await otherTab((hook) => hook.updateDayBook({ date: today, location_id: ALL, opening_balance: 555 }));
    writes.length = 0;
    await press();
    expect(writes).toHaveLength(0);
    expect(rows()).toEqual([]);
    expect(pg.db.day_book[0]).toMatchObject({ opening_balance: 555, is_closed: false });
    await press();
    expect(pg.db.day_book[0]).toMatchObject({ opening_balance: 555, closing_balance: 555, is_closed: true });
    expect(rows()).toEqual([['OUT', 465, 'DAY_CLOSE_VARIANCE']]);
  });
});

// What the page hands the hook on Close, against the row it read.
describe('the opening a close is checked against', () => {
  const closing = { date: today, location_id: ALL, is_closed: true, closed_at: '2026-01-01T00:00:00.000Z', opening_balance: 900 };
  const close = async (change) => {
    let res;
    await otherTab(async (hook) => { change?.(); res = await hook.updateDayBook(closing); });
    return res;
  };

  it('a carried opening on screen with an unchanged row goes through', async () => {
    pg.db.day_book[0].opening_balance = null;   // the row holds none: the screen's is carried
    expect((await close()).error).toBeFalsy();
    expect(writes).toHaveLength(1);
  });

  it('a carried opening on a day with no row goes through', async () => {
    const [row] = pg.db.day_book.splice(0, 1);
    pg.db.day_book.push({ ...row, date: '2026-01-01' });   // another day's row only
    expect((await close()).error).toBeFalsy();
    expect(writes).toHaveLength(1);
  });

  it('a row whose opening changed since it was read is refused', async () => {
    const res = await close(() => { pg.db.day_book[0].opening_balance = 555; });
    expect(res.error.message).toMatch(/opening balance changed/);
    expect(writes).toHaveLength(0);
  });
});

describe('saving a count', () => {
  it('writes the count only, against the opening the server holds', async () => {
    pg.db.day_book[0].opening_balance = 555;   // saved in another tab
    await otherTab((hook) => hook.updateDayBook({ date: today, location_id: ALL, physical_cash: 560, variance: 460 }, { opening: 100 }));
    expect(writes).toEqual([{ method: 'PATCH', body: { physical_cash: 560, variance: 5 } }]);
    expect(pg.db.day_book[0].opening_balance).toBe(555);
  });
});
