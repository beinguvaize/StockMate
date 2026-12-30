import { describe, expect, it } from 'vitest';
import {
  asIfSent, moreThanLeft, notOnList, supplierPaymentsIn, waitingByLine, waitingForSupplier, waitingWords, withWaiting,
} from './waitingSupplierPayments';
import { owedBySupplier, supplierOwedSummary } from './supplierOwed';
import { classifyWrite, mayHaveCommitted } from './serverReach';
import { notSent } from './paymentOnTheWay';

const op = (id, more = {}, p = {}) => ({ opId: `o-${id}`, type: 'rpc', table: 'settle_supplier_payment', payload: { p_id: id, p_supplier_id: 's1', p_amount: 350, ...p }, ...more });
const line = (id, purchase, amount, more) => op(id, { table: 'settle_purchase_payment', ...more }, { p_purchase_id: purchase, p_amount: amount });
const row = (id, date, total, paid = 0, more = {}) => ({ id, supplier_id: 's1', date, created_at: `${date}T10:00:00Z`, payment_type: 'CREDIT', total_amount: total, paid_amount: paid, ...more });
const stateOf = (more) => supplierPaymentsIn([op('A', more)])[0].state;

describe('what a queued payment is', () => {
  it('not tried: waiting. A clear refusal: refused, with the server\'s words', () => {
    expect(stateOf({})).toBe('waiting');
    expect(supplierPaymentsIn([op('A', { lastError: 'amount must be positive', lastCode: 'DB-04' })])[0]).toMatchObject({ state: 'refused', reason: 'amount must be positive' });
  });
  it.each([
    ['no answer', 'TypeError: Failed to fetch', null], ['our own time limit', 'rpc settle_supplier_payment timed out after 20000ms', 'NET-02'],
    ['a gateway', 'upstream request timeout', 'SRV-01'], ['already saved', 'duplicate key value violates unique constraint', 'DB-01'],
    ['no answer after a refusal: the old code is still there', 'Failed to fetch', 'DB-04'], ['given up on without an answer', 'Failed to fetch', null, 'FAILED'],
  ])('%s: not clear, so it goes on being held', (_w, lastError, lastCode, status) => {
    expect(stateOf({ lastError, lastCode, status })).toBe('unsure');
  });
  it('one payment for each id, and nothing but supplier payments', () => {
    const list = supplierPaymentsIn([op('A', { lastError: 'no', lastCode: 'DB-04' }), op('A'), op('B', { table: 'process_sale' }), { table: 'suppliers', type: 'update', payload: { id: 'x' } }]);
    expect(list.map((w) => [w.id, w.state])).toEqual([['A', 'waiting']]);
  });
  it('one that the list of payments shows, or a slice of it, is not said and not taken off again', () => {
    const list = supplierPaymentsIn([op('SUPP-A'), op('SUPP-B')]);
    expect(notOnList(list, [{ id: 'SUPP-A-1' }]).map((w) => w.id)).toEqual(['SUPP-B']);
  });
});

