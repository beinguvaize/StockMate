import { describe, it, expect } from 'vitest';
import {
  ALL_STORES, buildDayLedger, dayCashFlow, varianceOf, varianceLook, dayPills, methodLabel, entryPill,
  dayLabel, closedAtLabel, historySummary, historyRows, closedDayVerdict, timeLabel,
} from './dayBookView';
import closedCases from '../../shared/fixtures/day_book_closed.json';

/**
 * buildDayLedger is the Day Book's ledger moved out of the page unchanged.
 * These pin the figures the page has always shown for one sample day, so the
 * redesign cannot shift a rupee.
 */
const D = '2026-11-26';
const at = (hm) => `${D}T${hm}:00+05:30`;
const data = (over = {}) => ({
  selectedDate: D,
  sales: [
    { id: 's1', date: D, totalAmount: 1240, paidAmount: 1240, paymentStatus: 'PAID', paymentMethod: 'CASH', created_at: at('09:12'), updated_at: at('09:12'), items: [{ name: 'Flour' }, { name: 'Salt' }] },
    { id: 's2', date: D, totalAmount: 2400, paidAmount: 0, paymentStatus: 'PENDING', paymentMethod: 'CREDIT', created_at: at('10:05'), updated_at: at('10:05'), customerInfo: { name: 'Shop A' }, items: [{ name: 'Rice' }] },
    { id: 's3', date: D, totalAmount: 1980, paidAmount: 1980, paymentStatus: 'PAID', paymentMethod: 'UPI', created_at: at('13:02'), updated_at: at('13:02'), location_id: 'L2' },
  ],
  saleReceipts: [
    { id: 't1', date: D, direction: 'IN', amount: 1240, mode: 'CASH', ref_type: 'SALE', ref_id: 's1' },
    { id: 't3', date: D, direction: 'IN', amount: 1980, mode: 'UPI', ref_type: 'SALE', ref_id: 's3', location_id: 'L2' },
  ],
  clientPayments: [{ id: 'c1', date: D, amount: 3600, payment_method: 'CASH', notes: 'November dues', created_at: at('10:40') }],
  expenses: [
    { id: 'e1', date: D, amount: 600, payment_method: 'CASH', category: 'Packing', note: 'Bags', created_at: at('14:20') },
    { id: 'e2', date: D, amount: 1200, payment_method: 'UPI', category: 'Transport', created_at: at('17:10') },
  ],
  purchases: [{ id: 'p1', date: D, total_amount: 9800, payment_type: 'BANK', created_at: at('11:30') }],
  purchaseMoney: [{ id: 'tp1', date: D, direction: 'OUT', amount: 9800, mode: 'BANK', ref_type: 'PURCHASE', ref_id: 'p1' }],
  supplierPayments: [{ id: 'sp1', date: D, amount: 2500, payment_method: 'CASH', supplier_name: 'Dairy', created_at: at('12:15') }],
  dayBook: [],
  record: { id: 'DB-1', date: D, opening_balance: 12980 },
  ...over,
});

