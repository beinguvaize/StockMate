import { describe, it, expect } from 'vitest';
import { refusedPayments, aboutOp } from './refusedPayments';

const op = (o, p) => ({ opId: 'o1', type: 'rpc', table: 'settle_sale_payment', status: 'PENDING', lastCode: 'VAL-02', lastError: 'No.', createdAt: '2026-12-20T10:00:00Z', payload: { p_sale_id: 'S1', p_amount: 300, ...p }, ...o });
const one = (o, p) => refusedPayments([op(o, p)]).get('S1')?.[0];

describe('refusedPayments', () => {
  it('a walk-in payment, and a client receipt by the bill it names first', () => {
    expect(one()).toEqual({ opId: 'o1', amount: 300, takenAt: '2026-12-20T10:00:00Z', refused: true, reason: 'No.' });
    expect(one({ table: 'settle_client_payment' }, { p_sale_id: undefined, p_bills: ['S1', 'S2'] })).toMatchObject({ amount: 300, refused: true });
    expect(refusedPayments([op({ table: 'settle_client_payment' }, { p_sale_id: undefined })]).size).toBe(0);   // no bill named
  });
  it('waiting, signed out, busy or no answer is not a refusal; other entries are left alone', () => {
    for (const lastCode of [null, 'AUTH-02', 'SRV-01', 'SRV-02', 'NET-02', 'APP-02']) expect(one({ lastCode })).toBeUndefined();
    expect(one({ table: 'process_sale' })).toBeUndefined();
    expect(refusedPayments(undefined).size).toBe(0);
  });
  it('given up without a refusal: not confirmed', () => {
    expect(one({ status: 'FAILED', lastCode: 'SRV-01', lastError: 'Busy' })).toMatchObject({ refused: false, reason: 'Busy' });
  });
  it('a no that says nothing of an earlier try whose answer was lost: not confirmed', () => {
    for (const [lastCode, lastError] of [['DB-02', 'Access denied'], ['DB-01', 'duplicate key value violates unique constraint'], ['SRV-03', 'Could not find the function']]) {
      expect(one({ lastCode, lastError })).toMatchObject({ refused: false, reason: lastError });
    }
  });
  it('a refusal, then a lost connection: not confirmed, and the old words are not repeated', () => {
    for (const lastError of ['Failed to fetch', 'Load failed', 'NetworkError when attempting to fetch resource.', 'rpc settle_sale_payment timed out after 15000ms', 'Request timed out. Check your connection.']) {
      expect(one({ lastCode: 'DB-06', lastError })).toMatchObject({ refused: false, reason: null });
    }
  });
});

describe('aboutOp', () => {
  const known = {
    invoices: [{ sale_id: 'S1', invoice_number: 'W/1', client_id: 'C1', client_name: 'Old name' }], clients: [{ id: 'C1', name: 'Client One' }],
    sales: [{ id: 'S2', bill_no: 'C1/2', customerInfo: { name: 'Walk-in' } }],
  };
  it('from the invoice, the bill, or the entry itself', () => {
    expect(aboutOp(op(), known)).toEqual({ number: 'W/1', customer: 'Client One' });
    expect(aboutOp(op({}, { p_sale_id: 'S2' }), known)).toEqual({ number: 'C1/2', customer: 'Walk-in' });
    expect(aboutOp(op({ table: 'process_sale' }, { p_id: 'S9', p_shop_id: 'C1', p_bill_no: 'M1/7' }), known)).toEqual({ number: 'M1/7', customer: 'Client One' });
    expect(aboutOp({ table: 'invoices', payload: { invoice_number: 'W/3', client_name: 'X' } })).toEqual({ number: 'W/3', customer: 'X' });
    expect(aboutOp(op())).toEqual({ number: null, customer: null });
  });
});
