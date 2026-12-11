import { describe, it, expect } from 'vitest';
import { computePosTotals, totalsRows, splitGst, totalsNote } from './posTotals';
import { isInterstateSupply } from '../../../lib/gstEngine';

const cart = [
  { price: 285, quantity: 2, taxRate: 5 },
  { price: 155, quantity: 3, taxRate: 5 },
  { price: 28, quantity: 2, taxRate: 0 },
  { price: 58, quantity: 1, taxRate: 12 },
  { price: 140, quantity: 1, taxRate: 18 },
  { price: 25, quantity: 4, taxRate: 18 },
];
const rows = (t, o) => totalsRows(t, o).map((r) => [r.label, r.amount, r.sign || '']);

describe('POS totals: INCLUSIVE (the drawing\'s bill)', () => {
  const t = computePosTotals(cart, { taxMode: 'INCLUSIVE' });
  it('total is the sum of the prices; GST is taken out of it', () => {
    expect(t.total).toBe(1389);
    expect(Math.round(t.tax * 100) / 100).toBe(92.11);
  });
  it('rows: Taxable value, CGST, SGST that add back to the total', () => {
    expect(rows(t, { taxMode: 'INCLUSIVE' })).toEqual([
      ['Taxable value', 1296.89, ''], ['CGST', 46.06, ''], ['SGST', 46.05, ''],
    ]);
  });
  it('IGST instead when the client is in another state', () => {
    expect(rows(t, { taxMode: 'INCLUSIVE', interstate: true })).toEqual([
      ['Taxable value', 1296.89, ''], ['IGST', 92.11, ''],
    ]);
  });
});

describe('POS totals: INCLUSIVE with an order discount (20270171)', () => {
  const sample = [
    { price: 250, quantity: 2, taxRate: 18 },
    { price: 500, quantity: 1, taxRate: 5 },
  ];
  it('the bill drops by exactly the discount; GST comes out of each line less its share (DEV sale_gst_amount gave 90.07)', () => {
    const t = computePosTotals(sample, { taxMode: 'INCLUSIVE', discount: '100' });
    expect(t.gstAfterDiscount).toBe(true);
    expect(t.total).toBe(900);
    expect(t.discountAmt).toBe(100);
    // shares 50 + 50: (450 - 450/1.18) + (450 - 450/1.05) = 68.64 + 21.43
    expect(Math.round(t.tax * 100) / 100).toBe(90.07);
    expect(Math.round(t.taxableAmount * 100) / 100).toBe(809.93);
    // the old rule took GST out of the undiscounted lines: 100.08
    expect(rows(t, { taxMode: 'INCLUSIVE' })).toEqual([
      ['Items', 1000, ''], ['Discount', 100, '-'], ['Taxable value', 809.93, ''], ['CGST', 45.04, ''], ['SGST', 45.03, ''],
    ]);
  });
  it('no discount: flagged, figures as before', () => {
    const t = computePosTotals(cart, { taxMode: 'INCLUSIVE' });
    expect(t.gstAfterDiscount).toBe(true);
    expect(t.total).toBe(1389);
    expect(Math.round(t.tax * 100) / 100).toBe(92.11);
  });
  it('the discount is never more than the goods; delivery is not discounted', () => {
    const t = computePosTotals([{ price: 118, quantity: 1, taxRate: 18 }], { taxMode: 'INCLUSIVE', discount: '500', deliveryFee: 30 });
    expect(t).toMatchObject({ discountAmt: 118, tax: 0, total: 30 });
  });
});

