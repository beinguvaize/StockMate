import { describe, expect, it } from 'vitest';
import {
  againstLists, asIfSent, moreThanLeft, onLists, refusedInTheWay, supplierPaymentsIn, waitingByLine, waitingForSupplier, waitingWords, withWaiting,
} from './waitingSupplierPayments';
import { owedBySupplier, supplierOwedSummary } from './supplierOwed';
import { classifyWrite, mayHaveCommitted } from './serverReach';
import { notSent } from './paymentOnTheWay';

const op = (id, more = {}, p = {}) => ({ opId: `o-${id}`, type: 'rpc', table: 'settle_supplier_payment', payload: { p_id: id, p_supplier_id: 's1', p_amount: 350, ...p }, ...more });
const line = (id, purchase, amount, more) => op(id, { table: 'settle_purchase_payment', ...more }, { p_purchase_id: purchase, p_amount: amount });
const row = (id, date, total, paid = 0, more = {}) => ({ id, supplier_id: 's1', date, created_at: `${date}T10:00:00Z`, payment_type: 'CREDIT', total_amount: total, paid_amount: paid, ...more });
const stateOf = (more) => supplierPaymentsIn([op('A', more)])[0].state;
/** The server was asked after this try, and does not have it. */
const absent = (id) => ({ id, checked: { is: 'absent', of: 'T1' } });
const note = (id, more) => ({ id, whole: true, supplierId: 's1', purchaseId: null, amount: 350, queued: true, at: 0, checked: null, ...more });

