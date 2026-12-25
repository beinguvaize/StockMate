import { describe, it, expect } from 'vitest';
import { buildClientStatement, closingBalance, unpaidBills } from './clientStatement';
import { clientStatementRows } from '../components/reports/clientStatementFigures';

/**
 * A client's statement must close at the balance the database keeps for them.
 * `stored` is that rule, from the server's _client_balance (20270132): unpaid
 * live bills found by shopId, less money not on a bill yet, less live returns.
 */
const C = 'C1';
const client = { id: C, name: 'Test client' };
const n = (v) => Number(v) || 0;
const sum = (rows, f) => rows.reduce((t, r) => t + f(r), 0);
function stored({ sales = [], paymentHistory = [], salesReturns = [] }) {
  const live = (s) => !s.deleted_at && !s.voided_at;
  const mine = sales.filter((s) => s.shopId === C && live(s));
  const owed = sum(mine.filter((s) => ['UNPAID', 'PARTIAL', 'PENDING', 'CREDIT'].includes(String(s.paymentStatus).toUpperCase())), (s) => Math.max(0, n(s.totalAmount) - n(s.paidAmount)));
  const onCredit = sum(mine.filter((s) => s.paymentMethod === 'CREDIT'), (s) => Math.min(n(s.paidAmount), n(s.totalAmount)));
  const onOthers = sum(mine.filter((s) => s.paymentMethod !== 'CREDIT'), (s) => n(s.receipt_paid));
  const back = sum(salesReturns.filter((r) => { const s = sales.find((x) => x.id === r.sale_id); return !s || live(s); }), (r) => n(r.total_amount));
  return owed - Math.max(0, sum(paymentHistory, (p) => n(p.amount)) - onCredit - onOthers) - back;
}

// Bills as the database returns them: the client is on shopId, there is no clientId column.
const bill = (id, total, paid, method, over = {}) => ({
  id, shopId: C, date: '2026-11-03', created_at: '2026-11-03T10:00:00Z', totalAmount: total, paidAmount: paid,
  paymentMethod: method, paymentStatus: paid >= total ? 'PAID' : paid ? 'PARTIAL' : 'UNPAID', status: 'COMPLETED', items: [], ...over,
});
const voided = { voided_at: '2026-11-04T10:00:00Z', paymentStatus: 'VOIDED', status: 'VOIDED' };
const invoiceOf = (s, over = {}) => ({
  id: `INV-${s.id}`, client_id: C, sale_id: s.id, invoice_number: s.id, invoice_date: s.date, date: s.date, created_at: s.created_at,
  grand_total: s.totalAmount, paid_amount: s.paidAmount, payment_status: s.paymentStatus === 'VOIDED' ? 'UNPAID' : s.paymentStatus, status: 'DRAFT', ...over,
});
const receipt = (amount, on = []) => ({ id: 'P1', client_id: C, amount, date: '2026-11-05', payment_method: 'CASH', allocated_to: on });
const close = (shop) => closingBalance(buildClientStatement({ client, includeSettled: true, ...shop }));
const text = (shop) => buildClientStatement({ client, includeSettled: true, ...shop }).map((r) => r.description).join('|');