describe('buildDayLedger — the figures the page shows', () => {
  const l = buildDayLedger(data());

  it('splits receipts into cash, bank and credit', () => {
    expect(l.cashSales).toBe(1240);
    expect(l.bankSales).toBe(1980);
    expect(l.creditSales).toBe(2400);
    expect(l.cashCollect).toBe(3600);
    expect(l.cashIn).toBe(4840);
    expect(l.bankIn).toBe(1980);
  });

  it('splits payments into the drawer and the bank', () => {
    expect(l.totalExpenses).toBe(1800);
    expect(l.cashExpenses).toBe(600);
    expect(l.bankPurchPaid).toBe(9800);
    expect(l.totalPurchPaid).toBe(12300);
    expect(l.cashOut).toBe(3100);
  });

  it('closes at opening + cash in − cash out, and the log ties out to it', () => {
    expect(l.openingBal).toBe(12980);
    expect(l.closingBal).toBe(14720);
    expect(l.entries[l.entries.length - 1].runningBalance).toBe(14720);
    expect(l.txCount).toBe(7);
    expect(l.expenseCount).toBe(2);
  });

  it('orders the log by time and leaves non-cash lines off the drawer', () => {
    expect(l.entries.map((e) => e.id)).toEqual(['s1', 's2', 'c1', 'p1', 'sp1', 's3', 'e1', 'e2']);
    const credit = l.entries.find((e) => e.id === 's2');
    expect(credit.type).toBe('CREDIT_SALE');
    expect(credit.movesCash).toBe(false);
    expect(credit.note).toBe('Rice · Paid 0 of 2400 · due 2400');
    expect(l.entries.find((e) => e.id === 'p1').movesCash).toBe(false);
    expect(l.entries.find((e) => e.id === 'sp1').title).toBe('Supplier — Dairy');
  });

  it('segments sales, expenses and sale receipts by store', () => {
    const one = buildDayLedger(data({ storeFilter: 'L2' }));
    expect(one.cashSales).toBe(0);
    expect(one.bankSales).toBe(1980);
    expect(one.sales.map((s) => s.id)).toEqual(['s3']);
    expect(one.cashCollect).toBe(3600); // collections are business-wide
    const all = buildDayLedger(data({ storeFilter: ALL_STORES }));
    expect(all.sales).toHaveLength(3);
  });

  it('carries an unopened day from the last closed count', () => {
    const l2 = buildDayLedger(data({
      record: undefined,
      dayBook: [{ id: 'x', date: '2026-11-25', is_closed: true, physical_cash: 12000, closing_balance: 12100 }],
    }));
    expect(l2.hasOpening).toBe(false);
    expect(l2.carried).toEqual({ opening: 12000, from: '2026-11-25', counted: true, moved: false });
    expect(l2.openingBal).toBe(12000);
  });

  it('reads the closed state and the saved count from the day_book row', () => {
    const l3 = buildDayLedger(data({ record: { id: 'DB-1', opening_balance: 100, is_closed: true, closed_at: '2026-11-26T16:12:00Z', physical_cash: 50, variance: -2 } }));
    expect(l3.isLocked).toBe(true);
    expect(l3.savedPhysicalCash).toBe(50);
    expect(l3.savedVariance).toBe(-2);
  });
});

describe('display helpers', () => {
  it('variance and its words', () => {
    expect(varianceOf('', 100)).toBeNull();
    expect(varianceOf('24300', 24380)).toBe(-80);
    expect(varianceLook(-80)).toEqual({ tone: 'bad', label: 'Cash Short', exact: false });
    expect(varianceLook(5).label).toBe('Cash Over');
    expect(varianceLook(5, { surplusWord: 'Cash Surplus' }).label).toBe('Cash Surplus');
    expect(varianceLook(0.004).exact).toBe(true);
  });

  it('day pills', () => {
    expect(dayPills({ isLocked: true, hasOpening: true, isFuture: false })).toEqual([{ tone: 'good', label: 'Closed' }]);
    expect(dayPills({ isLocked: false, hasOpening: false, isFuture: false })[0].label).toBe('Opening not set');
    expect(dayPills({ isLocked: false, hasOpening: false, isFuture: true })).toEqual([{ tone: 'neutral', label: 'Future date' }]);
  });

  it('method words keep the page mapping', () => {
    expect(methodLabel('CREDIT')).toBe('Credit');
    expect(methodLabel('upi')).toBe('UPI');
    expect(methodLabel('NEFT')).toBe('Bank');
    expect(methodLabel('CASH')).toBe('Cash');
    expect(methodLabel('')).toBe('Cash');
  });

  it('type pills', () => {
    expect(entryPill({ type: 'CREDIT_SALE', category: 'Sale' })).toEqual({ tone: 'info', label: 'Credit' });
    expect(entryPill({ type: 'INCOME', category: 'Collection' }).tone).toBe('good');
    expect(entryPill({ type: 'EXPENSE', category: 'Transport' })).toEqual({ tone: 'bad', label: 'Transport' });
  });

  it('dates and times in the shop day', () => {
    expect(dayLabel('2026-11-26')).toBe('Thu 26 Nov 2026');
    expect(dayLabel('2026-11-26', { year: false })).toBe('Thu 26 Nov');
    expect(dayLabel('')).toBe('');
    expect(timeLabel('2026-11-26T03:42:00Z')).toMatch(/9:12\s?am/i);
    expect(timeLabel('2026-11-26')).toBe('');
    expect(closedAtLabel('2026-11-25T16:12:00Z')).toMatch(/^25 Nov 2026, 9:42\s?pm$/i);
    expect(closedAtLabel(null)).toBe('');
  });
});