describe('what a queued payment is', () => {
  it('not tried: waiting. A refusal: refused only once the server was asked after that try, and does not have it', () => {
    expect(stateOf({})).toBe('waiting');
    const no = op('A', { lastError: 'amount must be positive', lastCode: 'DB-04', lastAttemptAt: 'T1' });
    expect(supplierPaymentsIn([no])[0]).toMatchObject({ state: 'unsure', check: true, tried: 'T1' });
    expect(supplierPaymentsIn([no], [absent('A')])[0]).toMatchObject({ state: 'refused', reason: 'amount must be positive', check: false });
    expect(supplierPaymentsIn([{ ...no, lastAttemptAt: 'T2' }], [absent('A')])[0]).toMatchObject({ state: 'unsure', check: true });
    expect(supplierPaymentsIn([no], [{ id: 'A', checked: { is: 'there', of: 'T1' } }])[0]).toMatchObject({ state: 'unsure', check: false });
    expect(supplierPaymentsIn([{ ...no, lastAttemptAt: 'T2' }], [{ id: 'A', checked: { is: 'there', of: 'T1' } }])[0]).toMatchObject({ state: 'unsure', check: true });
    expect(supplierPaymentsIn([no], [{ id: 'A', checked: { is: 'deleted', of: 'T1' } }])).toEqual([]);
  });
  it('left the queue: sent, until it is proven or the person takes it back', () => {
    const of = (more) => supplierPaymentsIn([], [note('A', more)]).map((w) => w.state);
    expect(of({})).toEqual(['sent']); expect(of({ checked: { is: 'absent', of: 'left' } })).toEqual(['missing']);
    expect(of({ checked: { is: 'absent', of: 'T1' } })).toEqual(['sent']);   // asked while it was still in the queue
    expect(of({ dropped: true })).toEqual([]); expect(of({ checked: { is: 'deleted', of: 'left' } })).toEqual([]);
    expect(of({ queued: false, at: Date.now() })).toEqual(['waiting']); expect(of({ queued: false })).toEqual(['sent']);
  });
  it.each([
    ['no answer', 'TypeError: Failed to fetch', null], ['our own time limit', 'rpc settle_supplier_payment timed out after 20000ms', 'NET-02'],
    ['a gateway', 'upstream request timeout', 'SRV-01'], ['already saved', 'duplicate key value violates unique constraint', 'DB-01'],
    ['no answer after a refusal: the old code is still there', 'Failed to fetch', 'DB-04'], ['given up on without an answer', 'Failed to fetch', null, 'FAILED'],
  ])('%s: not clear, so it goes on being held', (_w, lastError, lastCode, status) => {
    expect(stateOf({ lastError, lastCode, status })).toBe('unsure');
  });
  it('one payment for each id, and nothing but supplier payments', () => {
    const list = supplierPaymentsIn([op('A', { lastError: 'no', lastCode: 'DB-04', lastAttemptAt: 'T1' }), op('A'), op('B', { table: 'process_sale' }), { table: 'suppliers', type: 'update', payload: { id: 'x' } }], [absent('A')]);
    expect(list.map((w) => [w.id, w.state])).toEqual([['A', 'waiting']]);
  });
  it('on the lists: by its id or a slice of it, and each bill line only when it was read after that', () => {
    const [w] = supplierPaymentsIn([], [note('SUPP-A')]);
    const paid = { id: 'SUPP-A-1', supplier_id: 's1', purchase_id: 'P', amount: 350, created_at: '2026-12-20T10:00:00.5Z' };
    const old = { id: 'P', supplier_id: 's1', total_amount: 350, paid_amount: 0, payment_type: 'CREDIT', updated_at: '2026-12-19T10:00:00Z' };
    const now = { ...old, paid_amount: 350, updated_at: paid.created_at };
    expect(onLists(w, { purchases: [now], supplierPayments: [{ ...paid, id: 'SUPP-B' }] })).toBeNull();
    expect(onLists(w, { purchases: [now], supplierPayments: [{ ...paid, deleted_at: 'x' }] })).toBeNull();
    expect(againstLists([w], { purchases: [now], supplierPayments: [paid] })).toEqual([]);
    const half = againstLists([w], { purchases: [old], supplierPayments: [paid] });
    expect(half).toMatchObject([{ listed: true, stale: [{ id: 'P', amount: 350 }] }]);
    expect([waitingByLine([old], half).get('P'), waitingForSupplier(half, 's1')]).toEqual([350, 0]);
  });
  it('a refused one goes on being said when its bill line is settled, is not in the way then, and not on the bill', () => {
    const settled = [{ id: 'P', supplier_id: 's1', total_amount: 60, paid_amount: 60 }];
    const no = { lastError: 'no', lastCode: 'DB-04', lastAttemptAt: 'T1' };
    const list = supplierPaymentsIn([line('L', 'P', 60, no), op('A', no)], [absent('L'), absent('A')]);
    const now = againstLists(list, { purchases: settled });
    expect(now.map((w) => [w.id, !!w.settled])).toEqual([['L', true], ['A', false]]);
    expect(waitingWords(now[0], 'One')).toMatch(/^This bill is settled, but a refused payment of ₹60\.00 to One.*would be recorded if the bill becomes due again\. Take it out\.$/);
    expect(refusedInTheWay([now[0]], { supplierId: 's1' })).toBeNull();
    const bill = { lines: settled, due: 0, state: 'paid' };
    expect(withWaiting([bill], new Map(), [now[0]])).toEqual([bill]);
    expect(againstLists(list, { purchases: [{ ...settled[0], paid_amount: 0 }] }).map((w) => !!w.settled)).toEqual([false, false]);
  });
  it('a refused one is in the way of its own bill and of the whole supplier; to the whole supplier, of everything there', () => {
    const no = { lastError: 'no', lastCode: 'DB-04', lastAttemptAt: 'T1' };
    const bill = supplierPaymentsIn([line('L', 'P', 60, no)], [absent('L')]); const whole = supplierPaymentsIn([op('A', no)], [absent('A')]);
    const at = (list, purchaseIds, supplierId = 's1') => !!refusedInTheWay(list, { supplierId, purchaseIds });
    expect([at(bill, ['P']), at(bill, ['Q']), at(bill, null), at(bill, null, 's2')]).toEqual([true, false, true, false]);
    expect([at(whole, ['P']), at(whole, null), at(whole, ['P'], 's2')]).toEqual([true, true, false]);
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
    const waits = supplierPaymentsIn([line('L', 'old', 60, { lastError: 'Bill not found', lastCode: 'DB-04', lastAttemptAt: 'T1' })], [absent('L')]);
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
  it('sent, the bills read after that and the payments not: both figures have it already', () => {
    const list = againstLists(supplierPaymentsIn([], [note('A', { amount: 60 })]), { purchases: rows }, () => ({ purchases: true }));
    expect([waitingByLine(rows, list).size, waitingForSupplier(list, 's1')]).toEqual([0, 0]);
  });
});

describe('the words', () => {
  it('more than what is left is stopped; a part of it is not', () => {
    expect(moreThanLeft({ amount: 350, due: 350, waits: 350, to: 'One' })).toMatch(/₹350\.00 to One is already covered by a payment waiting to be sent.*nothing is still due/);
    expect(moreThanLeft({ amount: 101, due: 350, waits: 250, to: 'One' })).toMatch(/only ₹100\.00 is still due/);
    expect(moreThanLeft({ amount: 100, due: 350, waits: 250, to: 'One' })).toBeNull();
    expect(moreThanLeft({ amount: 900, due: 350, waits: 0, to: 'One' })).toBeNull();
  });
  it('no clear answer: never "not saved"; a refusal has its reason, and is never called due again', () => {
    const [unsure] = supplierPaymentsIn([op('A', { lastError: 'Failed to fetch' })]);
    expect(waitingWords(unsure, 'One')).toMatch(/may already be recorded/); expect(waitingWords(unsure, 'One')).not.toMatch(/not (saved|recorded)/i);
    const no = op('A', { lastError: 'Access denied', lastCode: 'DB-02', lastAttemptAt: 'T1' });
    expect(waitingWords(supplierPaymentsIn([no])[0], 'One')).toMatch(/refused the last try \(Access denied\), but it may already be recorded/);
    const said = waitingWords(supplierPaymentsIn([no], [absent('A')])[0], 'One');
    expect(said).toMatch(/did not record.*Access denied\. It is not taken off/); expect(said).not.toMatch(/due again/);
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
