import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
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

// A write that arrives after the void can put the payment status back.
describe('a bill voided, whichever of its fields says so', () => {
  for (const [what, over] of [
    ['voided_at, payment status PENDING', { voided_at: `${D}T10:00:00Z`, paymentStatus: 'PENDING', status: 'COMPLETED' }],
    ['status alone', { status: 'VOIDED', paymentStatus: 'UNPAID' }],
  ]) {
    it(`${what}: not a credit sale, no line, not in the match list`, () => {
      for (const paymentMethod of ['CREDIT', 'UPI']) {
        const l = build([bill({ ...over, paymentMethod })]);
        expect(shown(l)).toEqual(nothing);
        expect(l.sales).toEqual([]);
      }
    });
  }
  it('a live bill still counts', () => {
    expect(shown(build([bill({ paymentStatus: 'UNPAID', status: 'COMPLETED', voided_at: null })])).creditSales).toBe(500);
  });
  it('the Day Book reads those fields', () => {
    expect(readFileSync('src/hooks/useDayBookData.js', 'utf8')).toMatch(/SEL_SALES\s*= '[^']*\bstatus, voided_at\b/);
  });
});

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

  it('marks every log line of a voided bill whose money the cash book holds, and no other', () => {
    const row = (id, over) => ({ id, ref_id: 'SAL-1', date: D, direction: 'IN', mode: 'CASH', amount: 100, note: 'POS sale', created_at: `${D}T09:00:00Z`, ...over });
    const rows = [
      row('T1'), row('T2', { note: 'Collection on sale' }),
      row('T3', { note: 'Collection reversed', direction: 'OUT' }),
      row('T4', { ref_id: 'SAL-2' }),
    ];
    const l = build([bill({ paymentMethod: 'CASH', paidAmount: 100 }), bill({ id: 'SAL-2', paymentMethod: 'CASH', paidAmount: 100, paymentStatus: 'PAID' })], {
      saleReceipts: rows,
      expenses: [{ id: 'E1', date: D, amount: 10, payment_method: 'CASH', created_at: `${D}T12:00:00Z` }],
    });
    expect(Object.fromEntries(l.entries.map(e => [e.id, !!e.voided])))
      .toEqual({ 'SAL-1': true, T2: true, T3: true, 'SAL-2': false, E1: false });
    expect([l.cashIn, l.cashOut]).toEqual([300, 110]);
  });

  it('a voided, part-paid bill says what was paid, and no due', () => {
    const l = build([bill({ paymentMethod: 'CASH', paidAmount: 300, totalAmount: 800, items: [{ name: 'Flour' }] })], {
      saleReceipts: [{ id: 'T1', ref_id: 'SAL-1', date: D, direction: 'IN', mode: 'CASH', amount: 300, note: 'POS sale' }],
    });
    expect(l.entries.map(e => e.note)).toEqual(['Flour · Paid 300 of 800']);
  });
  it('marks a later collection on a bill voided on an earlier day, and changes no figure', () => {
    const rows = { saleReceipts: [{ id: 'T9', ref_id: 'SAL-OLD', date: D, direction: 'IN', mode: 'CASH', amount: 70, note: 'Collection on sale' }] };
    const plain = build([], rows);
    const l = build([], { ...rows, voidedBillIds: ['SAL-OLD'] });
    expect(l.entries.map(e => [e.id, !!e.voided])).toEqual([['T9', true]]);
    expect([l.cashSales, l.cashIn, l.closingBal, l.creditSales]).toEqual([plain.cashSales, plain.cashIn, plain.closingBal, plain.creditSales]);
  });
});