describe('history', () => {
  const rows = [
    { id: 'a', date: '2026-11-24', opening_balance: 9120, total_sales: 17200, total_expenses: 6900, closing_balance: 10450, variance: -40, is_closed: true, closed_at: '2026-11-24T16:00:00Z' },
    { id: 'b', date: '2026-11-26', opening_balance: 12980, is_closed: false },
    { id: 'c', date: '2026-11-25', opening_balance: 10450, total_sales: 15800, total_expenses: 7300, closing_balance: 12980, variance: 0, is_closed: true },
  ];

  it('sums the strip as before', () => {
    expect(historySummary(rows)).toEqual({ totalDays: 3, closedDays: 2, totalSales: 33000, totalExp: 14200, net: 18800, discrepDays: 1, shortDays: 1 });
    expect(historySummary([]).totalDays).toBe(0);
  });

  it('lists newest first and leaves an open day’s missing totals empty', () => {
    const r = historyRows(rows, { today: '2026-11-26', selectedDate: '2026-11-25' });
    expect(r.map((x) => x.date)).toEqual(['2026-11-26', '2026-11-25', '2026-11-24']);
    expect(r[0]).toMatchObject({ isToday: true, isClosed: false, sales: null, net: null, closing: null, opening: 12980 });
    expect(r[1]).toMatchObject({ isSelected: true, net: 8500, hasDiscrep: false });
    expect(r[2]).toMatchObject({ variance: -40, hasDiscrep: true });
    expect(r[2].closedAt).toMatch(/^24 Nov, 9:30\s?pm$/i);
  });
});

describe('day book: a later collection reversed (20270230) is its own money-out line', () => {
  // Tester's case: 600 cash collected later on the 12th, reversed on the 17th.
  const rev = { id: 'ATX-REV-1', tenant_id: 'T', date: '2026-12-17', direction: 'OUT', amount: 600, mode: 'CASH', ref_type: 'SALE', ref_id: 'SAL-0007', note: 'Collection reversed' };
  const upiRev = { ...rev, id: 'ATX-REV-2', amount: 50, mode: 'UPI' };
  const tillCash = { id: 'ATX-S', tenant_id: 'T', date: '2026-12-17', direction: 'IN', amount: 200, mode: 'CASH', ref_type: 'SALE', ref_id: 'SAL-0009', note: 'POS sale' };
  const base = { sales: [], expenses: [], clientPayments: [], purchases: [], supplierPayments: [], clientRefunds: [], dayBook: [], selectedDate: '2026-12-17' };

  it('cash sales are not netted: the reversal sits in money out, by mode', () => {
    const f = dayCashFlow({ ...base, saleReceipts: [tillCash, rev, upiRev] });
    expect(f).toMatchObject({ cashSales: 200, bankSales: 0, cashReversed: 600, bankReversed: 50, totalReversed: 650 });
    expect(f.cashOut).toBe(600);
    expect(f.bankOut).toBe(50);
    // Ties to the cash account: +200 in, -600 out.
    expect(f.net).toBe(200 - 600);
  });

  it('is a line in the log, counted, slate pill, and the running balance ends at the closing', () => {
    const d = buildDayLedger({ ...base, saleReceipts: [rev] });
    const line = d.entries.find(e => e.type === 'REVERSAL');
    expect([line.title, line.amount, line.method]).toEqual(['Collection reversed', 600, 'CASH']);
    expect(line.note).toMatch(/0007 · taken back off the bill/);
    expect(entryPill(line)).toEqual({ tone: 'out', label: 'Reversed' });
    expect(d.txCount).toBe(1);
    expect(d.cashSales).toBe(0);
    expect(d.closingBal).toBe(-600);
    expect(d.entries[d.entries.length - 1].runningBalance).toBe(d.closingBal);
  });

  it('another OUT on a sale (a correction) still nets into sales, as before', () => {
    const other = { ...rev, id: 'ATX-X', note: 'Sale edit' };
    const f = dayCashFlow({ ...base, saleReceipts: [tillCash, other] });
    expect(f).toMatchObject({ cashSales: -400, cashReversed: 0 });
  });
});

