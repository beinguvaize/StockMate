import { describe, it, expect } from 'vitest';
import { returnRefund, billProductTerms } from './returnRefund';

// The DEV sample bill: 2 x 250 at 18% and 1 x 500 at 5%, order discount 100.
const bill = (flag) => ({
  items: [
    { id: 'A', quantity: 2, rate: 250, taxRate: 18 },
    { id: 'B', quantity: 1, rate: 500, taxRate: 5 },
  ],
  discount: 100,
  gst_after_discount: flag,
});
const oneA = [{ id: 'A', quantity: 1, rate: 250 }];

describe('returnRefund: a bill made by the GST-after-discount rule', () => {
  it('EXCLUSIVE: units less their discount share, plus GST (DEV process_sales_return stored 265.50, GST 40.50)', () => {
    const r = returnRefund(bill(true), oneA, 'EXCLUSIVE');
    expect(r.lines[0]).toMatchObject({ share: 25, taxRate: 18 });
    expect(r.gst).toBe(40.5);
    expect(r.total).toBe(265.5);
  });
  it('INCLUSIVE: units less their discount share; GST is inside (DEV stored 225.00, GST 34.32)', () => {
    const r = returnRefund(bill(true), oneA, 'INCLUSIVE');
    expect(r.total).toBe(225);
    expect(r.gst).toBe(34.32);
  });
  it('the whole bill back gives back the whole bill', () => {
    const all = [{ id: 'A', quantity: 2, rate: 250 }, { id: 'B', quantity: 1, rate: 500 }];
    expect(returnRefund(bill(true), all, 'EXCLUSIVE').total).toBe(1003.5);
    expect(returnRefund(bill(true), all, 'INCLUSIVE').total).toBe(900);
  });
  it('the rate is the one the bill charged, whatever the return line says', () => {
    const r = returnRefund(bill(true), [{ id: 'A', quantity: 1, rate: 250, taxRate: 0 }], 'EXCLUSIVE');
    expect(r.lines[0].taxRate).toBe(18);
  });
  it('a product on two lines: its share per unit is over both lines', () => {
    const sale = { items: [
      { id: 'A', quantity: 1, rate: 100, taxRate: 18 },
      { id: 'A', quantity: 3, rate: 100, taxRate: 18 },
    ], discount: 40, gst_after_discount: true };
    expect(billProductTerms(sale).get('A')).toMatchObject({ qty: 4, share: 40 });
    expect(returnRefund(sale, [{ id: 'A', quantity: 1, rate: 100 }], 'EXCLUSIVE').lines[0].share).toBe(10);
  });
  it('one product at two GST rates: each line gives back its own (server: 20270253)', () => {
    const two = (a, b, discount = 0) => ({ items: [
      { id: 'A', quantity: 1, rate: 100, taxRate: a }, { id: 'A', quantity: 1, rate: 100, taxRate: b },
    ], discount, gst_after_discount: true });
    const line = (taxRate, quantity = 1) => ({ id: 'A', quantity, rate: 100, taxRate });
    expect(returnRefund(two(5, 18), [line(5), line(18)], 'EXCLUSIVE').total).toBe(223); // was 210
    expect(returnRefund(two(18, 5), [line(18), line(5)], 'EXCLUSIVE').total).toBe(223); // was 236
    expect(returnRefund(two(5, 18), [line(18)], 'EXCLUSIVE').total).toBe(118); // was 105
    expect(returnRefund(two(5, 18, 20), [line(5), line(18)], 'EXCLUSIVE').total).toBe(200.7);
    // The rate said has one unit: the second line takes the other rate.
    expect(returnRefund(two(5, 18), [line(18), line(18)], 'EXCLUSIVE').total).toBe(223);
    // One line over both rates: the first line's rate, as before.
    expect(returnRefund(two(5, 18), [line(5, 2)], 'EXCLUSIVE').total).toBe(210);
    expect(returnRefund(two(5, 18), [line(5), line(18)], 'INCLUSIVE')).toMatchObject({ total: 200, gst: 20.02 });
  });
  it('no discount: just GST on top', () => {
    const sale = { ...bill(true), discount: 0 };
    expect(returnRefund(sale, oneA, 'EXCLUSIVE')).toMatchObject({ total: 295, gst: 45 });
  });
});

describe('returnRefund: any other bill keeps the old figure', () => {
  it('units x rate, no share, no GST', () => {
    for (const mode of ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
      const r = returnRefund(bill(false), oneA, mode);
      expect(r).toMatchObject({ total: 250, gst: 0, flagged: false });
      expect(r.lines[0].share).toBe(0);
    }
  });
});
