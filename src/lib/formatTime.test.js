import { describe, it, expect } from 'vitest';
import { formatTime, formatShortDateTime } from './utils';

/**
 * formatTime prints on customer-facing documents — the thermal receipt and the
 * GST invoice — so a wrong or invented value goes out of the shop on paper.
 *
 * Defaults are Asia/Kolkata / en-IN (utils.js:36), which is what these assume.
 */

describe('formatTime', () => {
  it('renders a timestamp in the app timezone, not the machine one', () => {
    // 09:27 UTC is 14:57 IST. A machine in another zone must not shift it.
    expect(formatTime('2026-08-10T09:27:03.262072Z')).toBe('2:57 pm');
  });

  it('returns nothing for a date-only value rather than inventing midnight', () => {
    // invoice_date is a plain YYYY-MM-DD and carries no time at all. Parsing it
    // would print "12:00 am" on every bill, which is worse than a blank.
    expect(formatTime('2026-08-10')).toBe('');
  });

  it('returns nothing when there is no value', () => {
    // A receipt should print an empty space, not the word N/A that formatDate
    // uses — the caller joins on ' · ' and filters empties.
    for (const v of [null, undefined, '']) expect(formatTime(v)).toBe('');
  });

  it('returns nothing for something unparseable', () => {
    expect(formatTime('not a date')).toBe('');
    expect(formatTime('2026-13-45T99:99:99Z')).toBe('');
  });

  it('accepts a Date as well as a string', () => {
    expect(formatTime(new Date('2026-08-10T09:27:03Z'))).toBe('2:57 pm');
  });

  it('prints am/pm in lower case whatever case the locale data uses', () => {
    // Intl's own output changed case between ICU/CLDR versions (en-IN "PM" on
    // Node 26, "pm" before). The parts are reassembled, so a stand-in that
    // answers in upper case must still come out lower case.
    const real = Intl.DateTimeFormat;
    globalThis.Intl.DateTimeFormat = function (...args) {
      const f = new real(...args);
      return { formatToParts: (x) => f.formatToParts(x).map((p) => (p.type === 'dayPeriod' ? { ...p, value: p.value.toUpperCase() } : p)) };
    };
    try {
      expect(formatTime('2026-08-10T09:27:03Z')).toBe('2:57 pm');
    } finally {
      globalThis.Intl.DateTimeFormat = real;
    }
  });

  it('pads the minute, so 09:05 never reads as 9:5', () => {
    expect(formatTime('2026-08-10T03:35:00Z')).toBe('9:05 am');
  });
});

describe('formatShortDateTime', () => {
  it('prints day, short month and the clock time in the app timezone', () => {
    // 10:40 UTC is 4:10 pm IST.
    expect(formatShortDateTime('2026-11-22T10:40:00Z')).toBe('22 Nov, 4:10 pm');
  });

  it('prints only the date for a date-only value', () => {
    expect(formatShortDateTime('2026-11-22')).toBe('22 Nov');
  });

  it('crosses midnight in IST, not UTC', () => {
    // 20:00 UTC on the 21st is 1:30 am on the 22nd in IST.
    expect(formatShortDateTime('2026-11-21T20:00:00Z')).toBe('22 Nov, 1:30 am');
  });

  it('returns nothing for nothing or garbage', () => {
    for (const v of [null, undefined, '', 'not a date']) expect(formatShortDateTime(v)).toBe('');
  });
});
