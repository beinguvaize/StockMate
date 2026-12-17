import { describe, it, expect, vi, beforeEach } from 'vitest';
import {
  billMoney, afterReversal, reverseRefusal, rupees, collectedRefusal, collectedSentence,
  isMissingFunction, probeReverseAvailable, __resetReverseProbe, reverseSaleCollection,
} from './reverseCollection';

const row = (o) => ({ ref_type: 'SALE', ref_id: 'S1', direction: 'IN', mode: 'CASH', date: '2026-12-15', ...o });
const rows = [
  row({ id: 't1', note: null, amount: 0 }),
  row({ id: 'c1', note: 'Collection on sale', amount: 600 }),
  row({ id: 'r1', note: 'Collection reversed', direction: 'OUT', amount: 540, reverses_id: 'c1', date: '2026-12-17' }),
  row({ id: 'c2', note: 'Collection on sale', amount: 500, date: '2026-12-10', mode: 'UPI' }),
  row({ id: 'x', ref_id: 'OTHER', note: 'Collection on sale', amount: 99 }),
];

describe('billMoney', () => {
  const m = billMoney(rows, 'S1');
  it('left to reverse = amount minus the rows that reverse it', () => {
    const c1 = m.collections.find((c) => c.row.id === 'c1');
    expect(c1).toMatchObject({ amount: 600, reversed: 540, left: 60 });
    expect(c1.reversals.map((r) => r.id)).toEqual(['r1']);
    expect(m.collections.find((c) => c.row.id === 'c2').left).toBe(500);
  });
  it('keeps other bills out, and the till row apart from collections', () => {
    expect(m.collections).toHaveLength(2);
    expect(m.till.map((t) => t.id)).toEqual(['t1']);
  });
  it('a fully reversed collection is not open', () => {
    const full = billMoney([row({ id: 'c', note: 'Collection on sale', amount: 100 }), row({ id: 'r', note: 'Collection reversed', direction: 'OUT', amount: 100, reverses_id: 'c' })], 'S1');
    expect(full.open).toHaveLength(0);
    expect(full.netLater).toBe(0);
  });
  it('net collected later', () => { expect(m.netLater).toBe(560); });
});

describe('afterReversal', () => {
  it('paid goes down, due goes up', () => {
    expect(afterReversal({ total: 1000, paid: 600, amount: 540 })).toEqual({ paid: 60, due: 940 });
  });
});

describe('rupees', () => {
  it('drops a pointless .00 and keeps paise', () => {
    expect(rupees(540)).toBe('₹540');
    expect(rupees(1000.5)).toBe('₹1,000.50');
  });
});

describe('reverseRefusal: every server HINT in plain words', () => {
  const e = (hint, message = '') => Object.assign(new Error(message), { hint });
  it.each([
    ['REVERSE_REASON_REQUIRED', 'Say why'],
    ['COLLECTION_REVERSE_NOT_ALLOWED', 'Only the shop owner'],
    ['BILL_NOT_LIVE', 'voided or deleted'],
    ['NOT_A_COLLECTION', 'not money collected later'],
    ['NOTHING_TO_REVERSE', 'no collection left'],
    ['COLLECTION_REQUIRED', 'more than one collection'],
    ['REVERSE_AMOUNT', 'more than zero'],
    ['OP_ID_REUSED', 'start it again'],
  ])('%s', (hint, words) => {
    expect(reverseRefusal(e(hint, 'server text')).toLowerCase()).toContain(words.toLowerCase());
  });
  it('REVERSE_MORE_THAN_LEFT is rebuilt from the number, not the server text', () => {
    const s = reverseRefusal(e('REVERSE_MORE_THAN_LEFT', 'Only ₹1200.00 of this collection is left to reverse.'));
    expect(s).toBe('Only ₹1,200 of this collection is left to reverse.');
    expect(reverseRefusal(e('REVERSE_MORE_THAN_LEFT', 'garbled'), { left: 600 })).toBe('Only ₹600 of this collection is left to reverse.');
  });
  it('an unknown code keeps the server text; never blank', () => {
    expect(reverseRefusal(e('SOMETHING_NEW', 'The ledger is closed'))).toBe('The ledger is closed');
    expect(reverseRefusal(e('', ''))).toMatch(/gave no reason/);
  });
});

describe('the edit-refusal card numbers', () => {
  const server = 'PAID_BELOW_COLLECTED: ₹600.00 was collected on this bill later, more than the new total ₹500.00. Reverse ₹100.00 of that collection first (Reverse collection on this bill), then edit.';
  it('reads the three figures', () => {
    expect(collectedRefusal({ message: server })).toEqual({ collected: 600, total: 500, reverse: 100 });
    expect(collectedRefusal({ message: 'something else' })).toBeNull();
  });
  it('says it with the shop money format, for owner and for cashier', () => {
    const c = collectedRefusal({ message: server });
    expect(collectedSentence(c, { canReverse: true })).toBe('₹600 was collected on this bill later, more than the new total ₹500. Reverse ₹100 of that collection first, then edit.');
    expect(collectedSentence(c, { canReverse: false })).toContain('Ask the owner to reverse ₹100 of that collection, then edit.');
  });
});

