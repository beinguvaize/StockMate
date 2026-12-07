import { describe, it, expect } from 'vitest';
import {
  textWindow, periodFetchWindows, expenseFetchWindows, mergeWindows, windowOrFilter,
  inFetchWindows, windowsKey, windowsFromKey,
} from './dashboardWindow';
import { periodRange, sumInRange, inRange, addDays } from './dashboardFigures';
import { periodComparison, sumInPeriodComparison } from './salesComparison';
import { moneyInOut } from './dashboardCharts';

/**
 * The Dashboard now downloads only the expenses and purchases whose date can
 * fall in the period (and the period it is compared with). The proof that no
 * figure moves: on fixtures full of edge cases, the sums over the rows the
 * server would return equal the sums over EVERY row, with the very same
 * functions the page uses (sumInRange, sumInPeriodComparison, moneyInOut).
 *
 * `inFetchWindows` is the server's filter written in JS (a date text compared
 * byte by byte, rows whose date is not YYYY-MM-DD-shaped always kept).
 */

const TZ = 'Asia/Kolkata';
const TODAY = '2026-11-29';            // a Sunday
const NOW_MIN = 12 * 60;               // midday in the shop

// Rows on and around every edge: the window's first and last days, the day
// either side (the margin), two days out, instants stored in UTC that land on
// the next business day in India, zone-less times, a plain non-ISO text, a
// missing date, and a comparison cut day with rows before and after the cut.
function fixtureRows() {
  const rows = [];
  let n = 0;
  const add = (date, amount, created_at = null) => rows.push({ id: `R${n++}`, date, amount, total_amount: amount, created_at });
  for (let d = -75; d <= 3; d++) {
    const ymd = addDays(TODAY, d);
    add(ymd, 10 + (d + 80) % 7, `${ymd}T03:00:00Z`);                     // 08:30 IST
    add(`${ymd}T19:00:00Z`, 1000 + d, `${ymd}T19:00:00Z`);               // 00:30 IST next day
    add(`${ymd}T17:59:00Z`, 2000 + d, `${ymd}T17:59:00Z`);               // 23:29 IST same day
    add(`${ymd}T23:45:00+05:30`, 3000 + d, `${ymd}T18:15:00Z`);          // own offset
    add(`${ymd} 10:15`, 4000 + d, `${ymd}T04:45:00Z`);                   // zone-less: shop time
    add(ymd, 5000 + d, null);                                            // no timestamp
  }
  add('11/28/2026', 77, '2026-11-28T05:00:00Z');                         // not ISO-shaped
  add(null, 99, null);
  add('', 98, null);
  return rows;
}

const amountOf = (r) => r.amount;
const serverWould = (rows, windows) => rows.filter((r) => inFetchWindows(r.date, windows));

const PRESETS = [
  ['Today', {}],
  ['This Week', {}],
  ['This Month', {}],
  ['Last Month', {}],
  ['Custom Range', { start: '2026-10-31', end: '2026-11-02' }],
  ['Custom Range', { start: '2026-11-28', end: '2026-11-28' }],
];

