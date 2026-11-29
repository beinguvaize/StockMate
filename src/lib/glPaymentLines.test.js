import { describe, it, expect } from 'vitest';
import { supplierPaymentGlEntry, clientPaymentGlEntry, glTxnDate } from './glPaymentLines';
import { purchaseGlLines } from './glPurchaseLines';

const balanceOf = (lines, code) =>
  Math.round(lines.filter((l) => l.accountCode === code).reduce((t, l) => t + l.credit - l.debit, 0) * 100) / 100;

describe('a supplier payment journal (gl_post_supplier_payment_row)', () => {
  it('Dr Payables / Cr Cash & Bank for the amount, on the payment date', () => {
    const e = supplierPaymentGlEntry({ id: 'SUPP-A', amount: 400, date: '2026-11-05', created_at: '2026-11-07T10:00:00Z', payment_method: 'BANK', supplier_name: 'Ravi' });
    expect(e.date).toBe('2026-11-05');
    expect(e.lines).toEqual([
      { account: 'Accounts Payable', accountCode: '2000', debit: 400, credit: 0, description: 'Supplier payment · Ravi' },
      { account: 'Cash & Bank', accountCode: '1000', debit: 0, credit: 400, description: 'Supplier payment · Ravi' },
    ]);
  });
  it('no date: the day it was created', () => {
    expect(supplierPaymentGlEntry({ amount: 10, date: null, created_at: '2026-11-07T10:00:00Z' }).date).toBe('2026-11-07');
  });
  it('a deleted payment (deleted, edited away, advance used up) posts nothing', () => {
    expect(supplierPaymentGlEntry({ amount: 250, date: '2026-11-05', deleted_at: '2026-11-06T00:00:00Z' })).toBeNull();
  });
  it('a zero amount posts nothing', () => {
    expect(supplierPaymentGlEntry({ amount: 0, date: '2026-11-05' })).toBeNull();
  });
  it('a credit-note offset posts like any payment, as the server posts it', () => {
    const e = supplierPaymentGlEntry({ amount: 50, date: '2026-11-05', payment_method: 'CREDIT_NOTE' });
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['2000', 50, 0], ['1000', 0, 50]]);
    expect(e.lines[0].description).toBe('Supplier payment (credit-note offset)');
  });
  it('-PAY, -REST, -APPn and FIFO slices each post once, for their own amount', () => {
    const rows = ['P1-PAY', 'P2-REST', 'ADV-APP0', 'SUPP-X-1'].map((id) => ({ id, amount: 100, date: '2026-11-05' }));
    const lines = rows.flatMap((r) => supplierPaymentGlEntry(r).lines);
    expect(balanceOf(lines, '2000')).toBe(-400);
    expect(balanceOf(lines, '1000')).toBe(400);
  });
});

describe('a client payment journal (gl_post_client_payment_row)', () => {
  it('Dr Cash & Bank / Cr Receivables', () => {
    const e = clientPaymentGlEntry({ amount: 700, date: '2026-11-03T09:00:00', created_at: '2026-11-04T00:00:00Z' });
    expect(e.date).toBe('2026-11-03');
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['1000', 700, 0], ['1100', 0, 700]]);
  });
  it('an empty or unreadable date falls back to created_at, as gl_txn_date does', () => {
    expect(glTxnDate('', '2026-11-04T00:00:00Z')).toBe('2026-11-04');
    expect(glTxnDate('31/11/2026', '2026-11-04T00:00:00Z')).toBe('2026-11-04');
    expect(glTxnDate('2026-02-30', '2026-11-04T00:00:00Z')).toBe('2026-11-04');
  });
  it('deleted or zero posts nothing', () => {
    expect(clientPaymentGlEntry({ amount: 700, deleted_at: 'x' })).toBeNull();
    expect(clientPaymentGlEntry({ amount: 0 })).toBeNull();
  });
});

describe('tie-out: Payables = credit purchases - supplier payments', () => {
  // Hand-worked:
  //   PUR-1 credit  1,000   Cr 2000 1,000
  //   PUR-2 credit    500   Cr 2000   500
  //   PUR-3 cash      300   Cr 1000   300 (never touches Payables)
  //   SUPP-A   400 against PUR-1        Dr 2000 400
  //   SUPP-B   100 advance (on account) Dr 2000 100
  //   SUPP-C   250 deleted              nothing
  //   SUPP-D     0                      nothing
  //   SUPP-E    50 credit-note offset   Dr 2000  50
  //   Payables  = 1,500 - (400 + 100 + 50) = 950 credit
  //   Cash      = -(300 + 550) = 850 credit
  const purchases = [
    { id: 'PUR-1', total_amount: 1000, payment_type: 'CREDIT' },
    { id: 'PUR-2', total_amount: 500, payment_type: 'UDHAAR' },
    { id: 'PUR-3', total_amount: 300, payment_type: 'CASH' },
  ];
  const payments = [
    { id: 'SUPP-A', amount: 400, date: '2026-11-05', purchase_id: 'PUR-1', payment_method: 'CASH' },
    { id: 'SUPP-B', amount: 100, date: '2026-11-06', purchase_id: null, payment_method: 'UPI' },
    { id: 'SUPP-C', amount: 250, date: '2026-11-06', deleted_at: '2026-11-07T00:00:00Z' },
    { id: 'SUPP-D', amount: 0, date: '2026-11-06' },
    { id: 'SUPP-E', amount: 50, date: '2026-11-08', payment_method: 'CREDIT_NOTE' },
  ];
  const lines = [
    ...purchases.flatMap((p) => purchaseGlLines(p)),
    ...payments.map(supplierPaymentGlEntry).filter(Boolean).flatMap((e) => e.lines),
  ];

  it('Payables reads 950', () => {
    expect(balanceOf(lines, '2000')).toBe(950);
  });
  it('Cash & Bank is credited 850 (300 paid at the bill + 550 paid later)', () => {
    expect(balanceOf(lines, '1000')).toBe(850);
  });
  it('the ledger still balances', () => {
    const dr = lines.reduce((t, l) => t + l.debit, 0);
    const cr = lines.reduce((t, l) => t + l.credit, 0);
    expect(Math.round((dr - cr) * 100)).toBe(0);
  });
});
