import { describe, it, expect } from 'vitest';
import { weekBars, monthLines, cashVsCredit, moneyInOut, last14Days, notCountedReason, shortDayLabel } from './dashboardCharts';

const T = '2026-11-29';   // a Sunday
const sale = (id, date, amt, extra = {}) => ({ id, date, totalAmount: amt, paymentMethod: 'CASH', paymentStatus: 'PAID', status: 'COMPLETED', ...extra });
const rows = [
  sale('ok', T, 100),
  sale('credit', T, 40, { paymentMethod: 'CREDIT', paymentStatus: 'PENDING' }),
  sale('void', T, 1000, { voided_at: '2026-11-29T05:00:00Z' }),
  sale('cancel', T, 2000, { status: 'CANCELLED' }),
  sale('refund', T, 4000, { paymentStatus: 'refunded' }),
  sale('zoned', '2026-11-28T19:00:00.000Z', 7),          // 00:30 IST on the 29th
  sale('late', '2026-11-29T18:31:00.000Z', 9000),        // 00:01 IST on the 30th
  sale('lastweek', '2026-11-22', 5),                     // Sunday before
  sale('lastmonth', '2026-10-29', 3),
];

describe('Dashboard charts use the tiles\' rules', () => {
  it('voided, cancelled and refunded bills never reach a chart; a zoned bill lands on its IST day', () => {
    const today = 100 + 40 + 7;
    expect(weekBars(rows, T).find((r) => r.name === 'Sun')).toEqual({ name: 'Sun', value: today, prev: 5 });
    expect(monthLines(rows, T).find((r) => r.date === '29')).toEqual({ date: '29', thisMonth: today, lastMonth: 3 });
    expect(moneyInOut(rows, [{ date: T, amount: 12 }], T).at(-1)).toEqual({ date: 'Nov 29', income: today, expense: 12 });
    expect(last14Days(rows, T).at(-1)).toEqual({ date: 'Nov 29', cash: 107, credit: 40, total: today });
    expect(cashVsCredit(rows, T)).toEqual([
      // + last Sunday and the 00:01-on-the-30th bill: both this month.
      { name: 'Cash Sales', value: 107 + 5 + 9000, color: '#10B981' },
      { name: 'Credit Sales', value: 40, color: '#F59E0B' },
    ]);
  });

  it('shapes are unchanged: 7 weekdays from Monday, the month to its last day, 7 and 14 days ending today', () => {
    expect(weekBars([], T).map((r) => r.name)).toEqual(['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun']);
    expect(monthLines([], T)).toHaveLength(30);
    expect(moneyInOut([], [], T).map((r) => r.date)).toEqual(['Nov 23', 'Nov 24', 'Nov 25', 'Nov 26', 'Nov 27', 'Nov 28', 'Nov 29']);
    expect(last14Days([], T)[0].date).toBe('Nov 16');
    expect(shortDayLabel('2026-03-01')).toBe('Mar 1');
  });

  it('a list may still show a bill that does not count, and says why', () => {
    expect(rows.map(notCountedReason)).toEqual([null, null, 'voided', 'cancelled', 'refunded', null, null, null, null]);
  });
});
