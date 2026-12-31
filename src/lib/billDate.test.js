import { describe, it, expect } from 'vitest';
import { DATE_MIN, dateMax, dateBounds, dateProblem, isRealDate, dateSentence } from './billDate';

// Same cases as supabase/tests/bill_date_check_test.sql (a, b).
const today = '2026-12-17';

describe('dateProblem (server: _bill_date_checked, 20270223)', () => {
  it('refuses what the server refuses, with its sentence', () => {
    for (const bad of ['0000-06-15', '', '2026-02-30', '17/12/2026', '1999-12-31', '2027-12-18', 'today', '2026-12-0', '0002-12-17', null, undefined]) {
      expect(dateProblem(bad, { today })).toBe('The bill date is not a real date. Pick the date again.');
    }
  });
  it('accepts what the server accepts', () => {
    for (const ok of ['2026-12-01', '2026-05-05T01:41:45.850Z', '2027-12-17', '2000-01-01', '2024-02-29']) {
      expect(dateProblem(ok, { today })).toBe(null);
    }
  });
  it('names the kind of date', () => {
    expect(dateProblem('0002-01-01', { today, what: 'payment' })).toBe(dateSentence('payment'));
    expect(dateSentence('expense')).toBe('The expense date is not a real date. Pick the date again.');
  });
});

describe('bounds', () => {
  it('min 2000-01-01, max today + 1 year as Postgres (29 Feb -> 28 Feb)', () => {
    expect(DATE_MIN).toBe('2000-01-01');
    expect(dateMax('2026-12-17')).toBe('2027-12-17');
    expect(dateMax('2028-02-29')).toBe('2029-02-28');
    expect(dateBounds(today)).toEqual({ min: '2000-01-01', max: '2027-12-17' });
  });
  it('isRealDate', () => {
    expect(isRealDate('2026-04-31')).toBe(false);
    expect(isRealDate('2026-13-01')).toBe(false);
    expect(isRealDate('2026-04-30')).toBe(true);
  });
});
