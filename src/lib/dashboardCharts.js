/**
 * The Dashboard's charts, from the same rows and the same two rules as its
 * tiles, so a chart and a tile for the same day show the same money:
 *
 *   - which sales count: reportUtils.isCountableSale (not voided, cancelled,
 *     failed or refunded -- deleted ones never reach the page), the rule
 *     get_dashboard_kpis.today_sales uses;
 *   - which day a row is on: dashboardFigures.ymdOf, the shop's business day
 *     (a zoned timestamp lands on its date in the shop's timezone).
 *
 * The charts used to bucket every non-deleted sale, voided ones included, by
 * the BROWSER's clock (`new Date(s.date)`), so a laptop outside India also
 * put plain dates on the previous day. Everything here is calendar-day maths
 * on business dates; `today` is todayISOInAppTZ().
 *
 * Shapes are exactly what the chart components were already given.
 */
import { isCountableSale } from '../components/reports/reportUtils';
import { ymdOf, addDays } from './dashboardFigures';

const ORDERED_DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const WEEKDAY = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

const parts = (ymd) => ymd.split('-').map(Number);
const utc = (ymd) => { const [y, m, d] = parts(ymd); return new Date(Date.UTC(y, m - 1, d)); };
const weekdayOf = (ymd) => WEEKDAY[utc(ymd).getUTCDay()];
/** "Nov 23", as the charts have always labelled a day. */
export const shortDayLabel = (ymd) => utc(ymd).toLocaleDateString('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' });

const amountOf = (s) => Number(s?.totalAmount) || 0;

/** Countable sales with their business day, rows without a day dropped. */
const dated = (sales) => (sales || [])
  .filter(isCountableSale)
  .map((s) => ({ s, d: ymdOf(s?.date) }))
  .filter((x) => x.d);

/** This week (Mon..Sun) against last week, by weekday. */
export function weekBars(sales, today) {
  const dow = utc(today).getUTCDay();
  const start = addDays(today, -(dow === 0 ? 6 : dow - 1));
  const end = addDays(start, 6);
  const prevStart = addDays(start, -7);
  const prevEnd = addDays(start, -1);
  const cur = Object.fromEntries(ORDERED_DAYS.map((d) => [d, 0]));
  const prev = Object.fromEntries(ORDERED_DAYS.map((d) => [d, 0]));
  for (const { s, d } of dated(sales)) {
    if (d >= start && d <= end) cur[weekdayOf(d)] += amountOf(s);
    else if (d >= prevStart && d <= prevEnd) prev[weekdayOf(d)] += amountOf(s);
  }
  return ORDERED_DAYS.map((day) => ({ name: day, value: cur[day], prev: prev[day] }));
}

/** This month against last month, by day of month. */
export function monthLines(sales, today) {
  const [y, m] = parts(today);
  const thisMonth = today.slice(0, 7);
  const lastMonth = addDays(`${thisMonth}-01`, -1).slice(0, 7);
  const daysInMonth = new Date(Date.UTC(y, m, 0)).getUTCDate();
  const cur = {}; const prev = {};
  for (let i = 1; i <= 31; i++) { cur[i] = 0; prev[i] = 0; }
  for (const { s, d } of dated(sales)) {
    const day = Number(d.slice(8, 10));
    if (d.slice(0, 7) === thisMonth) cur[day] += amountOf(s);
    else if (d.slice(0, 7) === lastMonth) prev[day] += amountOf(s);
  }
  const out = [];
  for (let i = 1; i <= 31; i++) {
    if (i <= daysInMonth || prev[i] > 0) out.push({ date: String(i), thisMonth: cur[i], lastMonth: prev[i] });
  }
  return out;
}

/** "How you were paid": this month, cash against everything else. */
export function cashVsCredit(sales, today) {
  const thisMonth = today.slice(0, 7);
  let cash = 0; let credit = 0;
  for (const { s, d } of dated(sales)) {
    if (d.slice(0, 7) !== thisMonth) continue;
    const method = String(s.paymentMethod || s.payment_type || '').toLowerCase();
    if (method === 'cash') cash += amountOf(s); else credit += amountOf(s);
  }
  return [
    { name: 'Cash Sales', value: cash, color: '#10B981' },
    { name: 'Credit Sales', value: credit, color: '#F59E0B' },
  ];
}

/** "Money in and out": the last 7 days, sales against expenses. */
export function moneyInOut(sales, expenses, today) {
  const days = [];
  for (let i = 6; i >= 0; i--) days.push(addDays(today, -i));
  const row = Object.fromEntries(days.map((d) => [d, { date: shortDayLabel(d), income: 0, expense: 0 }]));
  for (const { s, d } of dated(sales)) if (row[d]) row[d].income += amountOf(s);
  for (const e of expenses || []) {
    const d = ymdOf(e?.date);
    if (d && row[d]) row[d].expense += Number(e.amount) || 0;
  }
  return days.map((d) => row[d]);
}

/** The 14-day chart: cash and credit bills per day. */
export function last14Days(sales, today) {
  const days = [];
  for (let i = 13; i >= 0; i--) days.push(addDays(today, -i));
  const row = Object.fromEntries(days.map((d) => [d, { date: shortDayLabel(d), cash: 0, credit: 0, total: 0 }]));
  for (const { s, d } of dated(sales)) {
    const r = row[d];
    if (!r) continue;
    const method = String(s.paymentMethod || '').toUpperCase();
    if (method === 'CASH') r.cash += amountOf(s);
    else if (method === 'CREDIT') r.credit += amountOf(s);
  }
  for (const d of days) row[d].total = row[d].cash + row[d].credit;
  return days.map((d) => row[d]);
}

/**
 * Why a bill is not counted, for a list that still shows it: 'voided',
 * 'cancelled', 'failed', 'refunded', or null when it counts.
 */
export function notCountedReason(s) {
  if (!s || isCountableSale(s)) return null;
  if (s.voided_at) return 'voided';
  const st = String(s.status ?? '').toUpperCase();
  const ps = String(s.paymentStatus ?? s.payment_status ?? '').toUpperCase();
  const word = { VOIDED: 'voided', VOID: 'voided', CANCELLED: 'cancelled', FAILED: 'failed', REFUNDED: 'refunded' };
  return word[st] || word[ps] || 'not counted';
}
