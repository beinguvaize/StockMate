import { it, expect, vi, afterEach } from 'vitest';

const calls = [];
vi.mock('../lib/supabase', () => ({ supabase: { rpc: (_n, a) => new Promise((res) => { calls.push({ day: a.p_date, res }); }) } }));
vi.mock('./usePageRead', () => ({ usePageRead: () => {} }));
const { fetchDashboardKpis, kpisJustRead, __resetDashboardKpis } = await import('./useDashboardKpis.js');

afterEach(() => { vi.useRealTimers(); __resetDashboardKpis(); });

it("a read still out for yesterday is not taken as today's, whichever answers last", async () => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date('2026-12-23T18:29:55Z'));      // 23:59:55 in India
  const old = fetchDashboardKpis('A');
  expect(fetchDashboardKpis('A')).toBe(old);               // same day: one request
  vi.setSystemTime(new Date('2026-12-23T18:30:05Z'));
  const next = fetchDashboardKpis('A');
  expect(calls.map((c) => c.day)).toEqual(['2026-12-23', '2026-12-24']);
  calls[1].res({ data: { today_sales: 0 } });
  await next;
  calls[0].res({ data: { today_sales: 900 } });
  expect(await old).toEqual({ today_sales: 0 });
  expect(kpisJustRead('A')).toBe(true);
});
