/**
 * Which rows the Dashboard has to read for its period sums.
 *
 * The sums themselves are unchanged (dashboardFigures.sumInRange and
 * salesComparison.sumInPeriodComparison, on each row's business date). Only the
 * DOWNLOAD is narrowed: instead of every expense and purchase the shop ever
 * recorded, the rows whose date text can fall in the period, the period it is
 * compared with, and (expenses) the last 7 days the "Money in and out" chart
 * draws. The client still applies the exact rule to what arrives, so a row
 * read "too many" changes nothing; the only thing to get right is never to
 * leave out a row the rule would count. Hence:
 *
 *   · One day of margin either side, as get_dashboard_kpis uses
 *     (20261230_dashboard_kpis_one_definition): a date stored as an instant
 *     ("2026-12-29T19:00:00Z") belongs to the business date in the shop's
 *     timezone, never more than a day from the date written at its front.
 *     The bounds are text: lo inclusive, hi exclusive (end + 2 days), so every
 *     text starting with a date from start-1 to end+1 is read.
 *   · Rows whose date does not start like YYYY-MM-DD are always read (a
 *     date-text comparison says nothing about them, and ymdOf may still parse
 *     one). In practice there are none; the filter costs nothing if so.
 *   · All time (no range) reads every row, as before.
 */
import { addDays } from './dashboardFigures';

export const MARGIN_DAYS = 1;

/** Text bounds for business dates start..end: { lo (inclusive), hi (exclusive) }. */
export const textWindow = (start, end) => ({ lo: addDays(start, -MARGIN_DAYS), hi: addDays(end, MARGIN_DAYS + 1) });

const minDate = (a, b) => (a < b ? a : b);
const maxDate = (a, b) => (a > b ? a : b);

/**
 * The period and the period it is compared with (contiguous: the comparison
 * ends the day before the period starts). null = every row.
 */
export function periodFetchWindows(range, cmp) {
  if (!range) return null;
  const start = cmp?.range ? minDate(range.start, cmp.range.start) : range.start;
  const end = cmp?.range ? maxDate(range.end, cmp.range.end) : range.end;
  return [textWindow(start, end)];
}

/** Windows that overlap or touch become one (fewer, simpler filters). */
export function mergeWindows(windows) {
  const sorted = [...windows].sort((a, b) => (a.lo < b.lo ? -1 : a.lo > b.lo ? 1 : 0));
  const out = [];
  for (const w of sorted) {
    const last = out[out.length - 1];
    if (last && w.lo <= last.hi) { if (w.hi > last.hi) last.hi = w.hi; } else out.push({ ...w });
  }
  return out;
}

/** Expenses also feed "Money in and out": the 7 days ending today. */
export function expenseFetchWindows(range, cmp, today) {
  const period = periodFetchWindows(range, cmp);
  if (!period) return null;
  return mergeWindows([...period, textWindow(addDays(today, -6), today)]);
}

// LIKE pattern (PostgREST spells % as *): a text starting YYYY-MM-DD in shape.
export const DATE_SHAPED = '____-__-__*';

/** The PostgREST `or` filter for these windows (for `.or(...)`). */
export function windowOrFilter(windows) {
  return [
    ...windows.map((w) => `and(date.gte.${w.lo},date.lt.${w.hi})`),
    `date.not.like.${DATE_SHAPED}`,
  ].join(',');
}

const DATE_SHAPED_RE = /^.{4}-.{2}-.{2}/s;

/**
 * The same filter in JS, byte order (what the server does for a date text
 * starting with digits). Used by the tests to prove a windowed read sums to
 * what the full read summed.
 */
export function inFetchWindows(dateText, windows) {
  if (!windows) return true;
  if (dateText == null) return false;            // NULL matches neither branch
  const d = String(dateText);
  if (!DATE_SHAPED_RE.test(d)) return true;
  return windows.some((w) => d >= w.lo && d < w.hi);
}

/** A stable key for a window list, for effects and memo. */
export const windowsKey = (windows) => (windows ? windows.map((w) => `${w.lo}..${w.hi}`).join('|') : 'all');

/** windowsKey, read back (so a hook can depend on the key alone). */
export const windowsFromKey = (key) => (key === 'all' ? null
  : key.split('|').map((part) => { const [lo, hi] = part.split('..'); return { lo, hi }; }));
