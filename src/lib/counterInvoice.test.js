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
  it('a bill not made by the rule: as before (price read as GST-inclusive, rupee-rounded)', () => {
    const g = counterInvoiceGst({ items, discount: 0, gstAfterDiscount: false }, { taxMode: 'EXCLUSIVE' });
    expect(g.grandTotal).toBe(1000);
    expect(r2(g.totalTax)).toBe(100.08);
  });
});