describe('a function the server does not have yet', () => {
  beforeEach(() => __resetReverseProbe());
  it('PGRST202 is "missing"', () => {
    expect(isMissingFunction({ code: 'PGRST202' })).toBe(true);
    expect(isMissingFunction({ code: '22023' })).toBe(false);
  });
  it('the probe says unavailable only on PGRST202', async () => {
    const rpc = vi.fn().mockResolvedValue({ error: Object.assign(new Error('nope'), { code: 'PGRST202', status: 404 }) });
    expect(await probeReverseAvailable(rpc)).toBe(false);
    expect(rpc.mock.calls[0][1].p_sale_id).toBe('');   // refused by the function before any read or write
  });
  it('a refusal, a success or a dropped connection keeps the action', async () => {
    for (const res of [{ error: Object.assign(new Error('x'), { code: '22023' }) }, { data: {} }]) {
      __resetReverseProbe();
      expect(await probeReverseAvailable(vi.fn().mockResolvedValue(res))).toBe(true);
    }
    __resetReverseProbe();
    expect(await probeReverseAvailable(vi.fn().mockRejectedValue(new Error('Failed to fetch')))).toBe(true);
  });
  it('asks once', async () => {
    const rpc = vi.fn().mockResolvedValue({ data: {} });
    await probeReverseAvailable(rpc); await probeReverseAvailable(rpc);
    expect(rpc).toHaveBeenCalledTimes(1);
  });
});

describe('reverseSaleCollection', () => {
  it('sends the five named arguments, reason trimmed', async () => {
    const rpc = vi.fn().mockResolvedValue({ data: { reversed: 540 } });
    const r = await reverseSaleCollection({ saleId: 'S1', collectionId: 'c1', amount: 540, reason: '  typo ', opId: 'REV-1' }, rpc);
    expect(rpc).toHaveBeenCalledWith('reverse_sale_collection', { p_sale_id: 'S1', p_collection_id: 'c1', p_amount: 540, p_reason: 'typo', p_op_id: 'REV-1' });
    expect(r.data.reversed).toBe(540);
  });
  it('refuses to send without an op id', async () => {
    const rpc = vi.fn();
    expect((await reverseSaleCollection({ saleId: 'S1', opId: '' }, rpc)).error).toBeTruthy();
    expect(rpc).not.toHaveBeenCalled();
  });
});

describe('round 2 fixes', () => {
  it('an unknown code loses its CODE: tag but keeps the words', () => {
    const e = Object.assign(new Error('PERIOD_CLOSED: The books are closed for this date'), { hint: 'NEW_ONE' });
    expect(reverseRefusal(e)).toBe('The books are closed for this date');
    expect(reverseRefusal(Object.assign(new Error('Plain words. Keep: this colon'), { hint: 'X' }))).toBe('Plain words. Keep: this colon');
  });
  it('client receipts on the bill are lines of their own, with only this bill\'s part', async () => {
    const { billMoney: bm } = await import('./reverseCollection');
    const m = bm([], 'S1', [
      { id: 'RC-1', date: '2026-12-11', payment_method: 'UPI', allocated_to: [{ sale_id: 'S1', amount: 300 }, { sale_id: 'S9', amount: 50 }] },
      { id: 'RC-2', allocated_to: [{ sale_id: 'S9', amount: 50 }] },
    ]);
    expect(m.receipts).toEqual([{ id: 'RC-1', date: '2026-12-11', method: 'UPI', amount: 300 }]);
  });
  it('only a login that may reverse makes the probe call', async () => {
    const { shouldProbe } = await import('./reverseCollection');
    expect(shouldProbe(true)).toBe(true);
    expect(shouldProbe(false)).toBe(false);
    expect(shouldProbe(null)).toBe(false);
  });
});

describe('receipt read: the request actually sent', () => {
  it('uses an explicit cs filter with a valid JSON literal, never .contains()', async () => {
    const { readBillReceipts, receiptContainsFilter, canSendAgain } = await import('./reverseCollection');
    const calls = [];
    const builder = new Proxy({}, { get: (_, name) => (...args) => { calls.push([name, ...args]); return builder; } });
    const client = { from: (t) => { calls.push(['from', t]); return builder; } };
    readBillReceipts(client, 'T1', 'S1');
    expect(calls.map((c) => c[0])).not.toContain('contains');
    const f = calls.find((c) => c[0] === 'filter');
    expect(f.slice(1, 3)).toEqual(['allocated_to', 'cs']);
    expect(JSON.parse(f[3])).toEqual([{ sale_id: 'S1' }]);       // valid json, not {"..."} array-literal syntax
    expect(f[3]).toBe('[{"sale_id":"S1"}]');
    expect(calls).toContainEqual(['eq', 'tenant_id', 'T1']);
    expect(receiptContainsFilter('a"b')[2]).toBe('[{"sale_id":"a\\"b"}]');   // quoting is escaped
    expect(canSendAgain('unconfirmed')).toBe(true);
    expect(canSendAgain('refused')).toBe(false);
    expect(canSendAgain('missing')).toBe(false);
  });
});
