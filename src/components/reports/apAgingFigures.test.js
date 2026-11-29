import { describe, it, expect } from 'vitest';
import { billOutstanding, SETTLED } from './apAgingFigures';

describe('AP ageing ages what is still unpaid', () => {
  it('a part-paid credit bill ages its remainder', () => {
    expect(billOutstanding({ total_amount: 5000, paid_amount: 1000 })).toBe(4000);
  });
  it('a bill paid off drops out', () => {
    expect(billOutstanding({ total_amount: 5000, paid_amount: 5000 }) > SETTLED).toBe(false);
    expect(billOutstanding({ total_amount: 5000, paid_amount: 5200 })).toBe(0);
  });
  it('nothing paid: the whole bill, numeric strings too', () => {
    expect(billOutstanding({ total_amount: '2500.50', paid_amount: null })).toBe(2500.5);
  });
});
