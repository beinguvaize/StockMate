import { describe, it, expect } from 'vitest';
import { orderDiscountShares, roundPaisa } from './orderDiscount';

const sum = (a) => Math.round(a.reduce((x, y) => x + y, 0) * 100) / 100;

describe('orderDiscountShares (same rule as sale_order_discount_shares)', () => {
  it('in proportion to line value', () => {
    expect(orderDiscountShares([500, 500], 100)).toEqual({ discount: 100, shares: [50, 50] });
    expect(orderDiscountShares([300, 100], 40)).toEqual({ discount: 40, shares: [30, 10] });
  });
  it('the last line takes the rounding remainder, so the shares add up exactly', () => {
    const r = orderDiscountShares([100, 100, 100], 10);
    expect(r.shares).toEqual([3.33, 3.33, 3.34]);
    expect(sum(r.shares)).toBe(10);
  });
  it('rounds half away from zero like Postgres ROUND(numeric, 2)', () => {
    // 1 x 1 / 8 = 0.125 -> 0.13
    expect(orderDiscountShares([1, 7], 1).shares).toEqual([0.13, 0.87]);
    expect(roundPaisa(12.345)).toBe(12.35);
    expect(roundPaisa(1.005)).toBe(1.01);
  });
  it('never below zero or above the goods; nothing to share on an empty bill', () => {
    expect(orderDiscountShares([100], -5)).toEqual({ discount: 0, shares: [0] });
    expect(orderDiscountShares([100, 50], 999)).toEqual({ discount: 150, shares: [100, 50] });
    expect(orderDiscountShares([], 10)).toEqual({ discount: 0, shares: [] });
    expect(orderDiscountShares([0, 0], 10)).toEqual({ discount: 0, shares: [0, 0] });
  });
});
