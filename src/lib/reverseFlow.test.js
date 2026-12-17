import { describe, it, expect, vi } from 'vitest';
import { newReverseSession, amountProblem, canReview, sendReversal } from './reverseFlow';

const args = { saleId: 'S1', collectionId: 'c1', amount: 540, reason: 'typo' };
const hinted = (hint, message = 'x') => Object.assign(new Error(message), { hint, code: '22023' });

describe('amountProblem', () => {
  it('defaults are fine, more than left is not, zero and junk are not', () => {
    expect(amountProblem('600', 600)).toBe('');
    expect(amountProblem('700', 600)).toBe('Only ₹600 of this collection is left to reverse.');
    expect(amountProblem('0', 600)).toMatch(/more than zero/);
    expect(amountProblem('-5', 600)).toMatch(/more than zero/);
    expect(amountProblem('', 600)).toMatch(/Enter/);
    expect(amountProblem('1.234', 600)).toMatch(/two decimals/);
  });
  it('Review needs a valid amount AND a reason', () => {
    expect(canReview('540', 600, '')).toBe(false);
    expect(canReview('540', 600, '   ')).toBe(false);
    expect(canReview('540', 600, 'typo')).toBe(true);
    expect(canReview('700', 600, 'typo')).toBe(false);
  });
});

describe('one op id per dialog opening', () => {
  it('is reused on every resend, even after a dropped connection', async () => {
    const session = newReverseSession(() => 'REV-A');
    const rpc = vi.fn()
      .mockResolvedValueOnce({ error: Object.assign(new Error('Failed to fetch'), { status: 0 }) })
      .mockResolvedValueOnce({ data: { reversed: 540, duplicate: true } });
    const first = await sendReversal(session, args, { rpc });
    expect(first.kind).toBe('unconfirmed');
    const second = await sendReversal(session, args, { rpc });
    expect(second.kind).toBe('done');
    expect(rpc.mock.calls.map((c) => c[1].p_op_id)).toEqual(['REV-A', 'REV-A']);
  });
  it('a new opening gets a new id', () => {
    let n = 0;
    const make = () => `REV-${++n}`;
    expect(newReverseSession(make).opId).not.toBe(newReverseSession(make).opId);
  });
  it('OP_ID_REUSED makes the next send use a fresh id', async () => {
    let n = 0;
    const session = newReverseSession(() => `REV-${++n}`);
    const rpc = vi.fn().mockResolvedValue({ error: hinted('OP_ID_REUSED') });
    const out = await sendReversal(session, args, { rpc });
    expect(out.kind).toBe('refused');
    expect(session.opId).toBe('REV-2');
  });
});

describe('what an answer means', () => {
  it('a dropped connection is unconfirmed: never a refusal, never "not saved"', async () => {
    const rpc = vi.fn().mockResolvedValue({ error: Object.assign(new Error('Request timed out. Check your connection.'), {}) });
    const out = await sendReversal(newReverseSession(), args, { rpc });
    expect(out.kind).toBe('unconfirmed');
    expect(out.text).toBeUndefined();
  });
  it('a gateway 504 is unconfirmed', async () => {
    const out = await sendReversal(newReverseSession(), args, { rpc: vi.fn().mockResolvedValue({ error: Object.assign(new Error('gateway'), { status: 504 }) }) });
    expect(out.kind).toBe('unconfirmed');
  });
  it('the server refusing is shown in plain words with the numbers', async () => {
    const rpc = vi.fn().mockResolvedValue({ error: hinted('REVERSE_MORE_THAN_LEFT', 'Only ₹60.00 of this collection is left to reverse.') });
    const out = await sendReversal(newReverseSession(), args, { rpc, left: 60 });
    expect(out).toMatchObject({ kind: 'refused', hint: 'REVERSE_MORE_THAN_LEFT', text: 'Only ₹60 of this collection is left to reverse.' });
  });
  it('an unknown refusal keeps the server text', async () => {
    const out = await sendReversal(newReverseSession(), args, { rpc: vi.fn().mockResolvedValue({ error: hinted('NEW_ONE', 'Closed period') }) });
    expect(out.text).toBe('Closed period');
  });
  it('a missing function is reported as missing', async () => {
    const out = await sendReversal(newReverseSession(), args, { rpc: vi.fn().mockResolvedValue({ error: Object.assign(new Error('Could not find the function'), { code: 'PGRST202', status: 404 }) }) });
    expect(out.kind).toBe('missing');
  });
});

import { defaultReverseAmount, confirmWords } from './reverseFlow';
import { liveDetail } from '../pages/sales/lib/liveDetail';

describe('round 2 fixes', () => {
  it('the edit card\'s amount applies on the pick step too, capped at what is left', () => {
    expect(defaultReverseAmount(800, 1300)).toBe('800');
    expect(defaultReverseAmount(800, 300)).toBe('300');
    expect(defaultReverseAmount(null, 1300)).toBe('1300');
    expect(defaultReverseAmount(undefined, 600)).toBe('600');
  });
  it('the confirm words are built from the numbers, so they can be frozen at send time', () => {
    const w = confirmWords({ amount: 540, total: 1000, paid: 600, account: 'Cash', clientName: 'Suresh' });
    expect(w.sentence).toBe('₹540 goes back out of Cash today. Bill will show ₹60 paid, ₹940 due.');
    expect(w.clientLine).toBe('Suresh will owe ₹540 more.');
    expect(confirmWords({ amount: 1, total: 1, paid: 1, clientName: 'Walk-in' }).clientLine).toBeNull();
  });
  it('the bill panel follows the refreshed list', () => {
    const held = { id: 'S1', paidAmount: 600 };
    expect(liveDetail(held, [{ id: 'S1', paidAmount: 60 }])).toEqual({ id: 'S1', paidAmount: 60 });
    expect(liveDetail(held, [])).toBe(held);
    expect(liveDetail(null, [held])).toBeNull();
  });
});
