import { describe, it, expect } from 'vitest';
import { documentSale, documentGst, documentFinalTotal } from './documentTotals';
import { returnRefund } from './returnRefund';
import { receiptDiscountRows } from '../components/invoice/receiptTotals';

/**
 * A sales invoice made in New document is a bill like the till's: what a full
 * return gives back must be what the customer paid for the goods.
 */
const SHOP = 'Kerala';
const line = (qty, rate, taxRate, disc = 0, productId = 'p1') => ({ uid: `${productId}-${rate}`, productId, name: 'Rice', qty, rate, disc, taxRate, hsn: '1006' });

/** The bill as placeSale saves it, and a return of everything on it. */
const billOf = (lines, mode, discount = '', charges = '') => {
  const s = documentSale(lines, SHOP, SHOP, mode, discount);
  const total = documentFinalTotal(s.gst, charges, 0);
  const items = s.items.map((i) => ({ id: i.productId, quantity: i.quantity, rate: i.price, taxRate: i.taxRate }));
  const sale = { items, discount: s.discount, gstAfterDiscount: s.gstAfterDiscount, totalAmount: total };
  return { s, total, sale, back: returnRefund(sale, items, mode).total };
};

describe('a sales invoice and the return of it', () => {
  it('prices before GST: a full return gives the GST back too', () => {
    const { total, back, s } = billOf([line(1, 100, 18)], 'EXCLUSIVE');
    expect(total).toBe(118);
    expect(s.gstAfterDiscount).toBe(true);
    expect(back).toBe(118); // was 100
  });

  it('a line discount: the line carries the price after it, so the refund is what was paid', () => {
    const { total, back, s } = billOf([line(1, 100, 18, 10)], 'EXCLUSIVE');
    expect(s.items[0]).toMatchObject({ price: 90, rate: 90, quantity: 1, taxRate: 18 });
    expect(total).toBe(106); // 106.20 to the rupee, as before
    expect(back).toBe(106.2);
  });

  it('a bill discount comes off before GST, as on the till', () => {
    const { total, back, s } = billOf([line(1, 100, 18)], 'EXCLUSIVE', '10');
    expect(s.gst).toMatchObject({ taxable: 90, cgst: 8.1, sgst: 8.1, roundOff: -0.2 });
    expect(s.discount).toBe(10);
    expect(total).toBe(106); // was 108: GST on money the customer was not asked for
    expect(back).toBe(106.2);
  });

  it('prices with GST inside', () => {
    const { total, back, s } = billOf([line(2, 118, 18), line(1, 50, 0, 0, 'p2')], 'INCLUSIVE', '36');
    expect(total).toBe(250);
    expect(back).toBe(250);
    expect(s.gstAfterDiscount).toBe(true);
  });

  it('a shop with no GST is not marked, and its line discount still reaches the line', () => {
    const { total, back, s } = billOf([line(1, 100, 18, 10)], 'NONE');
    expect(s.gstAfterDiscount).toBe(false);
    expect([total, back]).toEqual([90, 90]);
  });

  it('a discount bigger than the goods is the goods\' value, never a bill below zero', () => {
    const { total, s } = billOf([line(1, 100, 18)], 'EXCLUSIVE', '500');
    expect([s.discount, total]).toEqual([100, 0]);
  });

  it('the printed rows add up to the saved total, charges and round off included', () => {
    const { s, total } = billOf([line(3, 33.35, 5, 7.5), line(2, 76, 18, 0, 'p2')], 'EXCLUSIVE', '12.5', '50');
    const t = receiptDiscountRows({
      items: s.items.map((i) => ({ qty: i.quantity, rate: i.price, taxRate: i.taxRate })), taxMode: 'EXCLUSIVE',
      discount: s.discount, gstAfterDiscount: true, grandTotal: total,
    });
    const sum = t.rows.reduce((a, r) => a + (r.sign === '+' ? r.amount : r.sign === '-' ? -r.amount : 0), 0);
    expect(Math.abs(sum - total)).toBeLessThan(0.001);
  });
});

describe('a sales invoice with no bill discount totals what it did before', () => {
  for (const mode of ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
    it(mode, () => {
      let seed = 7;
      const rnd = (n) => { seed = (seed * 48271) % 2147483647; return seed % n; };
      for (let k = 0; k < 400; k += 1) {
        const lines = Array.from({ length: 1 + rnd(4) }, (_, i) => line(1 + rnd(9), (1 + rnd(90000)) / 100, [0, 5, 12, 18][rnd(4)], [0, 0, 5, 10][rnd(4)], `p${i}`));
        const before = documentGst(lines, true, SHOP, SHOP, mode);
        const now = documentSale(lines, SHOP, SHOP, mode, '').gst;
        expect(Math.abs(now.grandTotal - before.grandTotal)).toBe(0);
        for (const f of ['taxable', 'cgst', 'sgst', 'igst']) expect(Math.abs(now[f] - before[f])).toBeLessThan(0.011);
      }
    });
  }
});
