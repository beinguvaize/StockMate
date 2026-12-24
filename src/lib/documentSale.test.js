import { describe, it, expect } from 'vitest';
import { documentSale, documentGst, documentFinalTotal } from './documentTotals';
import { returnRefund } from './returnRefund';

/**
 * A sales invoice made in New document is a bill like the till's: what a full
 * return gives back must be what the customer paid for the goods.
 */
const SHOP = 'Kerala';
const line = (qty, rate, taxRate, disc = 0, productId = 'p1') => ({ uid: `${productId}-${rate}`, productId, name: 'Rice', qty, rate, disc, taxRate, hsn: '1006' });

/** The bill as placeSale saves it, and a return of everything on it. */
const billOf = (lines, mode, discount = '', charges = '') => {
  const s = documentSale(lines, mode, discount);
  const total = documentFinalTotal(documentGst(lines, true, SHOP, SHOP, mode), charges, discount);
  const items = s.items.map((i) => ({ id: i.productId, quantity: i.quantity, rate: i.price, taxRate: i.taxRate }));
  const sale = { items, discount: s.discount, gstAfterDiscount: s.gstAfterDiscount, totalAmount: total };
  return { s, total, back: returnRefund(sale, items, mode).total };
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

  it('prices with GST inside', () => {
    const { total, back, s } = billOf([line(2, 118, 18), line(1, 50, 0, 0, 'p2')], 'INCLUSIVE');
    expect([total, back]).toEqual([286, 286]);
    expect(s.gstAfterDiscount).toBe(true);
  });

  it('a shop with no GST is not marked, and its line discount still reaches the line', () => {
    const { total, back, s } = billOf([line(1, 100, 18, 10)], 'NONE');
    expect(s.gstAfterDiscount).toBe(false);
    expect([total, back]).toEqual([90, 90]);
  });

  // The mark would tell the server the discount came off before GST. This page
  // takes it off after, so the bill keeps today's total and today's rule.
  it('a bill discount: not marked, same total', () => {
    const { total, s } = billOf([line(1, 100, 18)], 'EXCLUSIVE', '10');
    expect(total).toBe(108);
    expect(s).toMatchObject({ gstAfterDiscount: false, discount: 10 });
  });
});
