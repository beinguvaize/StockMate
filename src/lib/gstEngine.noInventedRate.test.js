import { describe, it, expect } from 'vitest';
import { calculateGST, lineTaxRate } from './gstEngine.js';
import { documentGst } from './documentTotals.js';

/**
 * Owner's decision (Dec 2026): a sale line never invents 18% GST. A line
 * charges the product's own rate; with no rate it charges 0% and shows it, so
 * the cashier can set it. Until then calculateGST charged 18% on any line
 * whose rate was missing or blank.
 */
describe('a sale line never invents a GST rate', () => {
  it('uses the rate the line carries (the product rate)', () => {
    expect(lineTaxRate(12)).toBe(12);
    expect(lineTaxRate('5')).toBe(5);
    expect(lineTaxRate(0)).toBe(0);
    const g = calculateGST([{ qty: 2, rate: 100, taxRate: 12 }], 'Kerala', 'Kerala');
    expect(g.taxable).toBe(200);
    expect(g.totalTax).toBe(24);
    expect(g.cgst).toBe(12);
    expect(g.grandTotal).toBe(224);
  });

  it('a missing, null or blank rate is 0, never 18', () => {
    for (const taxRate of [undefined, null, '', 'abc']) {
      expect(lineTaxRate(taxRate)).toBe(0);
      const g = calculateGST([{ qty: 2, rate: 100, taxRate }], 'Kerala', 'Kerala');
      expect(g.totalTax).toBe(0);
      expect(g.grandTotal).toBe(200);
      expect(g.items[0].taxRate).toBe(0);
      expect(g.taxSummary[0].rate).toBe(0);
    }
    // A line with no taxRate key at all (an old saved invoice's items).
    const g = calculateGST([{ qty: 1, rate: 590 }], 'Kerala', 'Tamil Nadu');
    expect(g.igst).toBe(0);
    expect(g.grandTotal).toBe(590);
  });

  it('mixed lines: only the line with a rate is taxed', () => {
    const g = calculateGST([
      { qty: 1, rate: 100, taxRate: 18 },
      { qty: 1, rate: 100 },
    ], 'Kerala', 'Kerala');
    expect(g.totalTax).toBe(18);
    expect(g.grandTotal).toBe(218);
  });

  it('a NONE-mode shop is unchanged: no GST even when the product has a rate', () => {
    const g = calculateGST([{ qty: 1, rate: 100, taxRate: 18 }, { qty: 1, rate: 50 }], 'Kerala', 'Kerala', { taxMode: 'NONE' });
    expect(g.totalTax).toBe(0);
    expect(g.grandTotal).toBe(150);
  });

  it('the document builder: a cleared rate box charges 0, not 18', () => {
    const lines = [{ qty: 1, rate: 1000, disc: 0, taxRate: '', hsn: '' }];
    const g = documentGst(lines, true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    expect(g.totalTax).toBe(0);
    expect(g.grandTotal).toBe(1000);
    const withRate = documentGst([{ ...lines[0], taxRate: 5 }], true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    expect(withRate.totalTax).toBe(50);
  });
});