describe('POS totals: EXCLUSIVE', () => {
  it('no discount: GST on top of the lines', () => {
    const t = computePosTotals([{ price: 100, quantity: 1, taxRate: 18 }], { taxMode: 'EXCLUSIVE' });
    expect(t).toMatchObject({ subtotal: 100, tax: 18, taxableAmount: 100, discountAmt: 0, total: 118, gstAfterDiscount: true });
    expect(rows(t, { taxMode: 'EXCLUSIVE' })).toEqual([['Taxable value', 100, ''], ['CGST', 9, ''], ['SGST', 9, '']]);
  });
  it('the order discount comes off the taxable value; GST on what is left', () => {
    const t = computePosTotals([{ price: 100, quantity: 1, taxRate: 18 }], { taxMode: 'EXCLUSIVE', discount: '10' });
    expect(t.subtotal).toBe(100);
    expect(t.discountAmt).toBe(10);
    expect(t.taxableAmount).toBe(90);
    expect(t.tax).toBeCloseTo(16.2, 10);
    expect(t.total).toBeCloseTo(106.2, 10);
    expect(rows(t, { taxMode: 'EXCLUSIVE' })).toEqual([
      ['Items', 100, ''], ['Discount', 10, '-'], ['Taxable value', 90, ''], ['CGST', 8.1, ''], ['SGST', 8.1, ''],
    ]);
  });
  it('the sample bill: two rates, the discount spread by line value (DEV process_sale gave the same)', () => {
    const t = computePosTotals([
      { price: 250, quantity: 2, taxRate: 18 },
      { price: 500, quantity: 1, taxRate: 5 },
    ], { taxMode: 'EXCLUSIVE', discount: '100' });
    // shares 50 + 50; GST 450 x 18% + 450 x 5% = 81 + 22.50
    expect(Math.round(t.tax * 100) / 100).toBe(103.5);
    expect(Math.round(t.total * 100) / 100).toBe(1003.5);
    // the old rule charged 115.00 GST and 1015.00
    expect(Math.round(t.grossTotal * 100) / 100).toBe(1115);
  });
  it('the discount is never more than the goods; delivery and service charge are not discounted or taxed', () => {
    const t = computePosTotals([{ price: 100, quantity: 1, taxRate: 18 }], { taxMode: 'EXCLUSIVE', discount: '500', deliveryFee: 30 });
    expect(t).toMatchObject({ discountAmt: 100, taxableAmount: 0, tax: 0, total: 30 });
  });
});

describe('POS totals: NONE (no GST)', () => {
  const t = computePosTotals([{ price: 46, quantity: 2, taxRate: 5 }], { taxMode: 'NONE' });
  it('no tax, no tax rows', () => {
    expect(t.tax).toBe(0);
    expect(t.total).toBe(92);
    expect(rows(t, { taxMode: 'NONE' })).toEqual([]);
    expect(totalsNote('NONE')).toMatch(/does not charge GST/);
  });
});

describe('delivery, service charge, discount clamp', () => {
  it('delivery and service charge are added; discount never below zero or above the bill', () => {
    const t = computePosTotals([{ price: 100, quantity: 1, taxRate: 0 }], { taxMode: 'NONE', deliveryFee: 30, serviceChargePct: 10, discount: '999' });
    expect(t).toMatchObject({ deliveryFeeAmt: 30, serviceChargeAmt: 10, grossTotal: 140, discountAmt: 140, total: 0 });
    expect(computePosTotals([{ price: 10, quantity: 1, taxRate: 0 }], { discount: '-5' }).discountAmt).toBe(0);
  });
});

describe('splitGst and the place-of-supply rule', () => {
  it('CGST takes the odd paisa', () => {
    expect(splitGst(92.11)).toEqual({ cgst: 46.06, sgst: 46.05 });
    expect(splitGst(18)).toEqual({ cgst: 9, sgst: 9 });
  });
  it('inter-state only when both states are known and differ', () => {
    expect(isInterstateSupply('Kerala', 'kerala ')).toBe(false);
    expect(isInterstateSupply('Kerala', 'Tamil Nadu')).toBe(true);
    expect(isInterstateSupply('', 'Tamil Nadu')).toBe(false);
    expect(isInterstateSupply('Kerala', '')).toBe(false);
  });
});
