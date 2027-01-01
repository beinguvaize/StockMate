import React from 'react';
import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  ALL_STORES, shiftDay, shopDayOf, dayCashFlow, carriedOpeningFor, buildDayLedger,
} from './dayBookView';

globalThis.React = React;
const { default: DailyLedgerDetail } = await import('../components/reports/DailyLedgerDetail.jsx');

// ── 1. Day stepping on shop calendar dates ──────────────────────────────────
describe('shiftDay — Previous / Next move exactly one shop day', () => {
  // The page's former stepper, kept here only to prove the test sees the bug.
  const oldAddDays = (s, n) => { const d = new Date(s + 'T00:00:00'); d.setDate(d.getDate() + n); return d.toISOString().slice(0, 10); };

  it('the old stepper is broken in India (vitest runs in Asia/Kolkata)', () => {
    expect(oldAddDays('2026-11-28', 1)).toBe('2026-11-28');  // Next stood still
    expect(oldAddDays('2026-11-28', -1)).toBe('2026-11-26'); // Previous skipped a day
  });

  it('steps one calendar day either way, across month, year and leap day', () => {
    expect(shiftDay('2026-11-28', 1)).toBe('2026-11-29');
    expect(shiftDay('2026-11-28', -1)).toBe('2026-11-27');
    expect(shiftDay('2026-11-30', 1)).toBe('2026-12-01');
    expect(shiftDay('2026-12-31', 1)).toBe('2027-01-01');
    expect(shiftDay('2027-01-01', -1)).toBe('2026-12-31');
    expect(shiftDay('2028-02-28', 1)).toBe('2028-02-29');
    expect(shiftDay('2028-03-01', -1)).toBe('2028-02-29');
  });

  it('from the shop day of an explicit instant, in India (east of UTC)', () => {
    // 00:30 IST on 28 Nov is still 27 Nov in UTC.
    const today = shopDayOf('2026-11-27T19:00:00Z', 'Asia/Kolkata');
    expect(today).toBe('2026-11-28');
    expect(shiftDay(today, -1)).toBe('2026-11-27');
    expect(shiftDay(shiftDay(today, -1), 1)).toBe(today);
  });

  it('from the shop day of an explicit instant, in a negative-offset zone', () => {
    // 22:00 in Halifax (UTC−4) on 27 Nov is already 28 Nov in UTC.
    const today = shopDayOf('2026-11-28T02:00:00Z', 'America/Halifax');
    expect(today).toBe('2026-11-27');
    expect(shiftDay(today, 1)).toBe('2026-11-28');
    expect(shiftDay(today, -1)).toBe('2026-11-26');
  });

  it('does not depend on the process time zone', () => {
    const prev = process.env.TZ;
    try {
      for (const tz of ['America/Los_Angeles', 'Pacific/Kiritimati', 'UTC', 'Asia/Kolkata']) {
        process.env.TZ = tz;
        expect(shiftDay('2026-11-28', 1)).toBe('2026-11-29');
        expect(shiftDay('2026-11-28', -1)).toBe('2026-11-27');
      }
    } finally { process.env.TZ = prev; }
  });
});

// ── 2. Carried opening adds every day in between ────────────────────────────
describe('carriedOpeningFor — last count + every day since', () => {
  const closed = { id: 'DB-20', date: '2026-11-20', is_closed: true, physical_cash: 5000, closing_balance: 4990 };
  const rows = {
    // 21st: cash sale 1000 (ledger), cash expense 200 → +800
    sales: [{ id: 's21', date: '2026-11-21', totalAmount: 1000, paymentMethod: 'CASH', paymentStatus: 'PAID' }],
    saleReceipts: [
      { id: 't21', date: '2026-11-21', direction: 'IN', amount: 1000, mode: 'CASH' },
      { id: 't22', date: '2026-11-22', direction: 'IN', amount: 700, mode: 'UPI' }, // bank: no effect
    ],
    expenses: [{ id: 'e21', date: '2026-11-21', amount: 200, payment_method: 'CASH' }],
    // 23rd: cash collection 300, cash supplier payment 1000 → −700
    clientPayments: [{ id: 'c23', date: '2026-11-23', amount: 300, payment_method: 'CASH' }],
    supplierPayments: [{ id: 'sp23', date: '2026-11-23', amount: 1000, payment_method: 'CASH' }],
    // a bank purchase never moves the drawer
    purchaseMoney: [{ id: 'p22', date: '2026-11-22', direction: 'OUT', amount: 9000, mode: 'BANK' }],
  };

  it('replays days with no day_book row', () => {
    const r = carriedOpeningFor({ selectedDate: '2026-11-25', dayBook: [closed], ...rows });
    expect(r).toEqual({ opening: 5000 + 800 - 700, from: '2026-11-20', counted: true, moved: true });
  });

  it('equals the sum of dayCashFlow per day (one rule)', () => {
    const net = (d) => dayCashFlow({
      sales: rows.sales.filter(r => r.date === d), saleReceipts: rows.saleReceipts.filter(r => r.date === d),
      expenses: rows.expenses.filter(r => r.date === d), clientPayments: rows.clientPayments.filter(r => r.date === d),
      supplierPayments: rows.supplierPayments.filter(r => r.date === d), purchaseMoney: rows.purchaseMoney.filter(r => r.date === d),
    }).net;
    const r = carriedOpeningFor({ selectedDate: '2026-11-25', dayBook: [closed], ...rows });
    expect(r.opening).toBe(5000 + net('2026-11-21') + net('2026-11-22') + net('2026-11-23'));
  });

  it('ignores the anchor day, the target day and later days', () => {
    const extra = {
      ...rows,
      expenses: [...rows.expenses,
        { id: 'x20', date: '2026-11-20', amount: 999, payment_method: 'CASH' },
        { id: 'x25', date: '2026-11-25', amount: 999, payment_method: 'CASH' },
        { id: 'x26', date: '2026-11-26', amount: 999, payment_method: 'CASH' }],
    };
    expect(carriedOpeningFor({ selectedDate: '2026-11-25', dayBook: [closed], ...extra }).opening).toBe(5100);
  });

  it('anchors on this store\'s drawer only', () => {
    const other = { id: 'DB-24', date: '2026-11-24', is_closed: true, physical_cash: 1, location_id: 'L2' };
    expect(carriedOpeningFor({ selectedDate: '2026-11-25', dayBook: [closed, other], ...rows }).from).toBe('2026-11-20');
    expect(carriedOpeningFor({ selectedDate: '2026-11-25', dayBook: [closed, other], storeFilter: 'L2' }).from).toBe('2026-11-24');
  });

  it('is null when the drawer was never closed', () => {
    expect(carriedOpeningFor({ selectedDate: '2026-11-25', dayBook: [], ...rows })).toBeNull();
  });

  it('feeds the page: an unopened day opens at the carried figure', () => {
    const l = buildDayLedger({ selectedDate: '2026-11-25', dayBook: [closed], record: null, gap: rows });
    expect(l.openingBal).toBe(5100);
    expect(l.carried.from).toBe('2026-11-20');
  });
});

