// The document date on the e-way bill is the shop's day wherever the browser is.
import { describe, it, expect, vi, afterEach, afterAll } from 'vitest';
import { buildEwayJSON } from './ewayBill';

const zone = process.env.TZ;
afterEach(() => vi.useRealTimers());
afterAll(() => { process.env.TZ = zone; });

const docDate = (date) => buildEwayJSON({ id: 'INV-1', date, items: [] }).billLists[0].docDate;

describe.each(['America/Halifax', 'Asia/Kolkata', 'Pacific/Auckland'])('with the browser in %s', (tz) => {
  it.each([
    ['2026-12-10', '10/12/2026'],
    ['2026-12-10T20:00:00.000Z', '11/12/2026'],   // 01:30 on the 11th in the shop
    ['2026-12-10 09:00:00+00', '10/12/2026'],
  ])('%s goes out as %s', (date, printed) => {
    process.env.TZ = tz;
    expect(docDate(date)).toBe(printed);
  });

  it('with no date, the shop\'s today', () => {
    process.env.TZ = tz;
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2027-01-01T02:00:00+05:30'));
    expect(docDate(undefined)).toBe('01/01/2027');
  });
});
