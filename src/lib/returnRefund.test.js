import { describe, it, expect } from 'vitest';
import { returnRefund, billProductTerms, returnableLines } from './returnRefund';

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
  it('one product at two prices: the discount share of its own line (server: 20270253)', () => {
    const b = { items: [
      { id: 'A', quantity: 5, rate: 100, taxRate: 5 }, { id: 'A', quantity: 5, rate: 0, taxRate: 5 }, { id: 'B', quantity: 1, rate: 1000, taxRate: 5 },
    ], discount: 300, gst_after_discount: true };
    const line = (rate) => ({ id: 'A', quantity: 5, rate, taxRate: 5 });
    expect(returnRefund(b, [line(100)], 'EXCLUSIVE')).toMatchObject({ total: 420, gst: 20 }); // was 472.50
    expect(returnRefund(b, [line(0), line(100)], 'EXCLUSIVE').total).toBe(420);
    expect(returnRefund(b, [line(100)], 'INCLUSIVE').total).toBe(400);
    expect(returnRefund({ ...b, items: [{ ...b.items[0], rate: 10.005 }, ...b.items.slice(1)] }, [line(10.01)], 'INCLUSIVE').lines[0].share)
      .toBe(returnRefund({ ...b, items: [{ ...b.items[0], rate: 10.005 }, ...b.items.slice(1)] }, [line(10.005)], 'INCLUSIVE').lines[0].share);
  });

  it.each([10, 33.33, 999.99, 12345.67])('a price near a bill price of %s: up to 0.00501 away, as the server counts it', (price) => {
    const b = { items: [
      { id: 'A', quantity: 5, rate: 5 * price, taxRate: 5 }, { id: 'A', quantity: 5, rate: price, taxRate: 5 },
    ], discount: 3 * price, gst_after_discount: true };
    const share = (away) => returnRefund(b, [{ id: 'A', quantity: 5, rate: Number((price + away).toFixed(5)), taxRate: 5 }], 'EXCLUSIVE').lines[0].share;
    const own = share(0);
    expect(own).toBeCloseTo(price / 2, 1);
    expect([0.005, 0.00501, -0.005, -0.00501].map(share)).toEqual([own, own, own, own]);
    const first = share(1); // no price of the bill: the first line's terms
    expect(first).toBeGreaterThan(own);
    for (const away of [0.00502, 0.0051, -0.00502, -0.0051]) expect(share(away)).toBeCloseTo(first, 9);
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

describe('returnRefund: a shop without GST (20270294)', () => {
  const noGst = (items, discount) => ({ items: items.map(([quantity, rate], i) => ({ id: 'ABC'[i], quantity, rate })), discount });
  const back = (...lines) => lines.map(([id, quantity, rate]) => ({ id, quantity, rate }));
  // the figures of supabase/tests/no_gst_return_discount_test.sql
  it.each([
    ['all of it back', noGst([[10, 100]], 100), back(['A', 10, 100]), 900, 100],
    ['a part', noGst([[3, 100], [1, 200]], 50), back(['A', 1, 100]), 90, 10],
    ['the rest', noGst([[3, 100], [1, 200]], 50), back(['A', 2, 100], ['B', 1, 200]), 360, 40],
    ['12.5 percent, saved as money', noGst([[1, 333.33]], 41.67), back(['A', 1, 333.33]), 291.66, 41.67],
    ['a discount above the goods', noGst([[1, 100]], 120), back(['A', 1, 100]), 0, 100],
    ['no discount', noGst([[2, 100]], 0), back(['A', 1, 100]), 100, 0],
    ['no prices on the bill', noGst([[2, 0]], 10), back(['A', 2, 95]), 190, 0],
  ])('%s', (_what, sale, lines, total, less) => {
    expect(returnRefund(sale, lines, 'NONE')).toMatchObject({ total, less, gst: 0, flagged: false });
  });
});

describe('returnRefund: any other bill keeps the old figure', () => {
  it('units x rate, no share, no GST', () => {
    for (const mode of ['EXCLUSIVE', 'INCLUSIVE']) {
      const r = returnRefund(bill(false), oneA, mode);
      expect(r).toMatchObject({ total: 250, gst: 0, flagged: false });
      expect(r.lines[0].share).toBe(0);
    }
  });
});

describe('returnRefund: the bill\'s own GST way, and the last return closes (20270295)', () => {
  // the figures of supabase/tests/bill_keeps_gst_way_test.sql, part 1
  const lines = [['A', 5, 100, 18], ['B', 1, 250, 5]];
  const sold = (way, discount) => ({
    items: lines.map(([id, quantity, rate, taxRate]) => ({ id, quantity, rate, taxRate })), discount, gst_after_discount: way !== 'NONE',
  });
  const known = (way, paid, back = [], returned = 0) => ({ way, paid, back: new Map(back), returned });
  const back = (...l) => l.map(([id, quantity, rate]) => ({ id, quantity, rate }));
  const paid = { EXCLUSIVE: [852.5, 795.67], INCLUSIVE: [750, 700], NONE: [750, 700] };
  const ways = ['EXCLUSIVE', 'INCLUSIVE', 'NONE'];

  it.each(ways.flatMap((way) => ways.flatMap((shop) => [0, 50].map((d) => [way, shop, d]))))('sold %s, the shop now %s, discount %s', (way, shop, d) => {
    const sale = sold(way, d); const total = paid[way][d ? 1 : 0];
    const first = returnRefund(sale, back(['A', 2, 100]), shop, known(way, total));
    expect(Math.abs(first.total - (200 - (200 * d) / 750) * (way === 'EXCLUSIVE' ? 1.18 : 1))).toBeLessThanOrEqual(0.02);
    expect(first.mode).toBe(way);
    const rest = returnRefund(sale, back(['A', 3, 100], ['B', 1, 250]), shop, known(way, total, [['A', 2]], first.total));
    expect(first.total + rest.total).toBeCloseTo(total, 9);
  });
  it('not the last of it, or the total not explained: the lines\' own figure', () => {
    const sale = sold('INCLUSIVE', 0);
    expect(returnRefund(sale, back(['A', 5, 100]), 'EXCLUSIVE', known('INCLUSIVE', 740)).total).toBe(500);
    expect(returnRefund(sale, back(['A', 5, 100], ['B', 1, 250]), 'EXCLUSIVE', known('INCLUSIVE', null)).total).toBe(750);
    expect(returnRefund(sale, [], 'EXCLUSIVE', known('INCLUSIVE', 750, [['A', 5], ['B', 1]], 750)).total).toBe(0);
  });
  it('nothing known: by the shop\'s setting, as before', () => {
    expect(returnRefund(sold('EXCLUSIVE', 0), back(['A', 5, 100], ['B', 1, 250]), 'EXCLUSIVE')).toMatchObject({ total: 852.5, mode: 'EXCLUSIVE' });
  });
  it('only a rounding is settled: another price stays what it is', () => {
    const sale = { items: [{ id: 'A', quantity: 100, rate: 10.005 }], discount: 100 };
    expect(returnRefund(sale, back(['A', 100, 10.01]), 'NONE', known('NONE', 900.5)).total).toBe(900.5);
    expect(returnRefund(sold('NONE', 0), back(['A', 5, 90], ['B', 1, 250]), 'NONE', known('NONE', 750)).total).toBe(700);
  });
});

describe('returnableLines: the prices the return form starts with', () => {
  const back = (sale) => returnableLines(sale).map((l) => ({ ...l, quantity: l.maxQty }));
  it('a free line stays free: all of it back is what was paid, not more', () => {
    const sale = { totalAmount: 900, discount: 100, items: [{ id: 'A', quantity: 10, rate: 100 }, { id: 'B', quantity: 5, rate: 0 }] };
    expect(returnableLines(sale).map((l) => l.rate)).toEqual([100, 0]);
    expect(returnRefund(sale, back(sale), 'NONE').total).toBe(900);
  });
  it('a price of more than two decimals is not rounded', () => {
    const sale = { totalAmount: 900.5, discount: 100, items: [{ id: 'A', quantity: 100, rate: 10.005 }] };
    expect(returnRefund(sale, back(sale), 'NONE').total).toBe(900.5);
  });
  it('a bill without any price: the average of its total', () => {
    const sale = { totalAmount: 900, items: [{ productId: 'A', quantity: 10, productName: 'Rice' }, { id: 'B', quantity: 5 }] };
    expect(returnableLines(sale)).toMatchObject([{ id: 'A', name: 'Rice', maxQty: 10, rate: 60 }, { id: 'B', name: 'Item', maxQty: 5, rate: 60 }]);
  });
  it('nothing on the bill', () => { expect(returnableLines(null)).toEqual([]); });
});
