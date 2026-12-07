import { describe, it, expect } from 'vitest';
import { billCostAfterReturns, returnCostToTakeOff, returnsBySale } from './billCost';

// The fixtures' bill: 5 units costed 43 (2 @ 8 + 3 @ 9).
const line = (quantity, cost_price, deleted_at = null) => ({ quantity, cost_price, deleted_at });
const ret = (cost_reversed, lines, sale_id = 'S-R') => ({ sale_id, cost_reversed, sales_return_items: lines });
const noFallback = () => { throw new Error('fallback must not be used'); };

describe('billCostAfterReturns', () => {
  it('4 of 5 returned after 20270117: 43 - 35 = 8', () => {
    expect(billCostAfterReturns(43, [ret(0, [line(4, 8.75)])], noFallback)).toBe(8);
  });

  it('full return: 43 - 43 = 0', () => {
    expect(billCostAfterReturns(43, [ret(0, [line(5, 8.6)])], noFallback)).toBe(0);
  });

  it('two partial returns: 43 - 18 - 17 = 8', () => {
    expect(billCostAfterReturns(43, [ret(0, [line(2, 9)]), ret(0, [line(2, 8.5)])], noFallback)).toBe(8);
  });

  it('old-style return (totalCogs already lowered to 8, line 32) is not taken off twice', () => {
    expect(billCostAfterReturns(8, [ret(35, [line(4, 8)])], noFallback)).toBe(8);
  });

  it('old-style full return leaves totalCogs 0 and does not fall back to the item cost', () => {
    expect(billCostAfterReturns(0, [ret(43, [line(5, 8)])], noFallback)).toBe(0);
  });

  it('mixed: an old return of 4 (lowered 43 -> 8), then a new return of the last unit (line 8)', () => {
    expect(billCostAfterReturns(8, [ret(35, [line(4, 8)]), ret(0, [line(1, 8)])], noFallback)).toBe(0);
  });

  it('a deleted line is not taken off', () => {
    expect(billCostAfterReturns(43, [ret(0, [line(4, 8.75), line(1, 8, '2026-12-06T00:00:00Z')])], noFallback)).toBe(8);
  });

  it('unrounded unit cost: 3 units restored for 35 (11.666...) takes off 35.00', () => {
    expect(billCostAfterReturns(43, [ret(0, [line(3, 35 / 3)])], noFallback)).toBe(8);
  });

  it('bill with no returns keeps its stored cost', () => {
    expect(billCostAfterReturns(43, [], noFallback)).toBe(43);
    expect(billCostAfterReturns(43, undefined, noFallback)).toBe(43);
  });

  it('bill with no stored cost keeps the old fallback, nothing taken off', () => {
    expect(billCostAfterReturns(null, [], () => 27)).toBe(27);
    expect(billCostAfterReturns(0, [ret(0, [line(1, 8)])], () => 27)).toBe(27);
    expect(billCostAfterReturns(undefined, undefined, undefined)).toBe(0);
  });
});

describe('returnsBySale', () => {
  it('a return with no sale belongs to no bill', () => {
    const m = returnsBySale([ret(0, [line(2, 10)], null), ret(0, [line(4, 8.75)], 'S-R'), null]);
    expect(Object.keys(m)).toEqual(['S-R']);
    expect(billCostAfterReturns(43, m['S-R'], noFallback)).toBe(8);
    expect(billCostAfterReturns(43, m['S-X'], noFallback)).toBe(43);
  });
});

describe('returnCostToTakeOff', () => {
  it('missing or garbage values count as 0', () => {
    expect(returnCostToTakeOff(null)).toBe(0);
    expect(returnCostToTakeOff(ret(0, [line('x', 5), line(2, null)]))).toBe(0);
    expect(returnCostToTakeOff(ret(null, [line(2, 9)]))).toBe(18);
  });
});