describe('day book log: a same-day bill with a later collection reversed adds each rupee once', () => {
  // Tester's shape: bill raised today, 200 at the till, 400 collected later
  // today, 200 of that reversed. The bill now says paid 400.
  const D2 = '2026-12-17';
  const ts = (hm) => `${D2}T${hm}:00+05:30`;
  const l = buildDayLedger({
    selectedDate: D2, dayBook: [], record: { id: 'DB-2', date: D2, opening_balance: 0 },
    sales: [{ id: 'SAL-0001', date: D2, totalAmount: 1000, paidAmount: 400, paymentStatus: 'PARTIAL', paymentMethod: 'CASH', created_at: ts('09:00') }],
    saleReceipts: [
      { id: 'T1', date: D2, direction: 'IN', amount: 200, mode: 'CASH', ref_type: 'SALE', ref_id: 'SAL-0001', note: 'POS sale', created_at: ts('09:00') },
      { id: 'T2', date: D2, direction: 'IN', amount: 400, mode: 'CASH', ref_type: 'SALE', ref_id: 'SAL-0001', note: 'Collection on sale', created_at: ts('11:00') },
      { id: 'T3', date: D2, direction: 'OUT', amount: 200, mode: 'CASH', ref_type: 'SALE', ref_id: 'SAL-0001', note: 'Collection reversed', created_at: ts('12:00') },
    ],
    expenses: [], clientPayments: [], purchases: [], supplierPayments: [], clientRefunds: [],
  });
  it('the bill line is its till money; the collection and the reversal are their own lines', () => {
    expect(l.entries.map((e) => [e.title, e.amount])).toEqual([
      ['Sale (Walk-in)', 200], ['Payment received', 400], ['Collection reversed', 200],
    ]);
  });
  it('the running balance ends at the closing', () => {
    expect([l.cashSales, l.cashOut, l.closingBal]).toEqual([600, 200, 400]);
    expect(l.entries[l.entries.length - 1].runningBalance).toBe(l.closingBal);
  });
});

