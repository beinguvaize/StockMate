import { describe, it, expect, vi } from 'vitest';
import { writeSession } from './writeSession';
import { refundFailure } from './clientRefund';

/**
 * One id per opened form (Return items, Pay back credit): a double click or
 * a retry cannot pay twice, because the server records an id once.
 */
const ids = () => { let n = 0; return () => `CRN-${++n}`; };

describe('writeSession', () => {
  it('makes the id when the form opens, not per press', async () => {
    const s = writeSession(ids());
    const send = vi.fn(async () => ({ error: new Error('Enter an amount above zero to pay back.') }));
    s.open();
    await s.submit(send, refundFailure);
    await s.submit(send, refundFailure);
    expect(send.mock.calls.map((c) => c[0])).toEqual(['CRN-1', 'CRN-1']);
  });

  it('a double click sends once', async () => {
    const s = writeSession(ids());
    s.open();
    let release;
    const send = vi.fn(() => new Promise((r) => { release = r; }));
    const first = s.submit(send, refundFailure);
    const second = await s.submit(send, refundFailure);
    expect(second.kind).toBe('busy');
    release({ success: true });
    expect((await first).kind).toBe('done');
    expect(send).toHaveBeenCalledTimes(1);
  });

  it('an unconfirmed write keeps the id: the retry resends the same one', async () => {
    const s = writeSession(ids());
    s.open();
    const send = vi.fn()
      .mockRejectedValueOnce(new TypeError('Failed to fetch'))
      .mockResolvedValueOnce({ success: true, duplicate: true });
    const a = await s.submit(send, refundFailure);
    expect(a.kind).toBe('unconfirmed');
    expect(a.id).toBe('CRN-1');
    const b = await s.submit(send, refundFailure);
    expect(b.kind).toBe('done');
    expect(send.mock.calls.map((c) => c[0])).toEqual(['CRN-1', 'CRN-1']);
  });

  it('a refusal keeps the id and says which kind', async () => {
    const s = writeSession(ids());
    s.open();
    const e = Object.assign(new Error('Only Rs 760.00 can be paid back.'), { hint: 'REFUND_OVER_CREDIT' });
    const out = await s.submit(async () => ({ error: e }), refundFailure);
    expect(out).toMatchObject({ kind: 'overLimit', id: 'CRN-1', error: e });
    expect(s.id).toBe('CRN-1');
  });

  it('only closing and opening again makes a new id', () => {
    const s = writeSession(ids());
    expect(s.open()).toBe('CRN-1');
    s.close();
    expect(s.id).toBe(null);
    expect(s.open()).toBe('CRN-2');
  });

  it('a closed form sends nothing', async () => {
    const s = writeSession(ids());
    const send = vi.fn();
    expect((await s.submit(send, refundFailure)).kind).toBe('closed');
    expect(send).not.toHaveBeenCalled();
  });
});
