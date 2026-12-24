import { describe, it, expect } from 'vitest';
import { monthSummary, monthEnd } from './monthSummary';

const products = [
  { id: 'p5', taxRate: 5 },
  { id: 'p0', taxRate: 0 },
];
const suppliers = [
  { id: 's-reg', gstin: '29ABCDE1234F1Z5' },
  { id: 's-blank', gstin: '' },
];
const row = (o) => ({ id: Math.random().toString(36), quantity: 1, ...o });

describe('monthSummary', () => {
  it('counts the shop month from the date passed in, not the UTC clock', () => {
    // 1 Dec in the shop; a UTC clock would still say November until 05:30 IST.
    const purchases = [
      row({ date: '2026-12-01', total_amount: 105, linked_product_id: 'p5', supplier_id: 's-reg' }),
      row({ date: '2026-11-30', total_amount: 500, linked_product_id: 'p5', supplier_id: 's-reg' }),
    ];
    const s = monthSummary({ purchases, suppliers, products, today: '2026-12-01' });
    expect(s.month).toBe(105);
    expect(s.monthStart).toBe('2026-12-01');
  });

  it('ITC is get_gstr3b_inward’s claimable figure, not a product-rate guess', () => {
    // Two December bills with GST saved on items whose product has no rate:
    // the old tile read the product rate and showed Rs 0; the report showed 230.
    const purchases = [
      row({ date: '2026-12-05', total_amount: 1180, linked_product_id: 'p0', supplier_id: 's-reg', cgst_amount: 90, sgst_amount: 90, itc_eligible: true }),
      row({ date: '2026-12-06', total_amount: 1050, linked_product_id: 'p0', supplier_id: 's-reg', cgst_amount: 25, sgst_amount: 25, itc_eligible: true }),
    ];
    const inward = { itc: { igst: 0, cgst: 115, sgst: 115, cess: 0 }, no_gstin: { tax: 0, bills: 0, suppliers: [] } };
    const s = monthSummary({ purchases, suppliers, products, today: '2026-12-07', inward });
    expect(s.itc).toBe(230);
    expect(s.itcUnverified).toBe(0);
    expect(s.monthEnd).toBe('2026-12-31');
  });

  it('pending credit is the report’s no-GSTIN tax', () => {
    const inward = {
      itc: { igst: 10, cgst: 0, sgst: 0, cess: 0 },
      no_gstin: { tax: 180, bills: 1, suppliers: [{ id: 's-blank', name: 'x', bills: 1, tax: 180 }] },
    };
    const s = monthSummary({ purchases: [], today: '2026-11-26', inward });
    expect(s.itc).toBe(10);
    expect(s.itcUnverified).toBe(180);
    expect(s.missingGstinSuppliers).toBe(1);
  });

  it('no answer yet (loading, failed, older server): ITC unknown, not zero', () => {
    const s = monthSummary({ purchases: [], today: '2026-11-26', inward: null });
    expect(s.itc).toBeNull();
    expect(s.itcUnverified).toBeNull();
  });

  it('month end handles February and leap years', () => {
    expect(monthEnd('2028-02')).toBe('2028-02-29');
    expect(monthEnd('2027-02')).toBe('2027-02-28');
  });

  it('sums what is owed over every row, whatever the month', () => {
    const purchases = [
      row({ date: '2025-01-10', total_amount: 100 }),
      row({ date: '2026-11-10', total_amount: 50 }),
    ];
    const s = monthSummary({ purchases, suppliers, products, dueOf: (p) => p.total_amount, today: '2026-11-26' });
    expect(s.payable).toBe(150);
  });
});