describe("day book log on an ordinary day (Tester run 3): every rupee once, last balance = closing", () => {
  const D3 = '2026-12-16';
  const ts = (hm) => `${D3}T${hm}:00+05:30`;
  const row = (id, ref, amount, mode, note, hm, direction = 'IN') =>
    ({ id, date: D3, direction, amount, mode, ref_type: 'SALE', ref_id: ref, note, created_at: ts(hm) });
  const day = {
    selectedDate: D3, dayBook: [], record: { id: 'DB-3', date: D3, opening_balance: 1000 },
    sales: [
      { id: 'SAL-1', date: D3, totalAmount: 500, paidAmount: 500, paymentStatus: 'PAID', paymentMethod: 'CASH', created_at: ts('09:00') },
      { id: 'SAL-2', date: D3, totalAmount: 300, paidAmount: 300, paymentStatus: 'PAID', paymentMethod: 'UPI', created_at: ts('09:30') },
      // credit bill of a client, 200 paid at the counter: booked as the client's payment CP-SAL-3
      { id: 'SAL-3', date: D3, totalAmount: 1000, paidAmount: 200, paymentStatus: 'PARTIAL', paymentMethod: 'CREDIT', shopId: 'C1', created_at: ts('10:00') },
      { id: 'SAL-4', date: D3, totalAmount: 800, paidAmount: 300, paymentStatus: 'PARTIAL', paymentMethod: 'CASH', shopId: 'C2', created_at: ts('10:30') },
      // an old-style bill with no cash-book row
      { id: 'SAL-5', date: D3, totalAmount: 150, paidAmount: 150, paymentStatus: 'PAID', paymentMethod: 'CASH', created_at: ts('11:00') },
    ],
    saleReceipts: [
      row('T1', 'SAL-1', 500, 'CASH', 'POS sale', '09:00'),
      row('T2', 'SAL-2', 300, 'UPI', 'POS sale', '09:30'),
      row('T4', 'SAL-4', 300, 'CASH', 'POS sale', '10:30'),
      row('T6', 'SAL-OLD1', 250, 'CASH', 'Collection on sale', '12:00'),
      row('T7', 'SAL-OLD2', 150, 'UPI', 'Collection on sale', '12:10'),
    ],
    clientPayments: [
      { id: 'CP-SAL-3', date: D3, amount: 200, payment_method: 'CASH', notes: 'Paid on bill SAL-3', created_at: ts('10:00') },
      { id: 'P1', date: D3, amount: 400, payment_method: 'CASH', notes: 'Receipt', created_at: ts('13:00') },
    ],
    purchases: [{ id: 'PU1', date: D3, total_amount: 600, payment_type: 'CASH', created_at: ts('14:00') }],
    purchaseMoney: [{ id: 'T8', date: D3, direction: 'OUT', amount: 600, mode: 'CASH', ref_type: 'PURCHASE', ref_id: 'PU1', created_at: ts('14:00') }],
    expenses: [{ id: 'E1', date: D3, amount: 100, payment_method: 'CASH', category: 'Tea', created_at: ts('15:00') }],
    supplierPayments: [],
    clientRefunds: [
      { id: 'RF1', date: D3, direction: 'OUT', amount: 150, mode: 'CASH', ref_type: 'CLIENT_REFUND', note: 'Refund', created_at: ts('16:00') },
      { id: 'RF2', date: D3, direction: 'OUT', amount: 90, mode: 'CREDIT', ref_type: 'CLIENT_REFUND', note: 'Refund to account', created_at: ts('16:10') },
    ],
  };
  const l = buildDayLedger(day);

  it('the totals: credit-bill counter money counted once (as the client payment)', () => {
    expect([l.cashSales, l.cashCollect, l.cashIn, l.cashOut, l.closingBal]).toEqual([1050, 600, 1650, 850, 1800]);
  });
  it('the counter money on the credit bill is one line, the client payment', () => {
    expect(l.entries.filter(e => e.id === 'SAL-3-paid')).toHaveLength(0);
    expect(l.entries.filter(e => e.id === 'CP-SAL-3')).toHaveLength(1);
  });
  it('the old bill with no cash-book row shows, moves nothing, says so', () => {
    const e = l.entries.find(x => x.id === 'SAL-5');
    expect([e.amount, e.movesCash, e.note]).toEqual([150, false, 'not in the cash book']);
  });
  it('the last running balance is the closing', () => {
    expect(l.entries[l.entries.length - 1].runningBalance).toBe(l.closingBal);
  });
  it('on every subset of the day too (each line carries its own share)', () => {
    for (const drop of ['sales', 'saleReceipts', 'clientPayments', 'purchases', 'purchaseMoney', 'expenses', 'clientRefunds']) {
      const one = buildDayLedger({ ...day, [drop]: [] });
      const last = one.entries.length ? one.entries[one.entries.length - 1].runningBalance : one.openingBal;
      expect([drop, last]).toEqual([drop, one.closingBal]);
    }
  });
  it('a credit bill of no client: the counter money is shown, marked, and not in cash in or the closing', () => {
    const w = buildDayLedger({ ...day, sales: [{ id: 'SAL-9', date: D3, totalAmount: 400, paidAmount: 100, paymentStatus: 'PARTIAL', paymentMethod: 'CREDIT', created_at: ts('17:00') }],
      saleReceipts: [], clientPayments: [], purchases: [], purchaseMoney: [], expenses: [], clientRefunds: [] });
    const e = w.entries.find(x => x.id === 'SAL-9-paid');
    expect([w.cashIn, w.closingBal, e.amount, e.movesCash, w.entries[w.entries.length - 1].runningBalance]).toEqual([0, 1000, 100, false, 1000]);
    expect(e.note).toContain('not in the cash book');
  });
});

describe('F6: a named client\'s credit bill paid the same day by a receipt or another bill\'s counter money', () => {
  const D = '2026-12-16';
  const ts = (hm) => `${D}T${hm}:00+05:30`;
  const day = {
    selectedDate: D, dayBook: [], record: { id: 'DB', date: D, opening_balance: 1000 },
    sales: [
      // Z1: credit 400 for client Z, then a 150 receipt settles it the same day
      { id: 'Z1', date: D, totalAmount: 400, paidAmount: 150, paymentStatus: 'PARTIAL', paymentMethod: 'CREDIT', shopId: 'CZ', created_at: ts('09:00') },
      // K1: an older credit bill of client K, today holding 300 of another bill's counter money
      { id: 'K1', date: D, totalAmount: 900, paidAmount: 300, paymentStatus: 'PARTIAL', paymentMethod: 'CREDIT', shopId: 'CK', created_at: ts('10:00') },
    ],
    saleReceipts: [], expenses: [], purchases: [], supplierPayments: [], clientRefunds: [],
    clientPayments: [
      { id: 'RC-Z', date: D, amount: 150, payment_method: 'CASH', created_at: ts('11:00') },
      { id: 'CP-OTHER', date: D, amount: 300, payment_method: 'CASH', created_at: ts('10:00') },
    ],
  };
  const l = buildDayLedger(day);
  it('cash in is the cash account movement (450), not 900', () => {
    expect([l.cashIn, l.closingBal - l.openingBal]).toEqual([450, 450]);
  });
  it('no "Paid on credit bill" line for a client\'s bill; the client payments are the lines', () => {
    expect(l.entries.filter(e => String(e.id).endsWith('-paid'))).toHaveLength(0);
    expect(l.entries.filter(e => e.title === 'Client Collection')).toHaveLength(2);
  });
  it('last running balance == closing, and closing - opening == net movement', () => {
    expect(l.entries[l.entries.length - 1].runningBalance).toBe(l.closingBal);
  });
});

