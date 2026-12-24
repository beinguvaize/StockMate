/**
 * Salaries in the four money reports, on a shop with pay runs. The expected
 * totals were taken from the reports before the payroll lines changed: not one
 * may move.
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
vi.mock('../../lib/budgetMigration', () => ({ migrateLocalBudgetsOnce: async () => 0 }));
// The figures each report hands to its view.
vi.mock('./PremiumReportView', () => ({ default: (props) => { server.shown = props; return null; } }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { default: CashFlowReport } = await import('./CashFlowReport');
const { default: GeneralLedgerReport } = await import('./GeneralLedgerReport');
const { default: BudgetVsActualReport } = await import('./BudgetVsActualReport');
const { default: YoYComparisonReport } = await import('./YoYComparisonReport');

const row = (id, over) => ({ id, tenant_id: 't1', deleted_at: null, ...over });
const tables = () => ({
  sales: [row('s1', { date: '2026-12-10', totalAmount: 5000.55, paymentMethod: 'CASH', status: 'COMPLETED', paymentStatus: 'PAID', sale_items: [] })],
  expenses: [
    row('x1', { date: '2026-12-05', amount: 300.1, category: 'Rent', payroll_id: null }),
    row('PAY-r1-e1', { date: '2026-12-20', amount: 1200.35, category: 'Salary', payroll_id: 'r1' }),
    row('PAY-r1-e2', { date: '2026-12-20', amount: 800.2, category: 'Salary', payroll_id: 'r1' }),
    row('x2', { date: '2026-11-03', amount: 99.99, category: 'salary', payroll_id: null }),
  ],
  // As process_payroll_run saves a run: no amount.
  payroll: [row('r1', { processed_at: '2026-12-20T05:00:00.000Z', amount: 0, total_net: 2000.55, items: [] })],
});

let dom; let root;
beforeEach(() => {
  dom = installMiniDom();
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2026-12-24T12:00:00+05:30'));
});
afterEach(async () => {
  if (root) await act(async () => { root.unmount(); });
  root = null; vi.useRealTimers();
});

const figures = async (Report, data = tables()) => {
  const pg = fakePostgrest(data, {});
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
  server.shown = null;
  root = createRoot(dom.container);
  await act(async () => { root.render(<Report />); });
  for (let i = 0; i < 60; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  return Object.fromEntries(server.shown.tabs.map((t) => [t.id, t]));
};
const kpiValues = (tab) => Object.fromEntries((tab.kpis || []).map((k) => [k.label, k.value]));
const line = (tab, label) => tab.data.find((r) => r.label === label).amount;

describe('salaries in the money reports', () => {
  it('Cash Flow: paid to employees comes out of operating expenses; every total as before', async () => {
    const tab = (await figures(CashFlowReport)).CASH_FLOW_STATEMENT;
    expect(line(tab, 'Cash paid to employees (payroll)')).toBe(-2100.54);
    expect(line(tab, 'Cash paid for operating expenses')).toBe(-300.1);
    expect(line(tab, 'Net Cash from Operating Activities')).toBe(2599.91);
    expect(line(tab, 'Net Change in Cash')).toBe(2599.91);
    expect(tab.totals).toEqual({ amount: 2599.91 });
    expect(tab.chartConfig.data.reduce((a, m) => a + m.Outflow, 0)).toBeCloseTo(2400.64, 2);
  });

  it('a pay row of the old shape still counts', async () => {
    const data = tables();
    data.payroll.push(row('old', { processed_at: '2026-12-01T05:00:00.000Z', amount: 10 }));
    const tab = (await figures(CashFlowReport, data)).CASH_FLOW_STATEMENT;
    expect(line(tab, 'Cash paid to employees (payroll)')).toBe(-2110.54);
    expect(line(tab, 'Net Change in Cash')).toBe(2589.91);
  });

  it('General Ledger: no zero payroll lines; debits and credits as before', async () => {
    const tabs = await figures(GeneralLedgerReport);
    expect(tabs.GL_JOURNAL.data.filter((e) => e.type === 'PAYROLL')).toEqual([]);
    expect(tabs.GL_JOURNAL.totals).toEqual({ debit: 7401.19, credit: 7401.19 });
    expect(tabs.GL_ACCOUNTS.totals).toEqual({ debit: 7401.19, credit: 7401.19, balance: 0 });
    expect(tabs.GL_ACCOUNTS.data.map((a) => a.accountCode)).not.toContain('5100');
  });

  it('Budget vs Actual: no PAYROLL category of zeros; totals as before', async () => {
    const tabs = await figures(BudgetVsActualReport);
    const expense = Object.values(tabs)[0];
    expect(expense.data.map((r) => r.category).sort()).toEqual(['RENT', 'SALARY']);
    expect(expense.data.reduce((a, r) => a + r.actual, 0)).toBeCloseTo(2300.65, 2);
  });

  it('Year on Year: no PAYROLL category of zeros; totals as before', async () => {
    const tabs = await figures(YoYComparisonReport);
    expect(tabs.YOY_CATEGORY.data.map((r) => r.category).sort()).toEqual(['RENT', 'SALARY']);
    expect(tabs.YOY_CATEGORY.totals.thisYear).toBeCloseTo(2400.64, 2);
  });
});
