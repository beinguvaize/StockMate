import { describe, it, expect } from 'vitest';
import { calculateGST } from './gstEngine';

/**
 * A total of exactly 50 paise goes up to the next rupee. With prices that
 * already have GST in them the tax is taken out and added back, and that sum
 * can come out as 1424.4999999999998 instead of 1424.50.
 */
const total = (lines, taxMode) => calculateGST(lines.map(([qty, rate, taxRate]) => ({ qty, rate, taxRate })), 'Kerala', 'Kerala', { taxMode });

describe('a total of exactly 50 paise', () => {
  it('5 x 284.90 with 5% inside is 1,425, not 1,424', () => {
    expect(total([[5, 284.9, 5]], 'INCLUSIVE')).toMatchObject({ grandTotal: 1425, roundOff: 0.5, amountInWords: total([[1, 1425, 0]], 'NONE').amountInWords });
  });

  it('goes up for every price and rate, in every mode', () => {
    const down = [];
    for (const mode of ['INCLUSIVE', 'NONE']) {
      for (const rate of [5, 12, 18, 28]) {
        for (let p = 10; p <= 200000; p += 10) {
          const qty = 5;
          if ((qty * p) % 100 !== 50) continue;
          const want = (qty * p + 50) / 100;
          if (total([[qty, p / 100, rate]], mode).grandTotal !== want) down.push([mode, rate, p]);
        }
      }
    }
    expect(down).toEqual([]);
  });

  it('49 paise still goes down and 51 still up', () => {
    expect(total([[1, 1424.49, 5]], 'INCLUSIVE')).toMatchObject({ grandTotal: 1424, roundOff: -0.49 });
    expect(total([[1, 1424.51, 5]], 'INCLUSIVE')).toMatchObject({ grandTotal: 1425, roundOff: 0.49 });
  });
});