describe('F7: walk-in credit counter money has no cash-book row', () => {
  const D = '2026-12-16';
  const l = buildDayLedger({
    selectedDate: D, dayBook: [], record: { id: 'DB', date: D, opening_balance: 500 },
    sales: [{ id: 'W1', date: D, totalAmount: 400, paidAmount: 100, paymentStatus: 'PARTIAL', paymentMethod: 'CREDIT', created_at: `${D}T09:00:00+05:30` }],
    saleReceipts: [], expenses: [], purchases: [], supplierPayments: [], clientRefunds: [], clientPayments: [],
  });
  it('web closing - opening == the cash account movement (0): the line shows but does not move cash', () => {
    expect(l.closingBal - l.openingBal).toBe(0);
    const e = l.entries.find(x => x.id === 'W1-paid');
    expect([e.amount, e.cash, e.movesCash]).toEqual([100, 0, false]);
    expect(e.note).toContain('not in the cash book');
    expect(l.entries[l.entries.length - 1].runningBalance).toBe(l.closingBal);
  });
});

describe('a closed day: the difference it shows (shared with the phone)', () => {
  it.each(closedCases.cases)('$name', ({ row, book, difference, saved, closing, closingWas }) => {
    const rec = { id: 'D', date: '2026-12-10', is_closed: true, ...row };
    expect(closedDayVerdict(rec, book)).toEqual({ variance: difference, saved, closing, closingWas });
    const [h] = historyRows([rec], { bookNow: book == null ? null : { date: rec.date, closing: book } });
    expect([h.closing, h.variance]).toEqual([closing, difference]);
  });
  it('History: closed before 20270316, the book now counts for the selected day only', () => {
    const rec = (date, extra) => ({ id: date, date, is_closed: true, closing_balance: 500, physical_cash: 450, variance: -50, ...extra });
    const rows = historyRows([rec('2026-12-10'), rec('2026-12-11')], { today: '2026-12-17', selectedDate: '2026-12-10', bookNow: { date: '2026-12-10', closing: 450 } });
    const by = Object.fromEntries(rows.map(r => [r.date, [r.closing, r.variance]]));
    expect(by['2026-12-10']).toEqual([450, 0]);
    expect(by['2026-12-11']).toEqual([500, -50]);
  });
});

describe('History: location rule and summary use the same verdict', () => {
  const A = '00000000-0000-0000-0000-000000000000';
  const rec = (id, loc, extra = {}) => ({ id, date: '2026-12-10', location_id: loc, is_closed: true, closing_balance: 500, physical_cash: 450, variance: -50, ...extra });
  const recs = [rec('a', 'S1'), rec('b', 'S2'), rec('c', A)];
  const bookNow = { date: '2026-12-10', location: 'S1', closing: 450 };
  it('only this store row is recomputed', () => {
    const rows = historyRows(recs, { today: '2026-12-17', selectedDate: '2026-12-10', bookNow });
    expect(Object.fromEntries(rows.map(r => [r.key, [r.closing, r.variance]]))).toEqual({ a: [450, 0], b: [500, -50], c: [500, -50] });
  });
  it('a row with no location counts as All Stores', () => {
    const rows = historyRows([rec('x', null)], { today: '2026-12-17', selectedDate: '2026-12-10', bookNow: { ...bookNow, location: A } });
    expect([rows[0].closing, rows[0].variance]).toEqual([450, 0]);
  });
  it('an open day with a count has no closing to compare with: its row as it is', () => {
    const [r] = historyRows([rec('o', A, { is_closed: false, closing_balance: 0, variance: null })], { bookNow: { ...bookNow, location: A } });
    expect([r.closing, r.variance]).toEqual([0, null]);
  });
  it('summary tiles agree with the row: the selected day is no longer short', () => {
    const s = historySummary(recs, { bookNow });
    expect([s.discrepDays, s.shortDays]).toEqual([2, 2]);
    expect(historySummary(recs).shortDays).toBe(3);
  });
});
