/**
 * Year on Year, the period buttons and the budget months go by the shop's day,
 * not by the browser's clock.
 */
import { describe, it, expect, vi, beforeEach, afterEach, afterAll } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';
import { fakePostgrest } from '../../lib/fakePostgrest.testutil.js';
import { presetRange } from './reportUtils';
import { recentPeriods } from '../../lib/budgetRepo';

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
const { default: YoY } = await import('./YoYComparisonReport');

const sale = (id, date, totalAmount) => ({ id, tenant_id: 't1', deleted_at: null, date, totalAmount, status: 'COMPLETED', paymentStatus: 'PAID' });

const zone = process.env.TZ;
let dom; let root;
beforeEach(() => { dom = installMiniDom(); vi.useFakeTimers({ toFake: ['Date'] }); });
afterEach(async () => {
  if (root) await act(async () => { root.unmount(); });
  root = null; vi.useRealTimers();
});
afterAll(() => { process.env.TZ = zone; });

describe.each(['America/Halifax', 'Asia/Kolkata'])('with the browser in %s', (tz) => {
  beforeEach(() => { process.env.TZ = tz; });

  it('Year on Year: a sale dated the 1st is in its own month and year', async () => {
    vi.setSystemTime(new Date('2026-12-24T12:00:00+05:30'));
    const pg = fakePostgrest({ sales: [sale('a', '2026-01-01', 100), sale('b', '2026-12-01', 7)], expenses: [], payroll: [], purchases: [] }, {});
    server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
    server.shown = null;
    root = createRoot(dom.container);
    await act(async () => { root.render(<YoY />); });
    for (let i = 0; i < 60; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
    const rows = server.shown.tabs[1].data;
    expect(rows.map((r) => r.thisYear)).toEqual([100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7]);
  });

  // 1 January in the shop, still 31 December in Halifax.
  it('the periods are counted from the shop\'s today', () => {
    vi.setSystemTime(new Date('2027-01-01T02:00:00+05:30'));
    const end = '2027-01-01';
    expect(presetRange('TODAY')).toEqual({ start: end, end });
    expect(presetRange('WEEK')).toEqual({ start: '2026-12-28', end });
    expect(presetRange('MONTH')).toEqual({ start: end, end });
    expect(presetRange('QUARTER')).toEqual({ start: end, end });
    expect(presetRange('YEAR')).toEqual({ start: end, end });
    expect(recentPeriods(3)).toEqual(['2027-01', '2026-12', '2026-11']);
  });
});
