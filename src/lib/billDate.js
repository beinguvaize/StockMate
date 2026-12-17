/**
 * A money date must be a real date (migration 20270223 on the server).
 *
 * The server refuses a bill whose date is not YYYY-MM-DD (optionally with a
 * time), not a real calendar day, before 2000-01-01 or more than a year after
 * today in India: "The bill date is not a real date. Pick the date again."
 * The forms that feed money use the same rule BEFORE they save or queue, so a
 * half-typed year (a browser date box fires "0002-12-17" while "2026" is being
 * typed) never reaches the server, and never jams a queued bill.
 *
 * One rule for every money form; only the word in the sentence changes.
 */
import { todayISOInAppTZ } from './utils';

export const DATE_MIN = '2000-01-01';

const pad = (n) => String(n).padStart(2, '0');

/** today + 1 year, as Postgres does it (29 Feb -> 28 Feb). */
export function dateMax(today = todayISOInAppTZ()) {
  const [y, m, d] = today.slice(0, 10).split('-').map(Number);
  const last = new Date(Date.UTC(y + 1, m, 0)).getUTCDate();
  return `${y + 1}-${pad(m)}-${pad(Math.min(d, last))}`;
}

/** min / max for a money date box. */
export const dateBounds = (today = todayISOInAppTZ()) => ({ min: DATE_MIN, max: dateMax(today) });

export const dateSentence = (what = 'bill') => `The ${what} date is not a real date. Pick the date again.`;

/** true for YYYY-MM-DD (optionally followed by a time) that is a real calendar day. */
export function isRealDate(value) {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}($|[T ])/.test(value)) return false;
  const [y, m, d] = value.slice(0, 10).split('-').map(Number);
  if (y < 1 || m < 1 || m > 12 || d < 1) return false;
  return d <= new Date(Date.UTC(y, m, 0)).getUTCDate();
}

/**
 * null when the date is fine, else the sentence to show.
 * @param {string} value  what the date box holds
 * @param {{ today?: string, what?: string }} [opts]  what: 'bill', 'payment', 'expense', 'return'...
 */
export function dateProblem(value, { today = todayISOInAppTZ(), what = 'bill' } = {}) {
  if (!isRealDate(value)) return dateSentence(what);
  const day = value.slice(0, 10);
  if (day < DATE_MIN || day > dateMax(today)) return dateSentence(what);
  return null;
}