describe('windowed reads sum exactly what the full read summed', () => {
  const all = fixtureRows();

  for (const [preset, custom] of PRESETS) {
    it(`${preset}${custom.start ? ` ${custom.start}..${custom.end}` : ''}: period, comparison and the 7-day chart`, () => {
      const range = periodRange(preset, TODAY, custom);
      const cmp = periodComparison(range, TODAY, NOW_MIN);
      const pw = periodFetchWindows(range, cmp);
      const ew = expenseFetchWindows(range, cmp, TODAY);
      const purchasesRead = serverWould(all, pw);
      const expensesRead = serverWould(all, ew);

      // The read is narrower than the whole table...
      expect(purchasesRead.length).toBeLessThan(all.length);
      // ...and every figure is the same.
      expect(sumInRange(purchasesRead, range, amountOf)).toBe(sumInRange(all, range, amountOf));
      expect(sumInPeriodComparison(purchasesRead, cmp, TZ, amountOf)).toBe(sumInPeriodComparison(all, cmp, TZ, amountOf));
      expect(sumInRange(expensesRead, range, amountOf)).toBe(sumInRange(all, range, amountOf));
      expect(sumInPeriodComparison(expensesRead, cmp, TZ, amountOf)).toBe(sumInPeriodComparison(all, cmp, TZ, amountOf));
      expect(moneyInOut([], expensesRead, TODAY)).toEqual(moneyInOut([], all, TODAY));
      // The category chart's rows (inRange on the period).
      const inPeriod = (rows) => rows.filter((r) => inRange(r.date, range)).map((r) => r.id).sort();
      expect(inPeriod(expensesRead)).toEqual(inPeriod(all));
      // Not vacuous: the period really has rows, from both sides of a margin.
      expect(sumInRange(all, range, amountOf)).toBeGreaterThan(0);
    });
  }

  it('All time reads every row (no window)', () => {
    expect(periodFetchWindows(null, null)).toBeNull();
    expect(expenseFetchWindows(null, null, TODAY)).toBeNull();
    expect(serverWould(all, null)).toHaveLength(all.length);
  });

  it('the margin matters: without it, a UTC instant on the day before is lost', () => {
    // 2026-11-28T19:00:00Z is 00:30 on the 29th in India: today's row,
    // stored under yesterday's date text.
    const range = periodRange('Today', TODAY);
    const noMargin = [{ lo: range.start, hi: addDays(range.end, 1) }];
    const zoned = all.filter((r) => r.date === '2026-11-28T19:00:00Z');
    expect(sumInRange(zoned, range, amountOf)).toBeGreaterThan(0);
    expect(serverWould(zoned, noMargin)).toHaveLength(0);
    expect(serverWould(zoned, periodFetchWindows(range, null))).toHaveLength(1);
  });
});

describe('the windows', () => {
  it('one day of margin either side, hi exclusive (as get_dashboard_kpis)', () => {
    expect(textWindow('2026-11-29', '2026-11-29')).toEqual({ lo: '2026-11-28', hi: '2026-12-01' });
    expect(textWindow('2026-11-01', '2026-11-30')).toEqual({ lo: '2026-10-31', hi: '2026-12-02' });
  });

  it('the period and its comparison are one contiguous window', () => {
    const range = periodRange('This Week', TODAY);            // Mon 23 .. Sun 29
    const cmp = periodComparison(range, TODAY, NOW_MIN);      // 16 .. 22
    expect(periodFetchWindows(range, cmp)).toEqual([{ lo: '2026-11-15', hi: '2026-12-01' }]);
  });

  it('expenses add the 7 chart days, merged when they overlap', () => {
    const today = periodRange('Today', TODAY);
    expect(expenseFetchWindows(today, periodComparison(today, TODAY, NOW_MIN), TODAY))
      .toEqual([{ lo: '2026-11-22', hi: '2026-12-01' }]);
    const old = periodRange('Custom Range', TODAY, { start: '2026-01-10', end: '2026-01-12' });
    expect(expenseFetchWindows(old, periodComparison(old, TODAY, NOW_MIN), TODAY)).toEqual([
      { lo: '2026-01-06', hi: '2026-01-14' }, { lo: '2026-11-22', hi: '2026-12-01' },
    ]);
  });

  it('mergeWindows joins overlapping and touching windows only', () => {
    expect(mergeWindows([{ lo: 'c', hi: 'e' }, { lo: 'a', hi: 'c' }, { lo: 'x', hi: 'z' }]))
      .toEqual([{ lo: 'a', hi: 'e' }, { lo: 'x', hi: 'z' }]);
  });

  it('the PostgREST filter, and its key round trip', () => {
    const w = [{ lo: '2026-11-22', hi: '2026-12-01' }];
    expect(windowOrFilter(w)).toBe('and(date.gte.2026-11-22,date.lt.2026-12-01),date.not.like.____-__-__*');
    expect(windowsFromKey(windowsKey(w))).toEqual(w);
    expect(windowsFromKey(windowsKey(null))).toBeNull();
  });

  it('the JS filter keeps odd dates and drops NULL, as the server does', () => {
    const w = [{ lo: '2026-11-28', hi: '2026-12-01' }];
    expect(inFetchWindows('11/28/2026', w)).toBe(true);
    expect(inFetchWindows(null, w)).toBe(false);
    expect(inFetchWindows('2026-11-30T23:59:00Z', w)).toBe(true);
    expect(inFetchWindows('2026-12-01', w)).toBe(false);
    expect(inFetchWindows('2026-11-27T23:59:00Z', w)).toBe(false);
  });
});
