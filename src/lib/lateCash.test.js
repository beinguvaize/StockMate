// Cash that reached the books after its day was closed. The cases are the
// phone's too (mobile_app/test/daybook_late_cash_test.dart).
import { describe, it, expect } from 'vitest';
import { countWords, explainedBy, lateWords } from './lateCash';
import { buildDayLedger } from './dayBookView';
import { refusedBetweenWords } from './dayBetweenQueue';
import fixture from '../../shared/fixtures/day_book_late_cash.json';

const says = { money: (n) => `₹${n}`, day: (d) => d };

describe('late cash in the day\'s figures', () => {
  const lists = { sales: [], clientPayments: [], purchases: [], supplierPayments: [], saleReceipts: [] };
  const ledger = ({ date, late, rows }, more) => buildDayLedger({
    ...lists, expenses: rows.expenses, selectedDate: date, dayBook: rows.day_book, record: rows.day_book.find((d) => d.date === date),
    late: late === 'no function' ? null : late, ...more,
  });
  it.each(fixture.days.map((c) => [c.name, c]))('%s', (_, c) => {
    const l = ledger(c);
    expect({ lateCash: l.lateCash, opening: l.openingBal, closing: l.closingBal, running: l.entries.map((e) => e.runningBalance) }).toEqual(c.expect);
  });
  it('a day nobody opened: beside the cash carried, and nothing where that cannot be shown', () => {
    const c = { ...fixture.days[0], rows: { ...fixture.days[0].rows, day_book: fixture.days[0].rows.day_book.slice(1) } };
    expect([ledger(c).openingBal, ledger(c).closingBal]).toEqual([1200, 1370.1]);
    expect(ledger(c, { noCarry: true }).lateCash).toBe(0);
  });
});

describe('the words', () => {
  it.each(fixture.words.map((c) => [c.name, c]))('%s', (_, { late, last: [variance, physical_cash], lastLate, opening, carried, locked, diff, line, count }) => {
    const typed = opening !== null && opening !== carried;
    const e = explainedBy(late, { date: 'D1', variance, physical_cash, late_cash: lastLate }, typed);
    expect([lateWords(late, e, { ...says, typed, locked }), countWords(diff, late, e, says)]).toEqual([line, count]);
  });
  it('no closed day before', () => { expect(explainedBy(200, undefined)).toBeNull(); });
  it('never that nothing is missing', () => {
    for (const { line, count } of fixture.words) expect(`${line} ${count}`).not.toMatch(/missing|was right/);
  });
});

// The cases with an older server are in DayBook.billsWaiting.test.jsx.
describe('entries refused on a day nobody closed, and a server that adds them later', () => {
  const on = { date: '2026-12-02', name: ['bill', 'bills'], total: 500 };
  const words = (cash, opening, kept = true) => refusedBetweenWords([{ ...on, cash }], { opening, carried: 1000, kept, money: says.money }).replace(/^.*nobody closed\./, '');
  const LATER = ' Do not count the ₹500 cash: once sent again, it is added to the next day by itself.';
  it('neither the opening nor the count may have their cash', () => {
    expect(words(500, 1000)).toBe(` Its cash is not in this day's opening.${LATER}`);
    expect(words(500, 1500)).toBe(` Its cash is in this day's opening already: press Cancel, take ₹500 off the opening and save it, then close.${LATER}`);
    expect(words(500, 1200)).toBe(` If this day's opening was counted with its cash, press Cancel, take ₹500 off the opening and save it, then close.${LATER}`);
  });
  it('paid out', () => {
    expect(words(-500, 500)).toBe(" Its cash is in this day's opening already: press Cancel, add ₹500 to the opening and save it, then close. Count the ₹500 paid out as if it were still there: once sent again, it is taken off the next day by itself.");
  });
  it('not known which server it is: only named', () => { expect(words(500, 1000, null)).toBe(''); });
});
