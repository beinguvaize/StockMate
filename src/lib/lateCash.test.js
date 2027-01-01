import { describe, it, expect } from 'vitest';
import { countWords, explainedBy, lateWords } from './lateCash';

const w = { money: (n) => `₹${n}`, day: (d) => d };
const last = (variance, physical_cash = 1200) => ({ date: 'D1', variance, physical_cash });
const both = (late, l, opening, diff, typed) => { const e = explainedBy(late, l, opening); return [lateWords(late, e, { ...w, typed }), countWords(diff, late, e, w)]; };
const WHAT = 'Bills, payments or changes of earlier days, saved later.';

describe('late cash against the last count', () => {
  it('an offline bill that was in the count: the count was right, nothing is missing', () => {
    expect(both(200, last(200), null, -200)).toEqual([
      "Your count of D1 was right. It was ₹200 over because this cash was already in the drawer, and was entered here later. Today's count will be ₹200 short, which cancels that. No cash is missing.",
      'No cash is missing. This cancels the ₹200 over of D1.']);
    expect(both(200, last(200), 1200, -250)[1]).toBe("₹200 of this cancels the ₹200 over of D1. The other ₹50 is today's.");
  });
  it('another amount: may be', () => {
    expect(both(200, last(230), null, -200)).toEqual([
      "Your count of D1 was ₹230 over. If this cash was already in the drawer, that count was right. Today's count will then be ₹200 short, which cancels that. No cash is missing.",
      'No cash is missing. This cancels the ₹230 over of D1.']);
  });
  it('paid out and entered later', () => {
    expect(both(-50, last(-50), null, 50)).toEqual([
      "Your count of D1 was right. It was ₹50 short because this cash was already paid out, and was entered here later. Today's count will be ₹50 over, which cancels that.",
      'This cancels the ₹50 short of D1.']);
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
