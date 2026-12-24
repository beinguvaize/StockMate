// A date for display, as the shop's calendar day.
//
// A plain 'YYYY-MM-DD' is already a day and never passes through a timezone:
// new Date('2026-12-24') is midnight in UTC, which a browser west of it shows
// as the 23rd. A timestamp is read in the shop's zone first.
import { shopDayOf } from './gstPeriod';

const DAY_MONTH_YEAR = { day: '2-digit', month: 'short', year: 'numeric' };

/** '' for nothing or anything unreadable. */
export function formatDay(value, locale = 'en-GB', options = DAY_MONTH_YEAR) {
  const day = shopDayOf(value);
  if (!day) return '';
  return new Date(`${day}T00:00:00Z`).toLocaleDateString(locale, { ...options, timeZone: 'UTC' });
}
