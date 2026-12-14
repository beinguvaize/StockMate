import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  sendReturnAfterBill, waitForQueuedSale, isSaleMissingError, isBillWaitingError,
  isSaleQueued, BILL_STILL_SAVING, BILL_WAITING_CODE,
} from './returnWaitsForBill';
import { refundFailure } from './clientRefund';

const SALE = 'SALE-1';
const saleOp = (id = SALE) => ({ opId: 'op1', table: 'process_sale', type: 'rpc', payload: { p_id: id } });

// A fake clock: sleep() moves time, so the bounded wait runs instantly.
function clock() {
  let t = 0;
  return { now: () => t, sleep: async (ms) => { t += ms; } };
}

const fkError = () => Object.assign(
  new Error('insert or update on table "sales_returns" violates foreign key constraint "sales_returns_sale_id_fkey"'),
  { code: '23503', status: 409 },
);

let warn; let error;
beforeEach(() => {
  warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  error = vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { warn.mockRestore(); error.mockRestore(); });

describe('isSaleQueued', () => {
  it('finds a queued process_sale by its p_id only', () => {
    expect(isSaleQueued([saleOp()], SALE)).toBe(true);
    expect(isSaleQueued([saleOp('OTHER')], SALE)).toBe(false);
    expect(isSaleQueued([{ table: 'sales', payload: { p_id: SALE } }], SALE)).toBe(false);
    expect(isSaleQueued([saleOp()], null)).toBe(false);
  });
});

describe('a return on a bill still in the outbox', () => {
  it('waits for the existing sync to send the bill, then sends the return', async () => {
    const c = clock();
    let queue = [saleOp()];
    const flush = vi.fn(async () => { queue = []; }); // the sync sends the bill
    const order = [];
    const send = vi.fn(async () => { order.push('return'); return { data: null, error: null }; });
    const readOps = vi.fn(async () => { order.push(queue.length ? 'bill-waiting' : 'bill-gone'); return queue; });

    const res = await sendReturnAfterBill(
      { localCopy: true, readOps, flush, online: () => true, ...c }, SALE, send,
    );

    expect(res.error).toBeNull();
    expect(flush).toHaveBeenCalledTimes(1);
    expect(send).toHaveBeenCalledTimes(1);
    expect(order[0]).toBe('bill-waiting');
    expect(order.at(-1)).toBe('return');
    expect(order.at(-2)).toBe('bill-gone');
  });

  it('sends at once when the bill is not queued (no sync asked for)', async () => {
    const flush = vi.fn();
    const send = vi.fn(async () => ({ data: null, error: null }));
    await sendReturnAfterBill({ localCopy: true, readOps: async () => [saleOp('OTHER')], flush, ...clock() }, SALE, send);
    expect(flush).not.toHaveBeenCalled();
    expect(send).toHaveBeenCalledTimes(1);
  });

  it('a server-first install has no outbox: the outbox is not read', async () => {
    const readOps = vi.fn(async () => [saleOp()]);
    const send = vi.fn(async () => ({ data: null, error: null }));
    await sendReturnAfterBill({ localCopy: false, readOps, flush: vi.fn(), ...clock() }, SALE, send);
    expect(readOps).not.toHaveBeenCalled();
    expect(send).toHaveBeenCalledTimes(1);
  });
});

describe('the bill cannot be uploaded now', () => {
  it('offline: the return is not sent and the plain message is given', async () => {
    const flush = vi.fn();
    const send = vi.fn();
    const res = await sendReturnAfterBill(
      { localCopy: true, readOps: async () => [saleOp()], flush, online: () => false, ...clock() }, SALE, send,
    );
    expect(send).not.toHaveBeenCalled();
    expect(flush).not.toHaveBeenCalled();
    expect(res.error.message).toBe(BILL_STILL_SAVING);
    expect(res.error.code).toBe(BILL_WAITING_CODE);
    expect(res.error.reason).toBe('offline');
  });

  it('still waiting after the bounded wait: not sent, plain message', async () => {
    const c = clock();
    const flush = vi.fn(async () => {}); // the sync runs but the bill stays (refused, another tab, slow)
    const send = vi.fn();
    const res = await sendReturnAfterBill(
      { localCopy: true, readOps: async () => [saleOp()], flush, online: () => true, maxWaitMs: 10000, ...c }, SALE, send,
    );
    expect(send).not.toHaveBeenCalled();
    expect(flush).toHaveBeenCalledTimes(1);
    expect(res.error.message).toBe(BILL_STILL_SAVING);
    expect(res.error.reason).toBe('timeout');
    expect(c.now()).toBeGreaterThanOrEqual(10000);
    expect(c.now()).toBeLessThan(11000);
  });

  it('goes offline during the wait: stops waiting, not sent', async () => {
    const c = clock();
    let calls = 0;
    const out = await waitForQueuedSale(SALE, {
      readOps: async () => [saleOp()], flush: async () => {},
      online: () => { calls += 1; return calls === 1; }, // online at the start, then dropped
      ...c,
    });
    expect(out).toEqual({ ok: false, reason: 'offline' });
    expect(c.now()).toBeLessThan(1000);
  });

  it('a flush that throws is logged, not raised; the wait still ends', async () => {
    const c = clock();
    const send = vi.fn();
    const res = await sendReturnAfterBill({
      localCopy: true, readOps: async () => [saleOp()], online: () => true, ...c,
      flush: async () => { throw new Error('boom'); },
    }, SALE, send);
    await Promise.resolve();
    expect(send).not.toHaveBeenCalled();
    expect(isBillWaitingError(res.error)).toBe(true);
  });
});

describe('safety net: the server refuses for a missing bill', () => {
  it('maps sales_returns_sale_id_fkey (23503) to the plain message and logs the real error', async () => {
    const real = fkError();
    const res = await sendReturnAfterBill(
      { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE,
      async () => ({ data: null, error: real }),
    );
    expect(res.error.message).toBe(BILL_STILL_SAVING);
    expect(res.error.cause).toBe(real);
    expect(error).toHaveBeenCalledWith(expect.stringContaining('process_sales_return'), real);
  });

  it('leaves every other error as the server said it', async () => {
    const other = Object.assign(new Error('Only 2 can be returned'), { code: 'P0001' });
    const otherFk = Object.assign(new Error('violates foreign key constraint "sales_returns_client_id_fkey"'), { code: '23503' });
    for (const e of [other, otherFk]) {
      const res = await sendReturnAfterBill(
        { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE,
        async () => ({ data: null, error: e }),
      );
      expect(res.error).toBe(e);
    }
  });

  it('isSaleMissingError reads the code and the constraint, from message or details', () => {
    expect(isSaleMissingError(fkError())).toBe(true);
    expect(isSaleMissingError({ code: '23503', message: 'x', details: 'constraint sales_returns_sale_id_fkey' })).toBe(true);
    expect(isSaleMissingError({ code: '23505', message: 'sales_returns_sale_id_fkey' })).toBe(false);
    expect(isSaleMissingError(null)).toBe(false);
  });
});

describe('the Return form sorts it as billWaiting, never "may have gone through"', () => {
  it('even while the browser is offline', () => {
    const had = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    Object.defineProperty(globalThis, 'navigator', { value: { onLine: false }, configurable: true });
    try {
      const err = Object.assign(new Error(BILL_STILL_SAVING), { code: BILL_WAITING_CODE });
      expect(refundFailure(err)).toEqual({ kind: 'billWaiting', hint: null, message: BILL_STILL_SAVING });
    } finally {
      if (had) Object.defineProperty(globalThis, 'navigator', had);
      else delete globalThis.navigator;
    }
  });
});
