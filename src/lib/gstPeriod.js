/**
 * GST period dates, in the shop's own days.
 *
 * The GST screens built their presets with `new Date(y, m, 1).toISOString()`.
 * East of UTC local midnight is the previous evening in UTC, so in India
 * "This Month" for November ran 31 Oct to 29 Nov: a day early at the start and
 * a day short at the end. A return filed from that window carried the last
 * day of October and missed the last day of November.
 *
 * Every date here is a shop day, 'YYYY-MM-DD' in the shop's time zone
 * (getAppTimezone()). Instants are converted with Intl, never with the
 * machine's own zone, and calendar steps are done on UTC dates so no local
 * offset can creep back in. `now` and `tz` are arguments so tests can pin both.
 */
import { getAppTimezone } from './utils';

const YMD_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

/** Year, month and day of an instant as seen in `tz`. */
export function shopParts(instant, tz = getAppTimezone()) {
  const p = new Intl.DateTimeFormat('en-GB', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit' })
    .formatToParts(new Date(instant)).reduce((a, x) => ({ ...a, [x.type]: x.value }), {});
  return { y: +p.year, m: +p.month, d: +p.day };
}

const fmt = (y, m, d) => `${y}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
/** A calendar date built on UTC, so it never shifts with the machine's zone. */
const utcYmd = (y, m0, d) => {
  const t = new Date(Date.UTC(y, m0, d));
  return fmt(t.getUTCFullYear(), t.getUTCMonth() + 1, t.getUTCDate());
};

/** Today in the shop. */
export function shopToday(now = Date.now(), tz = getAppTimezone()) {
  const p = shopParts(now, tz);
  return fmt(p.y, p.m, p.d);
}

/** 'YYYY-MM-DD' plus n calendar days. */
export function addDays(ymd, n) {
  const m = YMD_RE.exec(String(ymd || ''));
  if (!m) return ymd;
  return utcYmd(+m[1], +m[2] - 1, +m[3] + n);
}

/**
 * The shop day a stored date belongs to.
 *
 *  · 'YYYY-MM-DD' is already a shop day (web and phone both save it so).
 *  · A timestamp with a zone ('…Z', '…+05:30', '… +00') is an instant and is
 *    read in the shop's zone.
 *  · A timestamp with no zone is the shop's wall clock; its date part is the day.
 *
 * Returns '' for anything unreadable, which no period contains.
 */
export function shopDayOf(value, tz = getAppTimezone()) {
  if (value === null || value === undefined || value === '') return '';
  if (value instanceof Date) return Number.isNaN(value.getTime()) ? '' : shopToday(value.getTime(), tz);
  const s = String(value).trim();
  if (YMD_RE.test(s)) return s;
  const head = /^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}(:\d{2}(\.\d+)?)?)\s*(Z|[+-]\d{2}(:?\d{2})?)?$/i.exec(s);
  if (!head) return '';
  if (!head[5]) return head[1];
  // Postgres writes '+00' and '+0530'; Date wants '+00:00' / '+05:30'.
  let zone = head[5].toUpperCase();
  if (zone !== 'Z') zone = zone.length === 3 ? `${zone}:00` : zone.includes(':') ? zone : `${zone.slice(0, 3)}:${zone.slice(3)}`;
  const t = Date.parse(`${head[1]}T${head[2]}${zone}`);
  return Number.isNaN(t) ? '' : shopToday(t, tz);
}

/** Is a stored date inside the shop-day period [from, to] (both inclusive)? */
export function inShopPeriod(value, from, to, tz = getAppTimezone()) {
  const day = shopDayOf(value, tz);
  if (!day) return false;
  if (from && day < from) return false;
  if (to && day > to) return false;
  return true;
}

/**
 * The range to ASK the database for. The date columns are text (and one is a
 * timestamp), and a stored instant can sit on the neighbouring UTC date, so the
 * request is one day wider on each side and the rows are then kept by
 * inShopPeriod. `end` covers the whole following day whether it is compared as
 * text or as a timestamp.
 */
export function gstFetchWindow(from, to) {
  return {
    start: from ? addDays(from, -1) : from,
    end: to ? `${addDays(to, 1)}T23:59:59.999` : to,
  };
}

/**
 * The preset periods, in shop days. Indian financial year runs 1 Apr to 31 Mar.
 * Same ids and shape the period bar always had.
 */
export function buildGstPresets(now = Date.now(), tz = getAppTimezone()) {
  const { y, m } = shopParts(now, tz);
  const m0 = m - 1;
  const fy = m0 >= 3 ? y : y - 1;
  return [
    { id: 'THIS_MONTH', label: 'This Month', from: utcYmd(y, m0, 1), to: utcYmd(y, m0 + 1, 0) },
    { id: 'LAST_MONTH', label: 'Last Month', from: utcYmd(y, m0 - 1, 1), to: utcYmd(y, m0, 0) },
    { id: 'THIS_FY', label: 'This FY', from: `${fy}-04-01`, to: `${fy + 1}-03-31` },
    { id: 'THIS_YEAR', label: 'This Year', from: `${y}-01-01`, to: `${y}-12-31` },
    { id: 'ALL', label: 'All Time', from: '2000-01-01', to: '2100-01-01' },
  ];
}

/**
 * The return period 'MMYYYY' for the period on screen: the month the period
 * ends in, which is also how a quarterly return is named (its last month).
 * A period running past today (This FY, All Time) is named for today's month,
 * never for a month that has not happened.
 */
export function filingPeriod(range, now = Date.now(), tz = getAppTimezone()) {
  const today = shopToday(now, tz);
  let end = range?.to && YMD_RE.test(range.to) ? range.to : today;
  if (end > today) end = today;
  if (range?.from && YMD_RE.test(range.from) && end < range.from) end = range.from;
  const [yy, mm] = end.split('-');
  return `${mm}${yy}`;
}

/** The rows whose date falls in the shop-day period. `dateOf` picks the date. */
export function keepInShopPeriod(rows, range, dateOf = (r) => r?.date, tz = getAppTimezone()) {
  return (rows || []).filter((r) => inShopPeriod(dateOf(r), range?.from, range?.to, tz));
}

/** An invoice's day: its own business date when saved, else its timestamp. */
export const invoiceDateOf = (inv) => inv?.invoice_date || inv?.date;
