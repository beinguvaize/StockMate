import { describe, it, expect } from 'vitest';
import { buildDayLedger } from './dayBookView';

// Made-up figures. Rows as the server leaves them after void_sale: statuses
// VOIDED, paidAmount untouched, deleted_at empty.
const D = '2026-12-20';
const bill = (over) => ({
  id: 'SAL-1', date: D, totalAmount: 500, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'VOIDED',
  deleted_at: null, shopId: 'CL-1', created_at: `${D}T09:00:00Z`, updated_at: `${D}T10:00:00Z`, ...over,
});
const build = (sales, rest = {}) => buildDayLedger({
  sales, saleReceipts: [], expenses: [], clientPayments: [], purchases: [], supplierPayments: [],
  dayBook: [], selectedDate: D, ...rest,
});
const shown = (l) => ({ creditSales: l.creditSales, cashIn: l.cashIn, closing: l.closingBal, lines: l.entries.map(e => [e.id, e.amount]) });
const nothing = { creditSales: 0, cashIn: 0, closing: 0, lines: [] };

describe('a voided bill on the Day Book', () => {
  it('a credit bill is not a credit sale and has no line', () => {
    expect(shown(build([bill()]))).toEqual(nothing);
  });
  it('a UPI bill voided before any money came has no line and nothing owed', () => {
    expect(shown(build([bill({ paymentMethod: 'UPI' })]))).toEqual(nothing);
  });
  it('counter money on a walk-in credit bill is not shown once voided', () => {
    expect(shown(build([bill({ shopId: null, paidAmount: 100 })]))).toEqual(nothing);
  });
  it('money taken on a client credit bill stays as their payment', () => {
    const l = build([bill({ paidAmount: 100 })], {
      clientPayments: [{ id: 'CP-SAL-1', date: D, amount: 100, payment_method: 'CASH', created_at: `${D}T09:00:00Z` }],
    });
    expect(shown(l)).toEqual({ creditSales: 0, cashIn: 100, closing: 100, lines: [['CP-SAL-1', 100]] });
  });
  // The server still keeps a voided cash bill's cash-book row (to be fixed
  // there). While it does, the Day Book shows it, as Cash & Bank does.
  it('money the cash book still holds for a voided bill is not hidden', () => {
    const l = build([bill({ paymentMethod: 'CASH', paidAmount: 500 })], {
      saleReceipts: [{ id: 'ATX-1', ref_id: 'SAL-1', date: D, direction: 'IN', mode: 'CASH', amount: 500, note: 'POS sale' }],
    });
    expect(shown(l)).toEqual({ creditSales: 0, cashIn: 500, closing: 500, lines: [['SAL-1', 500]] });
  });

  // ledger.sales is what Bank Reconciliation builds its match list from.
  it('the match list leaves out a voided UPI or bank bill the cash book has no row for', () => {
    for (const paymentMethod of ['UPI', 'BANK']) {
      expect(build([bill({ paymentMethod })]).sales).toEqual([]);
    }
  });
  it('and keeps one the cash book still holds a row for', () => {
    const l = build([bill({ paymentMethod: 'UPI', paidAmount: 500 })], {
      saleReceipts: [{ id: 'ATX-1', ref_id: 'SAL-1', date: D, direction: 'IN', mode: 'UPI', amount: 500, note: 'POS sale' }],
    });
    expect(l.sales.map(s => s.id)).toEqual(['SAL-1']);
  });
});
