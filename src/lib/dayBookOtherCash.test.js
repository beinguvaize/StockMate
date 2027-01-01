// Cash that moved the drawer outside the Day Book's other lists. The cases are
// the phone's too (mobile_app/test/daybook_other_cash_test.dart).
import { describe, it, expect } from 'vitest';
import { buildDayLedger, methodLabel } from './dayBookView';
import { otherCashRows } from './dayBook';
import fixture from '../../shared/fixtures/day_book_other_cash.json';

const lists = (rows, on) => {
  const day = (list) => (list || []).filter((r) => on(r.date));
  const cashBook = (type) => day(rows.account_transactions).filter((r) => r.ref_type === type);
  return {
    expenses: day(rows.expenses), clientPayments: day(rows.client_payments), purchases: day(rows.purchases),
    supplierPayments: day(rows.supplier_payments), sales: [], saleReceipts: cashBook('SALE'),
    clientRefunds: cashBook('CLIENT_REFUND'), purchaseMoney: cashBook('PURCHASE'),
    otherCash: otherCashRows(day(rows.account_transactions), rows.accounts),
  };
};
const ledgerOf = ({ date, rows }) => buildDayLedger({
  ...lists(rows, (d) => d === date), gap: lists(rows, () => true),
  selectedDate: date, dayBook: rows.day_book, record: rows.day_book.find((d) => d.date === date),
});

describe('other cash of the day', () => {
  it.each(fixture.days.map((c) => [c.name, c]))('%s', (_, c) => {
    const l = ledgerOf(c);
    expect({
      closing: l.closingBal, otherIn: l.otherCashIn, otherOut: l.otherCashOut,
      lines: c.expect.lines && l.entries.map((e) => [e.title, e.note || null, e.amount, e.runningBalance]),
    }).toEqual(c.expect);
    if (c.bankOut !== undefined) expect([l.bankOut, l.totalExpenses]).toEqual([c.bankOut, 20]);
    expect(l.entries.at(-1)?.runningBalance ?? l.openingBal).toBe(l.closingBal);
    expect(l.cashOut - l.otherCashOut).toBe(l.cashExpenses + l.cashPurchPaid + l.cashSupPay);
    // Opened, the two lines name the same entries the log has.
    expect([l.otherIn, l.otherOut].map((x) => x.reduce((t, e) => t + e.amount, 0))).toEqual([l.otherCashIn, l.otherCashOut]);
  });
  it('the interest inside a loan payment is not called cash', () => {
    expect(methodLabel('LOAN_EMI')).toBe('Loan payment');
  });
  it('is not a sale or an expense: the close saves the same totals as before', () => {
    const l = ledgerOf(fixture.days[0]);
    expect([l.cashSales, l.cashCollect, l.totalExpenses, l.totalPurchPaid]).toEqual([0, 0, 0, 0]);
  });
});

describe('carried into a day nobody opened', () => {
  it.each(fixture.carry.map((c) => [c.name, c]))('%s', (_, c) => {
    expect(ledgerOf(c).carried).toEqual(c.expect);
  });
});
