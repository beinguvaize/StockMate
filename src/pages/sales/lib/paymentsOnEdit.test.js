import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { editMetaOf } from './editMeta';
import { paymentsOnEdit } from './paymentsOnEdit';

const bill = (over) => editMetaOf({ id: 'S1', shopId: 'C1', paymentMethod: 'CREDIT', totalAmount: 500, paidAmount: 100, receipt_paid: 0, ...over });
const REST = ' If that payment was a mistake, delete it first, then edit the bill.';

describe('what the server will refuse on an edited bill, said early', () => {
  it('a credit bill with money on it, to any other method', () => {
    const words = `₹100.00 was already received on this credit bill. Keep it on Credit and record the rest with Collect payment.${REST}`;
    for (const m of ['CASH', 'UPI', 'BANK', 'CARD']) expect(paymentsOnEdit(bill(), 'C1', m)).toBe(words);
  });
  it('the client taken off or changed', () => {
    const words = `₹100.00 was already received on this credit bill. Keep the client and Credit, and record the rest with Collect payment.${REST}`;
    expect(paymentsOnEdit(bill(), 'WALKIN', 'CASH')).toBe(words);
    expect(paymentsOnEdit(bill({ receipt_paid: 100 }), 'C2', 'CASH')).toBe(words);
    expect(paymentsOnEdit(bill({ paymentMethod: 'CASH', receipt_paid: 100 }), 'WALKIN', 'CASH'))
      .toBe(`₹100.00 was already received from the client on this bill. Keep the client on it.${REST}`);
  });
  it('nothing for what the server takes', () => {
    expect(paymentsOnEdit(null, 'C1', 'CASH')).toBe('');                                       // a new bill
    expect(paymentsOnEdit(bill(), 'C1', 'CREDIT')).toBe('');
    expect(paymentsOnEdit(bill(), 'C2', 'CREDIT')).toBe('');
    expect(paymentsOnEdit(bill({ paidAmount: 0 }), 'C1', 'CASH')).toBe('');
    expect(paymentsOnEdit(bill({ receipt_paid: 100 }), 'C1', 'CASH')).toBe('');                // Collect payment
    expect(paymentsOnEdit(bill({ paymentMethod: 'CASH', receipt_paid: 100 }), 'C1', 'UPI')).toBe('');
    expect(paymentsOnEdit(bill({ paymentMethod: 'CASH' }), 'WALKIN', 'CASH')).toBe('');
    expect(paymentsOnEdit(bill({ shopId: null }), 'WALKIN', 'CASH')).toBe('');
  });
  it('payments not loaded: says nothing, the server still decides', () => {
    expect(paymentsOnEdit(bill({ receipt_paid: undefined }), 'C1', 'CASH')).toBe('');
  });
  it('the words are the server\'s', () => {
    const sql = readFileSync(join(dirname(fileURLToPath(import.meta.url)), '../../../../supabase/migrations/20270315_credit_bill_payments_guard.sql'), 'utf8');
    for (const said of [paymentsOnEdit(bill(), 'C1', 'CASH'), paymentsOnEdit(bill(), 'C2', 'CASH'), paymentsOnEdit(bill({ paymentMethod: 'CASH', receipt_paid: 100 }), 'C2', 'CASH')]) {
      expect(sql).toContain(`'${said.slice('₹100.00'.length, -REST.length)}'`);
      expect(sql).toContain(`'${REST}'`);
    }
  });
});