// ── 3. The report counts only cash as cash ──────────────────────────────────
describe('Daily Financial Ledger report', () => {
  const D = '2026-11-26';
  const ledger = buildDayLedger({
    selectedDate: D, storeFilter: ALL_STORES,
    record: { id: 'DB-1', date: D, opening_balance: 1000 },
    sales: [
      { id: 'cash', date: D, totalAmount: 500, paidAmount: 500, paymentStatus: 'PAID', paymentMethod: 'CASH', created_at: `${D}T09:00:00+05:30` },
      { id: 'upi', date: D, totalAmount: 7000, paidAmount: 7000, paymentStatus: 'PAID', paymentMethod: 'UPI', created_at: `${D}T10:00:00+05:30` },
      { id: 'cred', date: D, totalAmount: 9000, paidAmount: 0, paymentStatus: 'PENDING', paymentMethod: 'CREDIT', created_at: `${D}T11:00:00+05:30` },
    ],
    saleReceipts: [
      { id: 't1', date: D, direction: 'IN', amount: 500, mode: 'CASH' },
      { id: 't2', date: D, direction: 'IN', amount: 7000, mode: 'UPI' },
    ],
    clientPayments: [{ id: 'c1', date: D, amount: 250, payment_method: 'CASH' }],
    expenses: [{ id: 'e1', date: D, amount: 100, payment_method: 'CASH', category: 'Tea' }],
  });

  it('cash in is cash sales + cash receipts; bank and credit stay out', () => {
    expect(ledger.cashIn).toBe(750);
    expect(ledger.bankIn).toBe(7000);
    expect(ledger.creditSales).toBe(9000);
    expect(ledger.closingBal).toBe(1000 + 750 - 100);
  });

  const html = renderToStaticMarkup(<DailyLedgerDetail date={D} ledger={ledger} businessProfile={{ currencySymbol: '₹' }} onClose={() => {}} />);

  it('shows those figures, with bank/UPI and credit on their own lines', () => {
    expect(html).toContain('Cash In');
    expect(html).toContain('₹750.00');
    expect(html).toContain('₹7,000.00');
    expect(html).toContain('₹9,000.00');
    expect(html).toContain('₹1,650.00');
    // The old sheet called 7,500 of sales "cash" and closed at 1000+16500−100.
    expect(html).not.toContain('₹7,500.00');
    expect(html).not.toContain('₹17,400.00');
  });

  it('prints the sheet, not the page behind it', () => {
    const root = /<div[^>]*role="dialog"[^>]*>/.exec(html)[0];
    expect(root).toContain('print-sheet');
    expect(root).not.toContain('no-print');
    const css = readFileSync(join(process.cwd(), 'src', 'index.css'), 'utf8');
    expect(css).toContain('body:has(> .print-sheet) > :not(.print-sheet)');
  });
});

describe('the printed Daily Financial Ledger', () => {
  it('says "Voided" beside the line of a voided bill, and only there', () => {
    const line = (id, over) => ({ id, type: 'INCOME', category: 'Sale', title: 'Sale (Walk-in)', method: 'CASH', amount: 100, cash: 100, movesCash: true, runningBalance: 100, createdAt: '2026-12-10T09:00:00Z', ...over });
    const html = renderToStaticMarkup(<DailyLedgerDetail date="2026-12-10" ledger={{ entries: [line('a', { voided: true }), line('b')] }} onClose={() => {}} />);
    expect(html.match(/Voided/g)).toHaveLength(1);
  });
});
