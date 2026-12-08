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

describe('POS totals: EXCLUSIVE', () => {
  const t = computePosTotals([{ price: 100, quantity: 1, taxRate: 18 }], { taxMode: 'EXCLUSIVE', discount: '10' });
  it('GST on top, discount off the gross (as today)', () => {
    expect(t).toMatchObject({ subtotal: 100, tax: 18, taxableAmount: 100, grossTotal: 118, discountAmt: 10, total: 108 });
    expect(rows(t, { taxMode: 'EXCLUSIVE' })).toEqual([
      ['Taxable value', 100, ''], ['CGST', 9, ''], ['SGST', 9, ''], ['Discount', 10, '-'],
    ]);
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
