import { describe, it, expect } from 'vitest';
import { supplierCashOut, addSupplierOutByMonth } from './supplierCashOut';

// The rows the Accounts ledger lists for a period (account_transactions).
const ledger = [
  { id: 't1', date: '2026-11-03', direction: 'OUT', amount: 1200, ref_type: 'PURCHASE' },        // cash bill
  { id: 't2', date: '2026-11-10', direction: 'OUT', amount: '800.50', ref_type: 'SUPPLIER_PAYMENT' },
  { id: 't3', date: '2026-10-28', direction: 'OUT', amount: 300, ref_type: 'SUPPLIER_PAYMENT' },
  { id: 't4', date: '2026-11-05', direction: 'IN', amount: 5000, ref_type: 'SALE' },
  { id: 't5', date: '2026-11-06', direction: 'OUT', amount: 400, ref_type: 'EXPENSE' },
  { id: 't6', date: '2026-11-07', direction: 'OUT', amount: 250, ref_type: 'STAFF_ADVANCE' },
];

describe('Cash paid to suppliers = the ledger\'s supplier money out', () => {
  it('sums bills paid at the counter and supplier payments, nothing else', () => {
    expect(supplierCashOut(ledger)).toBeCloseTo(2300.5, 2);
  });
  it('agrees with the ledger rows a reader would tick off by hand', () => {
    const byHand = ledger
      .filter((t) => t.direction === 'OUT' && (t.ref_type === 'PURCHASE' || t.ref_type === 'SUPPLIER_PAYMENT'))
      .reduce((s, t) => s + Number(t.amount), 0);
    expect(supplierCashOut(ledger)).toBe(byHand);
  });
  it('is no longer 0 for a shop that paid suppliers (the old rule read unselected columns)', () => {
    const oldRule = [{ total_amount: 1200, payment_type: 'CASH' }]
      .filter((p) => p.payment_status === 'PAID' || p.paid === true).length;
    expect(oldRule).toBe(0);
    expect(supplierCashOut(ledger)).toBeGreaterThan(0);
  });
  it('empty or missing rows give 0', () => {
    expect(supplierCashOut([])).toBe(0);
    expect(supplierCashOut(undefined)).toBe(0);
  });
  it('the monthly chart takes the same rows', () => {
    const monthly = { 'Nov 26': { Outflow: 0 }, 'Oct 26': { Outflow: 0 } };
    addSupplierOutByMonth(monthly, ledger, (d) => (String(d).slice(5, 7) === '11' ? 'Nov 26' : 'Oct 26'));
    expect(monthly['Nov 26'].Outflow).toBeCloseTo(2000.5, 2);
    expect(monthly['Oct 26'].Outflow).toBe(300);
  });
});
