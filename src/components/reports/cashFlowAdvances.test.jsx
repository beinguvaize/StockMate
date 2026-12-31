/**
 * Cash Flow on a shop with staff advances and written-off stock. For these
 * entries its net change is the change in the cash book over the same days.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';
import { fakePostgrest } from '../../lib/fakePostgrest.testutil.js';

const server = vi.hoisted(() => ({ client: null, shown: null }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', businessProfile: {}, currentTenant: { name: 'Shop' }, hasPermission: () => true }),
}));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true }) }));
vi.mock('./PremiumReportView', () => ({ default: (props) => { server.shown = props; return null; } }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { default: CashFlowReport } = await import('./CashFlowReport');

const row = (over) => ({ tenant_id: 't1', deleted_at: null, ...over });
// The rows as the server writes them: an expense, and a cash-book row only when money moved.
const made = () => {
  const expenses = []; const book = []; let n = 0;
  const cash = (date, direction, amount, ref_type) => { n += 1; book.push(row({ id: `ATX${n}`, date, direction, amount, ref_type })); };
  const spent = (date, category, amount, payment_method, payroll_id = null) => {
    n += 1; expenses.push(row({ id: `E${n}`, date, category, amount, payment_method, payroll_id }));
    if (!['ADVANCE', 'ADJUSTMENT'].includes(payment_method)) cash(date, 'OUT', amount, 'EXPENSE');
  };
  return {
    expenses, book,
    give: (date, amount) => cash(date, 'OUT', amount, 'STAFF_ADVANCE'),
    repay: (date, amount) => cash(date, 'IN', amount, 'STAFF_ADVANCE'),
    writeOffAdvance: (date, amount) => spent(date, 'Staff advance written off', amount, 'ADVANCE'),
    payRun: (date, earned, recovered) => {
      if (recovered) spent(date, 'Salary', recovered, 'ADVANCE', 'RUN1');
      if (earned > recovered) spent(date, 'Salary', earned - recovered, 'CASH', 'RUN1');
    },
    writeOffStock: (date, amount) => spent(date, 'Inventory Write-off', amount, 'ADJUSTMENT'),
  };
};

const shops = {
  'advance given': (s) => s.give('2026-12-02', 1000),
  'given and paid back': (s) => { s.give('2026-12-02', 1000); s.repay('2026-12-05', 250); },
  'given and written off': (s) => { s.give('2026-12-02', 1000); s.writeOffAdvance('2026-12-06', 1000); },
  'recovered through payroll': (s) => { s.give('2026-12-02', 1000); s.payRun('2026-12-07', 5000, 400); },
  'a whole run set against the advance': (s) => { s.give('2026-12-02', 1000); s.payRun('2026-12-07', 900, 900); },
  'stock written off': (s) => s.writeOffStock('2026-12-08', 150),
  'all of them, one advance from last year': (s) => {
    s.give('2025-12-20', 700); s.give('2026-12-02', 1000); s.repay('2026-12-05', 250);
    s.writeOffAdvance('2026-12-06', 100); s.payRun('2026-12-07', 5000, 400); s.writeOffStock('2026-12-08', 150);
  },
};

let dom; let root;
beforeEach(() => { dom = installMiniDom(); vi.useFakeTimers({ toFake: ['Date'] }); vi.setSystemTime(new Date('2026-12-24T12:00:00+05:30')); });
afterEach(async () => {
  if (root) await act(async () => { root.unmount(); });
  root = null; vi.useRealTimers();
});

const report = async (shop) => {
  const pg = fakePostgrest({ sales: [], expenses: shop.expenses, payroll: [], account_transactions: shop.book, vehicles: [] }, {});
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
  server.shown = null;
  root = createRoot(dom.container);
  await act(async () => { root.render(<CashFlowReport />); });
  for (let i = 0; i < 60; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  const [tab] = server.shown.tabs;
  const line = (label) => tab.data.find((r) => r.label.startsWith(label)).amount;
  return { line, net: tab.totals.amount, months: tab.chartConfig.data };
};

describe('Cash Flow ties to the cash book for advances and write-offs', () => {
  it.each(Object.keys(shops))('%s', async (name) => {
    const shop = made(); shops[name](shop);
    const change = shop.book.filter((t) => t.date >= '2026-01-01' && t.date <= '2026-12-24')
      .reduce((a, t) => a + (t.direction === 'IN' ? t.amount : -t.amount), 0);
    const { net, months } = await report(shop);
    expect(net || 0).toBe(change);
    expect(months.at(-1).Net).toBe(change);
  });

  it('salaries are the cash handed over, and advances have their own line', async () => {
    const shop = made(); shops['recovered through payroll'](shop);
    const { line } = await report(shop);
    expect(line('Cash paid to employees')).toBe(-4600);
    expect(line('Staff advances')).toBe(-1000);
    expect(line('Cash paid for operating expenses') || 0).toBe(0);
  });
});