describe('the statement closes at the stored balance', () => {
  const kept = bill('S1', 100, 0, 'CREDIT');
  const dead = (method, paid = 0) => bill('S2', 70, paid, method, voided);

  it.each([['CREDIT', 0], ['CASH', 0], ['UPI', 30], ['CASH', 70]])('a voided %s bill with %i paid is not on it, with or without its invoice', (method, paid) => {
    const s = dead(method, paid);
    for (const invoices of [[invoiceOf(kept)], [invoiceOf(kept), invoiceOf(s, { status: 'CANCELLED' })], [invoiceOf(kept), invoiceOf(s)]]) {
      const shop = { sales: [kept, s], invoices, saleReceipts: paid ? [{ id: 'T', ref_type: 'SALE', ref_id: 'S2', date: '2026-11-03', amount: paid }] : [] };
      expect(stored(shop)).toBe(100);
      expect(close(shop)).toBe(100);
      expect(text(shop)).not.toContain('S2');
    }
  });

  it('a cancelled invoice whose bill is too old to be loaded does not count', () => {
    const shop = { sales: [kept], invoices: [invoiceOf(kept), invoiceOf(dead('CREDIT'), { status: 'CANCELLED' })] };
    expect(close(shop)).toBe(100);
  });

  it('a live bill whose invoice was cancelled is still owed, as a bill', () => {
    const shop = { sales: [kept], invoices: [invoiceOf(kept, { status: 'CANCELLED' })] };
    expect([stored(shop), close(shop)]).toEqual([100, 100]);
  });

  it('money received stays when the bill it was for is voided: an advance', () => {
    const paid = bill('S1', 100, 100, 'CREDIT');
    const shop = { sales: [paid, dead('CREDIT')], invoices: [invoiceOf(paid), invoiceOf(dead('CREDIT'), { status: 'CANCELLED' })], paymentHistory: [receipt(130, [{ sale_id: 'S1', amount: 100 }])] };
    expect([stored(shop), close(shop)]).toEqual([-30, -30]);
  });

  it('a credit bill with no invoice is on it, found by shopId', () => {
    const shop = { sales: [kept, bill('S3', 40, 25, 'CREDIT')], invoices: [invoiceOf(kept)], paymentHistory: [receipt(25, [{ sale_id: 'S3', amount: 25 }])] };
    expect([stored(shop), close(shop)]).toEqual([115, 115]);
    expect(text(shop)).toContain('Credit Sale #S3');
  });

  it('that bill leaves when it is voided or deleted, and another client\'s never comes', () => {
    for (const over of [voided, { deleted_at: '2026-11-04' }, { shopId: 'C2' }]) {
      const shop = { sales: [kept, bill('S3', 40, 0, 'CREDIT', over)], invoices: [] };
      expect([stored(shop), close(shop)]).toEqual([100, 100]);
    }
  });

  it('"Bills not fully paid" counts the same bills', () => {
    const shop = { client, sales: [kept, dead('CREDIT'), bill('S3', 40, 0, 'CREDIT'), bill('S4', 40, 10, 'CASH'), bill('S5', 9, 9, 'CASH')], invoices: [invoiceOf(kept), invoiceOf(dead('CREDIT'), { status: 'CANCELLED' })] };
    expect(unpaidBills(shop).map((b) => b.id)).toEqual(['INV-S1', 'S3', 'S4']);
  });
});

describe('the Client Statement report', () => {
  it('does not count the invoice of a voided bill, loaded or not', () => {
    const kept = bill('S1', 100, 0, 'CREDIT'); const gone = bill('S2', 70, 20, 'CASH', voided);
    for (const [sales, invoices] of [
      [[kept, gone], [invoiceOf(kept), invoiceOf(gone)]],
      [[kept, gone], [invoiceOf(kept), invoiceOf(gone, { status: 'CANCELLED' })]],
      [[kept], [invoiceOf(kept), invoiceOf(gone, { status: 'CANCELLED' })]],
      [[kept, gone], []],
      [[kept], [invoiceOf(kept, { status: 'CANCELLED' })]],
    ]) {
      expect(clientStatementRows(C, sales, invoices).kpis).toEqual({ billed: 100, paid: 0, outstanding: stored({ sales: [kept, gone] }) });
    }
  });
});

describe('the report: a bill paid at the counter whose invoice carries nothing', () => {
  const cash = bill('S9', 640, 640, 'CASH');
  const inv = invoiceOf(cash, { paid_amount: 0 });
  const figures = (sales, invoices) => clientStatementRows(C, sales, invoices).kpis;

  it('is settled, as the stored balance and the account page have it', () => {
    const shop = { sales: [cash], invoices: [inv] };
    expect([stored(shop), close(shop)]).toEqual([0, 0]);
    expect(figures([cash], [inv])).toEqual({ billed: 640, paid: 640, outstanding: 0 });
  });

  it('is settled too when the bill is outside the dates read', () => {
    expect(figures([], [inv])).toEqual({ billed: 640, paid: 640, outstanding: 0 });
  });

  it('a part-paid counter bill credits only what the bill holds', () => {
    const part = bill('S9', 640, 200, 'CASH');
    const paidMark = invoiceOf(part, { paid_amount: 0, payment_status: 'PAID' });
    expect(figures([part], [paidMark]).outstanding).toBe(440);
  });

  it('an unpaid invoice is still owed', () => {
    const owed = bill('S9', 640, 0, 'CREDIT');
    expect(figures([owed], [invoiceOf(owed)]).outstanding).toBe(640);
  });
});
