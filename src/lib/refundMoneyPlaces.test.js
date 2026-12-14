import { describe, it, expect } from 'vitest';
import { buildClientStatement, closingBalance } from './clientStatement';
import { dayCashFlow, buildDayLedger, entryPill } from './dayBookView';
import { clientRefundGlEntry } from './glPaymentLines';
import { refTypeLabel } from './accountsView';

/**
 * Every place that lists money must show a refund (cash return and refund,
 * Web 3 and the notes panel). Figures are made up.
 */
const client = { id: 'C1', name: 'Test Client' };

describe('client statement: Paid back column and the Refund row (Web 3)', () => {
  const sales = [{ id: 'SAL-1', shopId: 'C1', date: '2026-12-01', totalAmount: 1000, paidAmount: 1000, paymentMethod: 'CASH', items: [] }];
  const salesReturns = [{ id: 'CRN-0001', client_id: 'C1', date: '2026-12-05', total_amount: 600, sale_id: 'SAL-1' }];
  const refunds = [
    { id: 'RFD-CRN-0001', client_id: 'C1', amount: 400, method: 'UPI', date: '2026-12-05', return_id: 'CRN-0001' },
    { id: 'RFD-gone', client_id: 'C1', amount: 50, method: 'CASH', date: '2026-12-06', deleted_at: '2026-12-07' },
    { id: 'RFD-other', client_id: 'C2', amount: 70, method: 'CASH', date: '2026-12-06' },
  ];
  const rows = buildClientStatement({ client, sales, salesReturns, refunds, includeSettled: true });
  const refundRows = rows.filter((r) => r.type === 'REFUND');

  it('one row per live refund of this client; a deleted one is gone', () => {
    expect(refundRows.map((r) => r.refundId)).toEqual(['RFD-CRN-0001']);
  });
  it('the refund sits in Paid back, not in Billed or Paid', () => {
    expect(refundRows[0]).toMatchObject({ paidBack: 400, debit: 0, credit: 0 });
    expect(refundRows[0].description).toBe('Refund paid ₹400 · UPI — for return #0001');
  });
  it('a refund comes after its return on the same day', () => {
    const iRet = rows.findIndex((r) => r.type === 'RETURN');
    const iRef = rows.findIndex((r) => r.type === 'REFUND');
    expect(iRet).toBeGreaterThan(-1);
    expect(iRef).toBe(iRet + 1);
  });
  it('the balance moves back toward zero by the refund', () => {
    const ret = rows.find((r) => r.type === 'RETURN');
    const ref = rows.find((r) => r.type === 'REFUND');
    expect(ref.balance - ret.balance).toBe(400);
    // bill 1000 paid 1000, return 600 credit, 400 of it paid back: -200 left as credit
    expect(closingBalance(rows)).toBe(-200);
  });
  it('no refunds: the statement is as before', () => {
    const before = buildClientStatement({ client, sales, salesReturns, includeSettled: true });
    expect(before.some((r) => r.type === 'REFUND')).toBe(false);
    expect(closingBalance(before)).toBe(-600);
  });
});

describe('day book: refunds are money out', () => {
  const clientRefunds = [
    { id: 'T1', date: '2026-12-13', direction: 'OUT', amount: 300, mode: 'CASH', note: 'Refund to Test Client', ref_type: 'CLIENT_REFUND' },
    { id: 'T2', date: '2026-12-13', direction: 'OUT', amount: 200, mode: 'UPI', ref_type: 'CLIENT_REFUND' },
  ];
  it('cash and bank refunds go into money out by mode', () => {
    const f = dayCashFlow({ sales: [], expenses: [], clientPayments: [], purchases: [], supplierPayments: [], saleReceipts: [], clientRefunds });
    expect(f).toMatchObject({ cashRefunds: 300, bankRefunds: 200, totalRefunds: 500, cashOut: 300, bankOut: 200 });
    expect(f.net).toBe(-300);
  });
  it('each refund is a line in the day, with a slate Refund pill', () => {
    const d = buildDayLedger({ sales: [], expenses: [], clientPayments: [], purchases: [], supplierPayments: [], saleReceipts: [], clientRefunds, selectedDate: '2026-12-13', dayBook: [] });
    const lines = d.entries.filter((e) => e.type === 'REFUND');
    expect(lines.map((e) => [e.title, e.amount])).toEqual([['Refund to Test Client', 300], ['Refund', 200]]);
    expect(entryPill(lines[0])).toEqual({ tone: 'out', label: 'Refund' });
  });
});

describe('general ledger: a refund to a named client', () => {
  it('Dr Accounts Receivable / Cr Cash & Bank, as the server posts it', () => {
    const e = clientRefundGlEntry({ id: 'RFD-1', client_id: 'C1', amount: 760, date: '2026-12-13' });
    expect(e.date).toBe('2026-12-13');
    expect(e.lines.map((l) => [l.accountCode, l.debit, l.credit])).toEqual([['1100', 760, 0], ['1000', 0, 760]]);
  });
  it('a walk-in refund posts no journal of its own; a deleted one none', () => {
    expect(clientRefundGlEntry({ id: 'RFD-2', client_id: null, amount: 100, date: '2026-12-13' })).toBe(null);
    expect(clientRefundGlEntry({ id: 'RFD-3', client_id: 'C1', amount: 100, date: '2026-12-13', deleted_at: 'x' })).toBe(null);
  });
});

describe('Accounts page', () => {
  it('a refund row reads as words, other kinds as before', () => {
    expect(refTypeLabel('CLIENT_REFUND')).toBe('Refund to customer');
    expect(refTypeLabel('SALE')).toBe('SALE');
    expect(refTypeLabel(null)).toBe('');
  });
});
