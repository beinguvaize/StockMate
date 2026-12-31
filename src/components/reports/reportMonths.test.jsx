/**
 * Cash Flow and Budget vs Actual put a row in the month of its shop day, not of
 * the browser's clock: in Halifax a sale dated the 1st fell into the month before.
 */
import { describe, it, expect, vi, beforeEach, afterEach, afterAll } from 'vitest';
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
vi.mock('./PremiumReportView', () => ({ default: (props) => { server.shown = props; return null; } }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { default: CashFlowReport } = await import('./CashFlowReport');
const { default: BudgetVsActualReport } = await import('./BudgetVsActualReport');

const row = (id, over) => ({ id, tenant_id: 't1', deleted_at: null, ...over });
const sale = (id, date, totalAmount) => row(id, { date, totalAmount, paymentMethod: 'CASH', status: 'COMPLETED', paymentStatus: 'PAID' });
const tables = () => ({ sales: [sale('a', '2026-12-01', 100), sale('b', '2026-11-30', 7)] });

const zone = process.env.TZ;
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
afterAll(() => { process.env.TZ = zone; });

const figures = async (Report) => {
  const pg = fakePostgrest(tables(), {});
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
  server.shown = null;
  root = createRoot(dom.container);
  await act(async () => { root.render(<Report />); });
  for (let i = 0; i < 60; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  return server.shown.tabs;
};

describe.each(['America/Halifax', 'Asia/Kolkata'])('with the browser in %s', (tz) => {
  beforeEach(() => { process.env.TZ = tz; });

  it('Cash Flow: December has the sale of the 1st, November that of the 30th', async () => {
    const [tab] = await figures(CashFlowReport);
    expect(tab.chartConfig.data.slice(-2).map((m) => m.Inflow)).toEqual([7, 100]);
  });

  it('Budget vs Actual: this month has the sale of the 1st only', async () => {
    const revenue = (await figures(BudgetVsActualReport))[1];
    expect(revenue.data.find((r) => r.category === 'Sales').actual).toBe(100);
  });
});
