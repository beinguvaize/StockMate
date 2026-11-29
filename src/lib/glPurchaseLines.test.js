import { describe, it, expect } from 'vitest';
import { isGlCreditPurchase, purchaseGlLines } from './glPurchaseLines';

const creditSide = (p) => purchaseGlLines(p).find((l) => l.credit > 0);

describe('paid now or on credit, as gl_is_credit_purchase decides', () => {
  it('CREDIT, UDHAAR and POST-CAPITAL are credit, in any case', () => {
    for (const t of ['CREDIT', 'credit', 'Udhaar', 'POST-CAPITAL']) expect(isGlCreditPurchase(t)).toBe(true);
  });
  it('a missing payment type is credit, as on the server', () => {
    expect(isGlCreditPurchase(null)).toBe(true);
    expect(isGlCreditPurchase(undefined)).toBe(true);
  });
  it('CASH, BANK, UPI, CHEQUE, CARD and an empty string are paid now', () => {
    for (const t of ['CASH', 'BANK', 'upi', 'CHEQUE', 'CARD', '']) expect(isGlCreditPurchase(t)).toBe(false);
  });
});

describe('a purchase journal', () => {
  it('a cash bill credits Cash & Bank, not Payables (the report read every bill as credit)', () => {
    // The read loads payment_type only; no payment_status / paid on the row.
    const row = { id: 'p1', total_amount: 1180, paid_amount: 1180, payment_type: 'CASH' };
    expect(purchaseGlLines(row)).toEqual([
      { account: 'Inventory', accountCode: '1200', debit: 1180, credit: 0, description: 'Inventory purchase' },
      { account: 'Cash & Bank', accountCode: '1000', debit: 0, credit: 1180, description: 'Paid purchase' },
    ]);
  });
  it('a bank or UPI bill credits Cash & Bank too (one cash control account)', () => {
    expect(creditSide({ total_amount: 500, payment_type: 'BANK' }).accountCode).toBe('1000');
    expect(creditSide({ total_amount: 500, payment_type: 'UPI' }).accountCode).toBe('1000');
  });
  it('a credit bill credits Payables in full, even with money down (that is a supplier payment)', () => {
    const lines = purchaseGlLines({ total_amount: 1180, paid_amount: 500, payment_type: 'CREDIT' });
    expect(lines[1]).toEqual({ account: 'Accounts Payable', accountCode: '2000', debit: 0, credit: 1180, description: 'Credit purchase' });
  });
  it('debits equal credits', () => {
    const lines = purchaseGlLines({ total_amount: 333.33, payment_type: 'CASH' });
    expect(lines.reduce((t, l) => t + l.debit - l.credit, 0)).toBe(0);
  });
  it('a zero line posts nothing, as the server skips it', () => {
    expect(purchaseGlLines({ total_amount: 0, payment_type: 'CASH' })).toEqual([]);
  });
  it('falls back to amount when total_amount is absent', () => {
    expect(purchaseGlLines({ amount: 90, payment_type: 'CASH' })[0].debit).toBe(90);
  });
});
