// The opening offered for a day nobody opened, and the cash paid for
// purchases. The cases are the phone's too (mobile_app/test/daybook_carry_test.dart).
import { describe, it, expect } from 'vitest';
import { buildDayLedger, carriedLabel } from './dayBookView';
import fixture from '../../shared/fixtures/day_book_carry.json';

/** The lists the page gets from the server's rows. Refunds are read from the cash book. */
const lists = (rows, on) => {
  const day = (list) => (list || []).filter((r) => on(r.date));
  const cashBook = (type) => day(rows.account_transactions).filter((r) => r.ref_type === type);
  return {
    expenses: day(rows.expenses), clientPayments: day(rows.client_payments), purchases: day(rows.purchases),
    supplierPayments: day(rows.supplier_payments), sales: [], saleReceipts: cashBook('SALE'),
    clientRefunds: cashBook('CLIENT_REFUND'), purchaseMoney: cashBook('PURCHASE'),
  };
};
const ledgerOf = ({ date, rows }) => buildDayLedger({
  ...lists(rows, (d) => d === date), gap: lists(rows, () => true),
  selectedDate: date, dayBook: rows.day_book, record: rows.day_book.find((d) => d.date === date),
});

describe('the opening offered', () => {
  it.each(fixture.carry.map((c) => [c.name, c]))('%s', (_, c) => {
    const l = ledgerOf(c);
    expect(l.carried).toEqual(c.expect);
    expect(l.openingBal).toBe(c.expect?.opening ?? 0);
  });
  it('is named for what it is', () => {
    expect([{ counted: true, moved: true }, { counted: true, moved: false }, { counted: false, moved: false }].map(carriedLabel))
      .toEqual(['Use the cash carried forward', 'Use the last count', 'Use the last closing']);
  });
});

describe('cash paid for purchases', () => {
  it.each(fixture.days.map((c) => [c.name, c]))('%s', (_, c) => {
    const l = ledgerOf(c);
    expect({
      closing: l.closingBal, cashPurchases: l.cashPurchPaid, bankPurchases: l.bankPurchPaid,
      lines: l.entries.map((e) => [e.amount, e.runningBalance]),
    }).toEqual(c.expect);
  });
  it('the lines say what they are', () => {
    const words = (name) => ledgerOf(fixture.days.find((d) => d.name === name)).entries.map((e) => [e.title, e.method, e.note]);
    expect(words('a credit purchase of 100, 40 paid now'))
      .toEqual([['Purchase Payment', 'CREDIT', 'Supplier payment'], ['Paid on credit purchase', 'CASH', 'Supplier payment']]);
    expect(words('a cash purchase of 100, 40 paid')).toEqual([['Purchase Payment', 'CASH', 'Paid 40 of 100']]);
    expect(words('a cash purchase with no cash-book row: shown, moves nothing')).toEqual([['Purchase Payment', 'CASH', 'not in the cash book']]);
  });
});
