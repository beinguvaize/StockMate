import { describe, it, expect } from 'vitest';
import {
  shopToday, addDays, shopDayOf, inShopPeriod, gstFetchWindow,
  buildGstPresets, filingPeriod, keepInShopPeriod, invoiceDateOf,
} from './gstPeriod';

// Every "now" below is an explicit UTC instant, so these pass or fail the same
// way whatever the machine's zone is. vitest also pins TZ to Asia/Kolkata,
// which is where the old toISOString() presets went wrong.
const IST = 'Asia/Kolkata';
const at = (s) => Date.parse(s);
const preset = (list, id) => list.find((p) => p.id === id);

describe('buildGstPresets — shop days, not UTC days', () => {
  it('This Month is 1st to last in India, not a day early and a day short', () => {
    const p = buildGstPresets(at('2026-11-15T06:00:00Z'), IST);
    expect(preset(p, 'THIS_MONTH')).toMatchObject({ from: '2026-11-01', to: '2026-11-30' });
    expect(preset(p, 'LAST_MONTH')).toMatchObject({ from: '2026-10-01', to: '2026-10-31' });
  });

  it('00:30 IST on the 1st is already the new month (still the old one in UTC)', () => {
    const p = buildGstPresets(at('2026-10-31T19:00:00Z'), IST);
    expect(preset(p, 'THIS_MONTH')).toMatchObject({ from: '2026-11-01', to: '2026-11-30' });
  });

  it('23:59 IST on the last day is still that month', () => {
    expect(preset(buildGstPresets(at('2026-11-30T18:29:59Z'), IST), 'THIS_MONTH').from).toBe('2026-11-01');
    expect(preset(buildGstPresets(at('2026-11-30T18:30:00Z'), IST), 'THIS_MONTH').from).toBe('2026-12-01');
  });

  it('follows the shop zone it is given, not the machine', () => {
    // 19:00 UTC on 31 Oct is still 31 Oct in Halifax.
    const p = buildGstPresets(at('2026-10-31T19:00:00Z'), 'America/Halifax');
    expect(preset(p, 'THIS_MONTH')).toMatchObject({ from: '2026-10-01', to: '2026-10-31' });
  });

  it('January looks back to December of the year before', () => {
    const p = buildGstPresets(at('2027-01-15T06:00:00Z'), IST);
    expect(preset(p, 'LAST_MONTH')).toMatchObject({ from: '2026-12-01', to: '2026-12-31' });
    expect(preset(p, 'THIS_FY')).toMatchObject({ from: '2026-04-01', to: '2027-03-31' });
  });

  it('the financial year turns on 1 April shop time', () => {
    expect(preset(buildGstPresets(at('2027-03-31T18:00:00Z'), IST), 'THIS_FY').from).toBe('2026-04-01'); // 23:30 IST, 31 Mar
    expect(preset(buildGstPresets(at('2027-03-31T18:30:00Z'), IST), 'THIS_FY').from).toBe('2027-04-01'); // 00:00 IST, 1 Apr
    expect(preset(buildGstPresets(at('2027-03-31T18:30:00Z'), 'UTC'), 'THIS_FY').from).toBe('2026-04-01');
  });

  it('February of a leap year ends on the 29th', () => {
    expect(preset(buildGstPresets(at('2028-02-10T00:00:00Z'), IST), 'THIS_MONTH').to).toBe('2028-02-29');
    expect(preset(buildGstPresets(at('2027-02-10T00:00:00Z'), IST), 'THIS_MONTH').to).toBe('2027-02-28');
  });
});

