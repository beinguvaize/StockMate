import { describe, it, expect } from 'vitest';
import { isGlCreditPurchase, purchaseGlLines, purchaseClaimableGst, purchaseLineStockAmount } from './glPurchaseLines';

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

describe('claimable GST goes to 1250 Input GST Receivable (20270165)', () => {
  const regular = { total_amount: 1050, payment_type: 'CREDIT', cgst_amount: 25, sgst_amount: 25, igst_amount: 0,
    itc_eligible: true, prices_include_gst: false };
  const debit = (lines, code) => lines.filter((l) => l.accountCode === code).reduce((t, l) => t + l.debit, 0);
  it('a claimable line splits Inventory and Input GST; the credit is the whole bill', () => {
    const lines = purchaseGlLines(regular);
    expect(debit(lines, '1200')).toBe(1000);
    expect(debit(lines, '1250')).toBe(50);
    expect(creditSide(regular)).toMatchObject({ accountCode: '2000', credit: 1050 });
  });
  it('price including GST splits the same way', () => {
    expect(debit(purchaseGlLines({ ...regular, prices_include_gst: true }), '1250')).toBe(50);
  });
  it('IGST counts; a round-off stays in Inventory', () => {
    const lines = purchaseGlLines({ ...regular, total_amount: 1180.6, cgst_amount: 0, sgst_amount: 0, igst_amount: 180 });
    expect(debit(lines, '1200')).toBe(1000.6);
    expect(debit(lines, '1250')).toBe(180);
  });
  it('not claimable, or saved before the GST basis existed: all to Inventory', () => {
    for (const p of [{ ...regular, itc_eligible: false }, { ...regular, itc_eligible: null },
                     { ...regular, prices_include_gst: null }, { ...regular, prices_include_gst: undefined }]) {
      expect(purchaseClaimableGst(p)).toBe(0);
      expect(purchaseGlLines(p).map((l) => l.accountCode)).toEqual(['1200', '2000']);
    }
  });
  it('a negative line never uses Input GST', () => {
    expect(purchaseClaimableGst({ ...regular, total_amount: -50 })).toBe(0);
  });
  it('the GST is never more than the bill', () => {
    expect(purchaseClaimableGst({ ...regular, total_amount: 30 })).toBe(30);
  });
  it('debits equal credits with the split', () => {
    const lines = purchaseGlLines({ ...regular, total_amount: 333.33, cgst_amount: 7.94, sgst_amount: 7.94 });
    expect(Math.round(lines.reduce((t, l) => t + l.debit - l.credit, 0) * 100)).toBe(0);
  });
});

describe('ONE rule: stock costed before GST exactly when the GST goes to 1250', () => {
  const line = (o) => ({ total_amount: 1180.4, round_off: 0.4, cgst_amount: 90, sgst_amount: 90, igst_amount: 0,
    prices_include_gst: false, itc_eligible: true, payment_type: 'CREDIT', ...o });
  const inv = (p) => purchaseGlLines(p).find((l) => l.accountCode === '1200').debit;
  it('claimed: before GST, round-off left out of the cost', () => {
    expect(purchaseLineStockAmount(line())).toBe(1000);
  });
  it('not claimable (no GSTIN): what was paid, less round-off', () => {
    expect(purchaseLineStockAmount(line({ itc_eligible: false }))).toBe(1180);
  });
  it('an older app (no basis): total_amount, as before', () => {
    expect(purchaseLineStockAmount(line({ prices_include_gst: null, round_off: null }))).toBe(1180.4);
  });
  it('Dr 1200 = stock amount + round-off on every shape', () => {
    for (const o of [{}, { itc_eligible: false }, { prices_include_gst: null }, { prices_include_gst: true },
      { cgst_amount: 0, sgst_amount: 0, igst_amount: 180 }, { round_off: -0.4, total_amount: 1179.6 }]) {
      const p = line(o);
      expect(inv(p)).toBeCloseTo(purchaseLineStockAmount(p) + (Number(p.round_off) || 0), 2);
    }
  });
});
