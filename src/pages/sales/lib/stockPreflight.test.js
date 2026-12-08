import { describe, it, expect } from 'vitest';
import { stockShortfalls } from './stockPreflight';

describe('Complete stock pre-flight', () => {
  it('accepts a weighed quantity equal to float-summed stock', () => {
    const have = 0.1 + 0.2 - 0.0000000000000001 - 0.00000000000000005; // < 0.3 by float noise
    const sum = [0.7, -0.4].reduce((a, b) => a + b, 0); // 0.29999999999999993
    expect(sum).toBeLessThan(0.3);
    expect(stockShortfalls([{ productId: 'p', name: 'Rice', quantity: 0.3 }], () => sum)).toEqual([]);
    expect(stockShortfalls([{ productId: 'p', name: 'Rice', quantity: 0.3 }], () => have)).toEqual([]);
  });

  it('still refuses a real shortfall, in readable figures', () => {
    expect(stockShortfalls([{ productId: 'p', name: 'Rice', quantity: 0.5 }], () => 0.7 - 0.4))
      .toEqual(['Rice: need 0.5, only 0.3 in stock']);
  });

  it('never refuses services or no-gate lines (Infinity)', () => {
    expect(stockShortfalls([{ productId: 's', name: 'Repair', quantity: 99 }], () => Infinity)).toEqual([]);
  });
});