describe('what it takes off', () => {
  const rows = [row('new', '2026-12-05', 200), row('old', '2026-12-01', 100, 40), row('cash', '2026-11-01', 50, 0, { payment_type: 'CASH' }), row('other', '2026-10-01', 90, 0, { supplier_id: 's2' })];
  it('to the supplier: the oldest credit bills first, never more than a line owes', () => {
    expect([...waitingByLine(rows, supplierPaymentsIn([op('A', {}, { p_amount: 100 })]))]).toEqual([['old', 60], ['new', 40]]);
    expect([...waitingByLine(rows, supplierPaymentsIn([op('A', {}, { p_amount: 900 })]))]).toEqual([['old', 60], ['new', 200]]);
  });
  it('in the order they are sent: a line first, then the supplier', () => {
    expect([...waitingByLine(rows, supplierPaymentsIn([line('L', 'old', 50), op('A', {}, { p_amount: 30 })]))]).toEqual([['old', 60], ['new', 20]]);
  });
  it('money on account goes to the oldest bills first, once, and only with a payment to the supplier', () => {
    const held = [{ supplier_id: 's1', purchase_id: null, amount: 60 }, { supplier_id: 's1', purchase_id: 'x', amount: 500 }, { supplier_id: 's2', purchase_id: null, amount: 500 }];
    const two = supplierPaymentsIn([op('A', {}, { p_amount: 50 }), op('B', {}, { p_amount: 70 })]);
    expect([...waitingByLine(rows, two, held)]).toEqual([['old', 60], ['new', 120]]);
    expect([...waitingByLine(rows, supplierPaymentsIn([line('L', 'new', 50)]), held)]).toEqual([['new', 50]]);
  });
  it('a refused one takes nothing off, and is on its bill with the reason', () => {
    const waits = supplierPaymentsIn([line('L', 'old', 60, { lastError: 'Bill not found', lastCode: 'DB-04' })]);
    const byLine = waitingByLine(rows, waits);
    expect(byLine.size).toBe(0); expect(waitingForSupplier(waits, 's1')).toBe(0);
    const [b] = withWaiting([{ lines: [rows[1]], due: 60, state: 'part', overdue: 0 }], byLine, waits);
    expect(b).toMatchObject({ due: 60, state: 'part', waitingPay: 0 }); expect(b.refusedPay[0].reason).toBe('Bill not found');
  });
  it('a bill: due without it, not called paid, and not overdue when nothing is left', () => {
    const bill = { lines: [rows[1]], due: 60, state: 'over', overdue: 60 };
    const all = supplierPaymentsIn([line('L', 'old', 60)]); const some = supplierPaymentsIn([line('L', 'old', 20)]);
    expect(withWaiting([bill], waitingByLine(rows, all), all)[0]).toMatchObject({ due: 0, state: 'waiting', overdue: 0, waitingPay: 60 });
    expect(withWaiting([bill], waitingByLine(rows, some), some)[0]).toMatchObject({ due: 40, state: 'over', overdue: 40, waitingPay: 20 });
    expect(asIfSent([rows[1]], waitingByLine(rows, some))[0].paid_amount).toBe(60); expect(rows[1].paid_amount).toBe(40);
  });
  it('the supplier: owed without it on every page, and the advance stays the server\'s', () => {
    const suppliers = [{ id: 's1', name: 'One' }]; const data = { purchases: [rows[0]] };
    expect(owedBySupplier(suppliers, { ...data, waitingPayments: supplierPaymentsIn([op('A', {}, { p_amount: 150 })]) }).get('s1')).toMatchObject({ closing: 200, owed: 50, advance: 0, waiting: 150 });
    expect(supplierOwedSummary(suppliers, { ...data, waitingPayments: supplierPaymentsIn([op('A')]) })).toMatchObject({ total: 0, advance: 0, waiting: 350, count: 0 });
    expect(supplierOwedSummary(suppliers, data)).toMatchObject({ total: 200, count: 1 });
  });
  it('sent, one list read again and the other not: each figure takes it off once', () => {
    const [w] = supplierPaymentsIn([op('A', {}, { p_amount: 60 })]);
    const bills = [{ ...w, state: 'sent', inBills: true }]; const payments = [{ ...w, state: 'sent', inPayments: true }];
    expect([waitingByLine(rows, bills).size, waitingForSupplier(bills, 's1')]).toEqual([0, 60]);
    expect([waitingByLine(rows, payments).get('old'), waitingForSupplier(payments, 's1')]).toEqual([60, 0]);
  });
});

describe('the words', () => {
  it('more than what is left is stopped; a part of it is not', () => {
    expect(moreThanLeft({ amount: 350, due: 350, waits: 350, to: 'One' })).toMatch(/₹350\.00 to One is already covered by a payment waiting to be sent.*nothing is still due/);
    expect(moreThanLeft({ amount: 101, due: 350, waits: 250, to: 'One' })).toMatch(/only ₹100\.00 is still due/);
    expect(moreThanLeft({ amount: 100, due: 350, waits: 250, to: 'One' })).toBeNull();
    expect(moreThanLeft({ amount: 900, due: 350, waits: 0, to: 'One' })).toBeNull();
  });
  it('no clear answer: never "not saved"; a refusal has its reason', () => {
    const [unsure] = supplierPaymentsIn([op('A', { lastError: 'Failed to fetch' })]);
    expect(waitingWords(unsure, 'One')).toMatch(/may be recorded already/); expect(waitingWords(unsure, 'One')).not.toMatch(/not (saved|recorded)/i);
    const [no] = supplierPaymentsIn([op('A', { lastError: 'Access denied', lastCode: 'DB-02' })]);
    expect(waitingWords(no, 'One')).toMatch(/did not record.*Access denied\. It is due again\./);
  });
  it('held on this device before it was sent: certain, also without a connection', () => {
    const { error } = notSent('a payment waits');
    const was = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    Object.defineProperty(globalThis, 'navigator', { value: { onLine: false }, configurable: true });
    try {
      expect(mayHaveCommitted(error)).toBe(false);
      expect(classifyWrite(error, { noun: 'payment' })).toMatchObject({ maySaved: false, detail: 'a payment waits' });
    } finally { if (was) Object.defineProperty(globalThis, 'navigator', was); else delete globalThis.navigator; }
  });
});
