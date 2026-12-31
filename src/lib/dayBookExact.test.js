import { describe, it, expect } from 'vitest';
import { buildDayLedger, dayCashFlow, historyRows, historySummary, varianceOf } from './dayBookView';

/**
 * Plain amounts added as binary numbers miss by a hair: 0.3 - (0.1 + 0.2) is
 * just below 0. A day that ends on exactly 0 was then a "Cash deficit", and
 * Close Day saved that figure.
 */
const D = '2026-11-26';
const cash = (id, amount, date = D) => ({ id, date, amount, payment_method: 'CASH', created_at: `${date}T10:00:00+05:30` });
const day = (over) => buildDayLedger({ selectedDate: D, ...over });
const spent = (...amounts) => amounts.map((a, i) => cash(`e${i}`, a));
const HAIR = -1.1e-16;

describe('a Day Book day is exact to the paisa', () => {
  it('opened with 0.30, spent 0.10 and 0.20: closes on 0, no deficit', () => {
    const l = day({ record: { id: 'DB', opening_balance: 0.3 }, expenses: spent(0.1, 0.2) });
    expect(0.3 - (0.1 + 0.2)).toBeLessThan(0);   // the hair
    expect(l.closingBal).toBe(0);
    expect(l.entries.at(-1).runningBalance).toBe(0);
  });
  it('opened with 100.10, sold 200.20, spent 300.30: 0 today, 0 saved, 0 tomorrow', () => {
    const sale = { id: 's', date: D, totalAmount: 200.2, paidAmount: 200.2, paymentStatus: 'PAID', paymentMethod: 'CASH' };
    const l = day({
      record: { id: 'DB', opening_balance: 100.1 }, expenses: spent(300.3), sales: [sale],
      saleReceipts: [{ id: 'r', date: D, amount: 200.2, mode: 'CASH', direction: 'IN', ref_type: 'SALE', ref_id: 's' }],
    });
    const noise = 100.1 + 200.2 - 300.3;
    expect(noise).toBeLessThan(0);
    expect([l.cashIn, l.cashOut, l.closingBal]).toEqual([200.2, 300.3, 0]);
    // The next day, after a day already saved with the noise in it.
    const saved = { id: 'a', date: '2026-11-25', is_closed: true, closing_balance: noise };
    const next = day({ dayBook: [saved], gap: {} });
    expect([next.openingBal, next.closingBal]).toEqual([0, 0]);
    expect(Object.is(next.openingBal, -0)).toBe(false);
  });
  it('every total is the figure shown', () => {
    const l = day({
      record: { id: 'DB', opening_balance: 0 },
      clientPayments: [cash('c1', 0.1), cash('c2', 0.2)], expenses: spent(0.1, 0.2),
      sales: [{ id: 's', date: D, totalAmount: 300.3, paidAmount: 200.1, paymentStatus: 'PARTIAL', paymentMethod: 'CASH' }],
    });
    expect([l.cashIn, l.cashCollect, l.totalReceipts, l.cashOut, l.cashExpenses, l.totalExpenses, l.totalPayments]).toEqual(Array(7).fill(0.3));
    expect([l.closingBal, l.creditSales]).toEqual([0, 100.2]);
    expect(l.entries.find((e) => e.id === 's').note).toContain('Paid 200.1 of 300.3 · due 100.2');
  });
  it('sale money and money taken back off a bill', () => {
    const row = (id, amount, over) => ({ id, date: D, amount, mode: 'CASH', direction: 'IN', ref_type: 'SALE', ref_id: id, ...over });
    const back = { direction: 'OUT', note: 'Collection reversed' };
    const f = dayCashFlow({ saleReceipts: [row('a', 0.1), row('b', 0.2), row('c', 0.1, back), row('d', 0.2, back)] });
    expect(f).toMatchObject({ cashSales: 0.3, cashIn: 0.3, cashReversed: 0.3, cashOut: 0.3, net: 0 });
  });
  it('a carried opening, and a day saved with the hair in it, are read clean', () => {
    const closed = { id: 'a', date: '2026-11-20', is_closed: true, closing_balance: 0.3 };
    const carried = day({ dayBook: [closed], gap: { expenses: [cash('g1', 0.1, '2026-11-21'), cash('g2', 0.2, '2026-11-21')] } });
    expect([carried.openingBal, carried.carried.opening, carried.closingBal]).toEqual([0, 0, 0]);
    const saved = { id: 'DB', date: D, is_closed: true, opening_balance: HAIR, closing_balance: HAIR, total_sales: 0.1 + 0.2, total_expenses: 0.3 };
    expect(day({ record: saved, prevRecord: saved })).toMatchObject({ openingBal: 0, closingBal: 0, prevClosing: null });
    expect(historyRows([saved])[0]).toMatchObject({ opening: 0, closing: 0, sales: 0.3, net: 0 });
    expect(historySummary([saved])).toMatchObject({ totalSales: 0.3, net: 0 });
  });
  it('one paisa short is one paisa short', () => {
    expect(day({ record: { id: 'DB', opening_balance: 0.3 }, expenses: spent(0.1, 0.21) }).closingBal).toBe(-0.01);
    expect(varianceOf('0.3', 0.1)).toBe(0.2);
    expect(varianceOf('', 0.1)).toBe(null);
  });
  it('20,000 made-up days: the closing and the last line of the log are exact', () => {
    let seed = 7; const n = (to) => { seed = (seed * 48271) % 2147483647; return seed % to; };
    const some = () => Array.from({ length: n(6) }, () => n(300000));
    for (let i = 0; i < 20000; i += 1) {
      const open = n(500000); const ins = some(); const outs = some();
      let left = open + ins.reduce((a, b) => a + b, 0) - outs.reduce((a, b) => a + b, 0);
      if (i % 2 && left > 0) { outs.push(left); left = 0; }   // these end on 0
      const l = day({ record: { id: 'DB', opening_balance: open / 100 }, clientPayments: ins.map((a, k) => cash(`c${k}`, a / 100)), expenses: outs.map((a, k) => cash(`e${k}`, a / 100)) });
      if (l.closingBal !== left / 100 || (l.entries.length && l.entries.at(-1).runningBalance !== left / 100)) throw new Error(`${open} + ${ins} - ${outs}: ${l.closingBal}, not ${left / 100}`);
    }
  });
});
