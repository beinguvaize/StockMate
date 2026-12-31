import { describe, it, expect } from 'vitest';
import { counterInvoiceGst } from './counterInvoice';
import { computePosTotals } from '../pages/sales/lib/posTotals';

// The DEV sample bill: 2 x 250 at 18% and 1 x 500 at 5%, order discount 100.
const items = [
  { name: 'A', price: 250, quantity: 2, taxRate: 18 },
  { name: 'B', price: 500, quantity: 1, taxRate: 5 },
];
const saleOf = (taxMode, discount = 100) => {
  const t = computePosTotals(items, { taxMode, discount: String(discount) });
  return { t, saleData: { items, discount: t.discountAmt, gstAfterDiscount: t.gstAfterDiscount, totalAmount: t.total } };
};
const r2 = (n) => Math.round(n * 100) / 100;

describe('counter GST invoice carries the sale\'s own taxable value and GST', () => {
  it('EXCLUSIVE with a discount: taxable 900, GST 103.50, total 1003.50 (sale_gst_amount on DEV: 103.50)', () => {
    const { t, saleData } = saleOf('EXCLUSIVE');
    const g = counterInvoiceGst(saleData, { taxMode: 'EXCLUSIVE', businessState: 'Kerala', clientState: 'Kerala' });
    expect(g.taxable).toBe(900);
    expect(g.totalTax).toBe(103.5);
    expect(g.cgst + g.sgst).toBeCloseTo(103.5, 10);
    expect(g.grandTotal).toBe(r2(t.total));
    expect(g.roundOff).toBe(0);
  });
  it('INCLUSIVE with a discount: total 900, GST 90.07 (DEV: 90.07), taxable 809.93', () => {
    const { t, saleData } = saleOf('INCLUSIVE');
    const g = counterInvoiceGst(saleData, { taxMode: 'INCLUSIVE' });
    expect(g.totalTax).toBe(90.07);
    expect(g.taxable).toBe(809.93);
    expect(g.grandTotal).toBe(900);
    expect(g.grandTotal).toBe(r2(t.total));
  });
  it('inter-state: IGST', () => {
    const { saleData } = saleOf('EXCLUSIVE');
    const g = counterInvoiceGst(saleData, { taxMode: 'EXCLUSIVE', businessState: 'Kerala', clientState: 'Karnataka' });
    expect(g.igst).toBe(103.5);
    expect(g.cgst).toBe(0);
  });
  it('no-GST shop: no GST whatever the rate, and 1,000 bills equal the till\'s total', () => {
    const g = counterInvoiceGst(saleOf('NONE').saleData, { taxMode: 'none' });
    expect([g.taxable, g.totalTax, g.grandTotal, g.roundOff]).toEqual([900, 0, 900, 0]);
    let seed = 7;
    const rnd = (n) => { seed = (seed * 48271) % 2147483647; return seed % n; };
    for (let i = 0; i < 1000; i += 1) {
      const lines = Array.from({ length: 1 + rnd(5) }, () => ({ name: 'x', price: (1 + rnd(99999)) / 100, quantity: 1 + rnd(9), taxRate: [0, 5, 18][rnd(3)] }));
      const t = computePosTotals(lines, { taxMode: 'NONE', discount: String(rnd(60000) / 100) });
      const inv = counterInvoiceGst({ items: lines, discount: t.discountAmt, gstAfterDiscount: t.gstAfterDiscount }, { taxMode: 'NONE' });
      expect(inv.totalTax).toBe(0);
      expect(inv.grandTotal).toBe(r2(t.total));
    }
  });
  it('a bill not made by the rule: as before (price read as GST-inclusive, rupee-rounded)', () => {
    const g = counterInvoiceGst({ items, discount: 0, gstAfterDiscount: false }, { taxMode: 'EXCLUSIVE' });
    expect(g.grandTotal).toBe(1000);
    expect(r2(g.totalTax)).toBe(100.08);
  });
  it('a discount of the whole bill leaves 0, never minus one paisa', () => {
    // 1 x 0.025 is 0.03 to the paisa, so a discount of 0.03 takes half a paisa too much
    const half = { items: [{ name: 'x', price: 0.025, quantity: 1, taxRate: 18 }], discount: 0.03, gstAfterDiscount: true };
    const rice = { items: [{ name: 'x', price: 27494.41, quantity: 8.5, taxRate: 5 }], discount: 249387, gstAfterDiscount: true };
    for (const sale of [half, rice]) {
      for (const taxMode of ['NONE', 'EXCLUSIVE', 'INCLUSIVE']) {
        for (const clientState of ['Kerala', 'Goa']) {
          const g = counterInvoiceGst(sale, { taxMode, businessState: 'Kerala', clientState });
          const shown = [g.taxable, g.totalTax, g.cgst, g.sgst, g.igst, g.grandTotal, g.roundOff];
          expect([taxMode, ...shown]).toEqual([taxMode, 0, 0, 0, 0, 0, 0, 0]);
        }
      }
    }
  });
  it('a discount just short of the whole bill is untouched', () => {
    const g = counterInvoiceGst({ items: [{ name: 'x', price: 100, quantity: 1, taxRate: 18 }], discount: 99.99, gstAfterDiscount: true }, { taxMode: 'EXCLUSIVE' });
    expect([g.taxable, g.grandTotal]).toEqual([0.01, 0.01]);
  });
});
