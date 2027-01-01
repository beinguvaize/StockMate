import { describe, it, expect } from 'vitest';
import { countWords, explainedBy, lateWords } from './lateCash';

const w = { money: (n) => `₹${n}`, day: (d) => d };
const last = (variance, physical_cash = 1200) => ({ date: 'D1', variance, physical_cash });
const both = (late, l, opening, diff, typed) => { const e = explainedBy(late, l, opening); return [lateWords(late, e, { ...w, typed }), countWords(diff, late, e, w)]; };
const WHAT = 'Bills, payments or changes of earlier days, saved later.';

describe('late cash against the last count', () => {
  it('an offline bill that was in the count', () => {
    expect(both(200, last(200), null, -200)).toEqual([
      "D1 was counted ₹200 over. This cash was probably in the drawer then and entered here later. If so, today's count will be ₹200 short, and the two cancel out.",
      'Same amount as the ₹200 over on D1. The two probably cancel out. If not, check the cash.']);
    expect(both(200, last(200), 1200, -250)[1]).toBe("₹200 of this is probably the ₹200 over on D1. The other ₹50 is today's.");
  });
  it('another amount: less sure', () => {
    expect(both(200, last(230), null, -200)).toEqual([
      "D1 was counted ₹230 over. This cash may have been in the drawer then and entered here later. If so, today's count will be ₹200 short, and that much cancels out.",
      'Probably part of the ₹230 over on D1. If not, check the cash.']);
    expect(both(200, last(230), null, -210)[1]).toBe("₹200 of this is probably part of the ₹230 over on D1. The other ₹10 is today's.");
  });
  it('paid out and entered later', () => {
    expect(both(-50, last(-50), null, 50)).toEqual([
      "D1 was counted ₹50 short. This cash was probably paid out by then and entered here later. If so, today's count will be ₹50 over, and the two cancel out.",
      'Same amount as the ₹50 short on D1. The two probably cancel out. If not, check the cash.']);
  });
  it('never says that nothing is missing', () => {
    for (const was of [200, 230, 150]) for (const diff of [-200, -230, -500]) expect(both(200, last(was), null, diff).join(' ')).not.toMatch(/missing|was right/);
  });
  it.each([
    ['the count was exact', 200, last(0), null], ['short, and cash came', 200, last(-200), null],
    ['not counted', 200, last(null, null), null], ['no closed day', 200, undefined, null],
  ])('%s: nothing about a count', (_, late, l, opening) => { expect(both(late, l, opening, -200)).toEqual([WHAT, null]); });
  it('an opening counted since', () => {
    expect(both(200, last(200), 990, -200, true)).toEqual([`${WHAT} If your opening count already had this cash, save the opening again.`, null]);
  });
  it('today is over as well, or short by less: not explained', () => {
    expect(both(200, last(200), null, 200)[1]).toBeNull();
    expect(both(200, last(200), null, -50)[1]).toBeNull();
  });
});