describe('shopDayOf', () => {
  it('a saved business date is already the day', () => {
    expect(shopDayOf('2026-11-30', IST)).toBe('2026-11-30');
  });
  it('a UTC instant is read as the shop day', () => {
    expect(shopDayOf('2026-11-30T19:00:00.000Z', IST)).toBe('2026-12-01');
    expect(shopDayOf('2026-10-31T18:29:59Z', IST)).toBe('2026-10-31');
    expect(shopDayOf('2026-10-31T18:30:00Z', IST)).toBe('2026-11-01');
  });
  it('reads the Postgres spellings of a zone', () => {
    expect(shopDayOf('2026-11-30 19:00:00+00', IST)).toBe('2026-12-01');
    expect(shopDayOf('2026-11-30 19:00:00.123+0000', IST)).toBe('2026-12-01');
    expect(shopDayOf('2026-12-01T00:10:00+05:30', IST)).toBe('2026-12-01');
  });
  it('a timestamp with no zone is the shop clock', () => {
    expect(shopDayOf('2026-11-30T23:30:00', IST)).toBe('2026-11-30');
  });
  it('unreadable values belong to no day', () => {
    expect(shopDayOf('', IST)).toBe('');
    expect(shopDayOf(null, IST)).toBe('');
    expect(shopDayOf('yesterday', IST)).toBe('');
  });
});

describe('period membership and the fetch window', () => {
  it('both ends are inclusive shop days', () => {
    expect(inShopPeriod('2026-11-01', '2026-11-01', '2026-11-30', IST)).toBe(true);
    expect(inShopPeriod('2026-11-30', '2026-11-01', '2026-11-30', IST)).toBe(true);
    expect(inShopPeriod('2026-10-31', '2026-11-01', '2026-11-30', IST)).toBe(false);
    expect(inShopPeriod('2026-12-01', '2026-11-01', '2026-11-30', IST)).toBe(false);
    // 23:00 IST on 30 Nov, stored as UTC: in November.
    expect(inShopPeriod('2026-11-30T17:30:00Z', '2026-11-01', '2026-11-30', IST)).toBe(true);
    // 00:30 IST on 1 Dec, stored as UTC 30 Nov: NOT in November.
    expect(inShopPeriod('2026-11-30T19:00:00Z', '2026-11-01', '2026-11-30', IST)).toBe(false);
  });

  it('asks one day wider each side and covers all of the day after', () => {
    expect(gstFetchWindow('2026-11-01', '2026-11-30')).toEqual({ start: '2026-10-31', end: '2026-12-01T23:59:59.999' });
    // Text comparison keeps an instant on the next UTC date inside the window.
    const w = gstFetchWindow('2026-11-01', '2026-11-30');
    expect('2026-12-01T18:00:00.000Z' <= w.end).toBe(true);
    expect('2026-10-31T19:00:00.000Z' >= w.start).toBe(true);
  });

  it('keepInShopPeriod uses an invoice business date before its timestamp', () => {
    const rows = [
      { id: 'a', invoice_date: '2026-11-30', date: '2026-12-01T05:00:00Z' },
      { id: 'b', invoice_date: null, date: '2026-11-30T19:00:00Z' }, // 1 Dec IST
      { id: 'c', date: '2026-10-31T18:30:00Z' },                      // 1 Nov IST
    ];
    const kept = keepInShopPeriod(rows, { from: '2026-11-01', to: '2026-11-30' }, invoiceDateOf, IST);
    expect(kept.map((r) => r.id)).toEqual(['a', 'c']);
  });

  it('addDays crosses month and year ends', () => {
    expect(addDays('2026-12-31', 1)).toBe('2027-01-01');
    expect(addDays('2026-03-01', -1)).toBe('2026-02-28');
  });

  it('shopToday reads the instant in the shop zone', () => {
    expect(shopToday(at('2026-11-27T20:00:00Z'), IST)).toBe('2026-11-28');
    expect(shopToday(at('2026-11-27T20:00:00Z'), 'UTC')).toBe('2026-11-27');
  });
});

describe('filingPeriod — the return period is the one on screen', () => {
  const now = at('2026-11-28T06:00:00Z');
  it('last month chosen, last month filed', () => {
    expect(filingPeriod({ from: '2026-10-01', to: '2026-10-31' }, now, IST)).toBe('102026');
  });
  it('a quarter is named for its last month', () => {
    expect(filingPeriod({ from: '2026-07-01', to: '2026-09-30' }, now, IST)).toBe('092026');
  });
  it('a period running past today is named for this month', () => {
    expect(filingPeriod({ from: '2026-04-01', to: '2027-03-31' }, now, IST)).toBe('112026');
    expect(filingPeriod({ from: '2000-01-01', to: '2100-01-01' }, now, IST)).toBe('112026');
  });
});
