import { describe, it, expect } from 'vitest';
import { slipSnapshot, slipRows, slipWords, slipLine } from './slipSnapshot';

// saleData as InvoiceBuilder hands it to onPlaceSale.
const base = (over = {}) => ({
  id: 'SAL-1', clientId: 'WALKIN', paymentMethod: 'CASH', status: 'COMPLETED',
  items: [{ productId: 'p1', name: 'Soap', quantity: 1, price: 100, taxRate: 18 }],
  fulfillmentType: 'PICKUP', deliveryFee: 0, serviceCharge: 0,
  ...over,
});
const rowsOf = (sale) => slipRows(sale).map((r) => [r.label, r.sign, r.amount]);

describe('POS slip: EXCLUSIVE', () => {
  it('shows GST on top, so subtotal + GST = total', () => {
    const s = slipSnapshot({ saleData: base({ tax: 18, discount: 0, totalAmount: 118, paidAmount: 118 }), taxMode: 'EXCLUSIVE' });
    expect(rowsOf(s)).toEqual([['Subtotal', '', 100], ['GST', '+', 18], ['TOTAL', '', 118]]);
  });

  it('keeps a discount visible when tax is larger than it', () => {
    const s = slipSnapshot({ saleData: base({ tax: 18, discount: 10, totalAmount: 108, paidAmount: 108 }), taxMode: 'EXCLUSIVE' });
    expect(rowsOf(s)).toEqual([['Subtotal', '', 100], ['GST', '+', 18], ['Discount', '-', 10], ['TOTAL', '', 108]]);
  });
});

describe('POS slip: INCLUSIVE', () => {
  it('prints the GST inside the price as information, not added', () => {
    const s = slipSnapshot({ saleData: base({ items: [{ name: 'Soap', quantity: 1, price: 118, taxRate: 18 }], tax: 18, discount: 8, totalAmount: 110, paidAmount: 110 }), taxMode: 'INCLUSIVE' });
    expect(rowsOf(s)).toEqual([['Subtotal', '', 118], ['Incl. GST', '', 18], ['Discount', '-', 8], ['TOTAL', '', 110]]);
  });
});

describe('POS slip: NONE (not filing GST)', () => {
  it('has no GST row even if a figure came through', () => {
    const s = slipSnapshot({ saleData: base({ tax: 18, discount: 5, totalAmount: 95, paidAmount: 95 }), taxMode: 'NONE' });
    expect(s.tax).toBe(0);
    expect(rowsOf(s)).toEqual([['Subtotal', '', 100], ['Discount', '-', 5], ['TOTAL', '', 95]]);
  });
});

describe('POS slip: who and how paid', () => {
  it('a walk-in cash sale reads as a cash bill', () => {
    const s = slipSnapshot({ saleData: base({ tax: 0, totalAmount: 100, paidAmount: 100 }), taxMode: 'NONE' });
    expect(slipWords(s)).toEqual({ title: 'Cash Bill', customer: 'Walk-in', footer: 'This is a cash bill. Not a tax invoice.' });
  });

  it('a credit sale names the client, shows paid and balance, and is not called a cash bill', () => {
    const s = slipSnapshot({
      saleData: base({ clientId: 'c1', paymentMethod: 'CREDIT', status: 'PARTIAL', tax: 18, discount: 0, totalAmount: 118, paidAmount: 18 }),
      clientName: 'Client A', taxMode: 'EXCLUSIVE',
    });
    expect(s.paymentMethod).toBe('CREDIT');
    expect(slipWords(s)).toEqual({ title: 'Credit Bill', customer: 'Client A', footer: 'Not a tax invoice.' });
    expect(rowsOf(s).slice(-3)).toEqual([['TOTAL', '', 118], ['Paid', '', 18], ['Balance due', '', 100]]);
  });

  it('carries delivery fee and service charge as saved', () => {
    const s = slipSnapshot({ saleData: base({ fulfillmentType: 'DELIVERY', deliveryFee: 30, serviceCharge: 5, tax: 0, totalAmount: 135, paidAmount: 135 }), taxMode: 'NONE' });
    expect(rowsOf(s)).toEqual([['Subtotal', '', 100], ['Delivery', '+', 30], ['Service charge', '+', 5], ['TOTAL', '', 135]]);
  });
});

describe('POS slip: lines', () => {
  it('keeps packet fields so a packet line prints as packets', () => {
    const s = slipSnapshot({
      saleData: base({ items: [{ name: 'Biscuit', quantity: 48, price: 10, taxRate: 0, sellUnitName: 'Packet', sellQty: 4, sellUnitPrice: 120 }], tax: 0, totalAmount: 480, paidAmount: 480 }),
      taxMode: 'NONE',
    });
    expect(slipLine(s.items[0])).toEqual({ isPkt: true, rate: 120, qty: 4, amount: 480 });
    expect(rowsOf(s)[0]).toEqual(['Subtotal', '', 480]);
  });

  it('a snapshot without the new fields prints as it used to', () => {
    const old = { items: [{ name: 'X', quantity: 2, price: 50 }], totalAmount: 90 };
    expect(rowsOf(old)).toEqual([['Subtotal', '', 100], ['Discount', '-', 10], ['TOTAL', '', 90]]);
    expect(slipWords(old).title).toBe('Cash Bill');
  });
});
