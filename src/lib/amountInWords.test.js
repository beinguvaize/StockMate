import { describe, it, expect } from 'vitest';
import { amountToWords } from './gstEngine';
import { amountInWords as voucherWords } from '../pages/purchases/lib/voucher';

/**
 * The words under a total must say the same rupees and paise as the figure
 * printed beside them. 10.50 printed "Five Paise".
 */

const ONES = ['', 'One', 'Two', 'Three', 'Four', 'Five', 'Six', 'Seven', 'Eight', 'Nine',
  'Ten', 'Eleven', 'Twelve', 'Thirteen', 'Fourteen', 'Fifteen', 'Sixteen',
  'Seventeen', 'Eighteen', 'Nineteen'];
const TENS = ['', '', 'Twenty', 'Thirty', 'Forty', 'Fifty', 'Sixty', 'Seventy', 'Eighty', 'Ninety'];
const under100 = (n) => (n < 20 ? ONES[n] : [TENS[Math.floor(n / 10)], ONES[n % 10]].filter(Boolean).join(' '));

const RUPEES = {
  0: 'Zero', 1: 'One', 10: 'Ten', 99: 'Ninety Nine', 100: 'One Hundred',
  1000: 'One Thousand', 100000: 'One Lakh', 10000000: 'One Crore',
};

// Invoice wording: "Rupees X and Y Paise Only".
const invoice = (r, p) => (r === 0 && p === 0
  ? 'Rupees Zero Only'
  : `Rupees ${RUPEES[r]}${p ? ` and ${under100(p)} Paise` : ''} Only`);
// Payment voucher wording: "X Rupees and Y Paise Only".
const voucher = (r, p) => {
  if (!r && !p) return 'Zero Rupees Only';
  if (!r) return `${under100(p)} Paise Only`;
  return `${RUPEES[r]} Rupees${p ? ` and ${under100(p)} Paise` : ''} Only`;
};

for (const [name, words, expected] of [
  ['invoice (gstEngine amountToWords)', amountToWords, invoice],
  ['payment voucher (amountInWords)', voucherWords, voucher],
]) {
  describe(name, () => {
    for (const r of Object.keys(RUPEES).map(Number)) {
      it(`every paise value of ${r} rupees`, () => {
        const got = [];
        const want = [];
        for (let p = 0; p < 100; p += 1) {
          got.push(words((r * 100 + p) / 100));
          want.push(expected(r, p));
        }
        expect(got).toEqual(want);
      });
    }
  });
}

describe('invoice words for float results', () => {
  // [value, the words for the figure printed beside it]
  for (const [value, words] of [
    [0.1 + 0.2, invoice(0, 30)],
    [1.005, invoice(1, 1)],
    [2.9999999999999996, 'Rupees Three Only'],
    [10.999, 'Rupees Eleven Only'],
    [99.995, invoice(100, 0)],
    [100.00499999, invoice(100, 0)],
  ]) {
    it(`${value}`, () => {
      expect(amountToWords(value)).toBe(words);
    });
  }

  it('a total handed over as text reads the same', () => {
    expect(amountToWords('10.50')).toBe(invoice(10, 50));
    expect(amountToWords('10.5')).toBe(invoice(10, 50));
  });

  it('tens of paise on a bigger bill', () => {
    expect(amountToWords(123456.7)).toBe(
      'Rupees One Lakh Twenty Three Thousand Four Hundred and Fifty Six and Seventy Paise Only',
    );
  });
});
