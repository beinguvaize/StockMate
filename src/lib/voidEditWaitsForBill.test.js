import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';
import {
  sendAfterBill, sendReturnAfterBill, isBillInOutbox, isSaleNotFoundError, isBillWaitingError,
  BILL_STILL_SAVING, BILL_WAITING_CODE,
} from './returnWaitsForBill';
import { classifyWriteFailure, isTransportFailure } from './writeOutcome';
import { editFailureMessage } from '../pages/sales/lib/saleSaveOutcome';

/**
 * Delete, edit, a payment on a bill and "convert to GST invoice" wait for a
 * bill that is still in this device's outbox, as a return does (PR 359).
 */

const SALE = 'SAL-1';
const saleOp = (id = SALE) => ({ opId: 'op1', table: 'process_sale', type: 'rpc', payload: { p_id: id } });
const discountOp = (id = SALE) => ({ opId: 'op2', table: 'sales', type: 'update', payload: { id, discount: 10 } });

function clock() {
  let t = 0;
  return { now: () => t, sleep: async (ms) => { t += ms; } };
}

// The server's own refusals for a bill it does not have.
const deleteMissing = () => Object.assign(new Error(`Sale ${SALE} not found for tenant T-1`), { code: 'P0001' });
const editMissing = () => Object.assign(new Error(`Sale ${SALE} not found`), { code: 'P0001' });

let warn; let error;
beforeEach(() => {
  warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  error = vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { warn.mockRestore(); error.mockRestore(); });

describe('isBillInOutbox', () => {
  it('sees the queued bill, its follow-up updates and ops naming it', () => {
    expect(isBillInOutbox([saleOp()], SALE)).toBe(true);
    expect(isBillInOutbox([discountOp()], SALE)).toBe(true);
    expect(isBillInOutbox([{ table: 'edit_sale', payload: { p_id: SALE } }], SALE)).toBe(true);
    expect(isBillInOutbox([{ table: 'settle_sale_payment', payload: { p_sale_id: SALE } }], SALE)).toBe(true);
  });
  it('ignores other bills and an empty id', () => {
    expect(isBillInOutbox([saleOp('OTHER'), discountOp('OTHER')], SALE)).toBe(false);
    expect(isBillInOutbox([{ table: 'clients', payload: { id: SALE } }], SALE)).toBe(false);
    expect(isBillInOutbox([saleOp()], null)).toBe(false);
  });
});

describe('isSaleNotFoundError: the server\'s "Sale ... not found" only', () => {
  it('delete_sale / settle_sale_payment, edit_sale, dispatch_sale wordings', () => {
    expect(isSaleNotFoundError(deleteMissing())).toBe(true);
    expect(isSaleNotFoundError(editMissing())).toBe(true);
    expect(isSaleNotFoundError(new Error(`Sale not found: ${SALE}`))).toBe(true);
  });
  it('anything else is not it', () => {
    expect(isSaleNotFoundError(new Error('This bill has a return; reverse the return first.'))).toBe(false);
    expect(isSaleNotFoundError(new Error('User not found or has no tenant assignment'))).toBe(false);
    expect(isSaleNotFoundError(new Error('Invoice INV-1 not found'))).toBe(false);
    expect(isSaleNotFoundError(new Error('Failed to fetch'))).toBe(false);
    expect(isSaleNotFoundError(null)).toBe(false);
  });
});

describe.each([
  ['delete_sale', deleteMissing],
  ['edit_sale', editMissing],
  ['settle_sale_payment', deleteMissing],
])('%s on a bill still in the outbox', (rpc, missing) => {
  it('waits for the existing sync to upload the bill AND its follow-ups, then sends', async () => {
    const c = clock();
    let queue = [saleOp(), discountOp()];
    // The sync sends the bill first, then (next poll) its discount update.
    const flush = vi.fn(async () => { queue = [discountOp()]; });
    const order = [];
    const readOps = vi.fn(async () => {
      order.push(queue.length ? 'waiting' : 'gone');
      const now = queue;
      if (queue.length && !queue.some((o) => o.table === 'process_sale')) queue = [];
      return now;
    });
    const send = vi.fn(async () => { order.push('send'); return { data: null, error: null }; });

    const res = await sendAfterBill({ localCopy: true, readOps, flush, online: () => true, ...c }, SALE, send, { rpc });

    expect(res.error).toBeNull();
    expect(flush).toHaveBeenCalledTimes(1);
    expect(send).toHaveBeenCalledTimes(1);
    expect(order[0]).toBe('waiting');
    expect(order.at(-2)).toBe('gone');
    expect(order.at(-1)).toBe('send');
  });

  it('not queued: sent at once, no sync asked for', async () => {
    const flush = vi.fn();
    const send = vi.fn(async () => ({ data: null, error: null }));
    await sendAfterBill({ localCopy: true, readOps: async () => [], flush, ...clock() }, SALE, send, { rpc });
    expect(flush).not.toHaveBeenCalled();
    expect(send).toHaveBeenCalledTimes(1);
  });

  it('offline: not sent, plain message, no sync', async () => {
    const flush = vi.fn();
    const send = vi.fn();
    const res = await sendAfterBill(
      { localCopy: true, readOps: async () => [saleOp()], flush, online: () => false, ...clock() }, SALE, send, { rpc },
    );
    expect(send).not.toHaveBeenCalled();
    expect(flush).not.toHaveBeenCalled();
    expect(res.error.message).toBe(BILL_STILL_SAVING);
    expect(res.error.code).toBe(BILL_WAITING_CODE);
    expect(res.error.reason).toBe('offline');
    expect(warn).toHaveBeenCalledWith(expect.stringContaining(`${rpc} was not sent`));
  });

  it('still queued after the bounded 10 s wait: not sent, plain message', async () => {
    const c = clock();
    const flush = vi.fn(async () => {});
    const send = vi.fn();
    const res = await sendAfterBill(
      { localCopy: true, readOps: async () => [saleOp()], flush, online: () => true, ...c }, SALE, send, { rpc },
    );
    expect(send).not.toHaveBeenCalled();
    expect(res.error.message).toBe(BILL_STILL_SAVING);
    expect(res.error.reason).toBe('timeout');
    expect(c.now()).toBeGreaterThanOrEqual(10000);
    expect(c.now()).toBeLessThan(11000);
  });

  it('safety net: the server\'s "not found" is mapped, the real error logged and kept', async () => {
    const real = missing();
    const res = await sendAfterBill(
      { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE,
      async () => ({ data: null, error: real }), { rpc },
    );
    expect(res.error.message).toBe(BILL_STILL_SAVING);
    expect(res.error.cause).toBe(real);
    expect(error).toHaveBeenCalledWith(expect.stringContaining(rpc), real);
  });

  it('the bill is not known on this device: the server\'s words stand', async () => {
    const real = missing();
    const res = await sendAfterBill(
      { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE,
      async () => ({ data: null, error: real }), { rpc, mapMissing: false },
    );
    expect(res.error).toBe(real);
  });

  it('every other error comes back as the server said it', async () => {
    for (const e of [
      Object.assign(new Error('This bill has a GST invoice; cancel the invoice first.'), { code: 'P0001' }),
      Object.assign(new Error('Access denied'), { code: '42501' }),
      new Error('Failed to fetch'),
    ]) {
      const res = await sendAfterBill(
        { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE,
        async () => ({ data: null, error: e }), { rpc },
      );
      expect(res.error).toBe(e);
    }
  });
});

describe('a server-first install has no outbox', () => {
  it('the outbox is not read and the write is sent as before', async () => {
    const readOps = vi.fn(async () => [saleOp()]);
    const send = vi.fn(async () => ({ data: null, error: null }));
    await sendAfterBill({ localCopy: false, readOps, flush: vi.fn(), ...clock() }, SALE, send, { rpc: 'delete_sale' });
    expect(readOps).not.toHaveBeenCalled();
    expect(send).toHaveBeenCalledTimes(1);
  });
});

describe('a send that throws (a stalled delete) is the caller\'s, as before', () => {
  it('rejects with the same error', async () => {
    const stall = new Error('Request timed out. Check your connection.');
    await expect(sendAfterBill(
      { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE,
      async () => { throw stall; }, { rpc: 'delete_sale' },
    )).rejects.toBe(stall);
  });
});

describe('returns keep PR 359 rules', () => {
  it('a return waits for process_sale only, not its follow-up updates', async () => {
    const send = vi.fn(async () => ({ data: null, error: null }));
    const flush = vi.fn();
    await sendReturnAfterBill({ localCopy: true, readOps: async () => [discountOp()], flush, ...clock() }, SALE, send);
    expect(flush).not.toHaveBeenCalled();
    expect(send).toHaveBeenCalledTimes(1);
  });
  it('a return\'s "Sale ... not found" is not remapped (only its foreign-key refusal is)', async () => {
    const e = editMissing();
    const res = await sendReturnAfterBill(
      { localCopy: true, readOps: async () => [], flush: vi.fn(), ...clock() }, SALE, async () => ({ data: null, error: e }),
    );
    expect(res.error).toBe(e);
  });
});

describe('what the screens say', () => {
  const held = () => Object.assign(new Error(BILL_STILL_SAVING), { code: BILL_WAITING_CODE });
  const withNavigator = (onLine, fn) => {
    const had = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    Object.defineProperty(globalThis, 'navigator', { value: { onLine }, configurable: true });
    try { fn(); } finally {
      if (had) Object.defineProperty(globalThis, 'navigator', had);
      else delete globalThis.navigator;
    }
  };

  it('Delete bill: "Not deleted" with the plain sentence, never "could not confirm", even offline', () => {
    withNavigator(false, () => {
      expect(isTransportFailure(held())).toBe(false);
      const f = classifyWriteFailure(held(), { noun: 'delete' });
      expect(f.maySaved).toBe(false);
      expect(f.detail).toBe(BILL_STILL_SAVING);
    });
  });

  it('Edit: the plain sentence alone', () => {
    expect(editFailureMessage({ error: held(), id: SALE })).toBe(BILL_STILL_SAVING);
  });

  it('other failures keep their old wording', () => {
    expect(editFailureMessage({ error: new Error('Cannot edit a sale that has returns.') }))
      .toBe('Update failed: Cannot edit a sale that has returns.');
    withNavigator(false, () => {
      expect(isTransportFailure(new Error('anything'))).toBe(true);
    });
  });
});

describe('useSales wiring (read from the source: the hook needs the app shell)', () => {
  const SRC = readFileSync(join(process.cwd(), 'src', 'hooks', 'useSales.js'), 'utf8');
  const between = (a, b) => {
    const i = SRC.indexOf(a);
    const j = SRC.indexOf(b, i + a.length);
    expect(i).toBeGreaterThan(-1);
    expect(j).toBeGreaterThan(i);
    return SRC.slice(i, j);
  };

  it('delete waits for the bill, then sends delete_sale under the time limit', () => {
    const body = between('const remove = async', 'const settlePayment');
    expect(body).toMatch(/afterBill\(id, 'delete_sale', \(\) => withTimeLimit\(restRpc\('delete_sale'/);
  });

  it('edit waits for the bill, and a held edit is not read as "may have gone through"', () => {
    const body = between('editSale: async', 'deleteSale: remove');
    expect(body).toMatch(/afterBill\(id, 'edit_sale', \(\) => restRpc\('edit_sale', editParams\)\)/);
    expect(body.indexOf('isBillWaitingError(error)')).toBeGreaterThan(-1);
    expect(body.indexOf('isBillWaitingError(error)')).toBeLessThan(body.indexOf('isOfflineError(error)'));
    // The desktop queue path is untouched.
    expect(body).toMatch(/queueFirst\(\[\s*\{ table: 'edit_sale', type: 'rpc', payload: editParams \},?\s*\]/);
  });

  it('a payment on a bill and convert-to-invoice wait too', () => {
    expect(between('const settlePayment', 'return {')).toMatch(/afterBill\(saleId, 'settle_sale_payment'/);
    expect(between('convertSaleToInvoice: async', 'processSalesReturn')).toMatch(/afterBill\(saleId, 'convert_sale_to_invoice'/);
  });

  it('only CALLS the existing outbox read and syncNow', () => {
    const deps = between('const billDeps = () =>', '});');
    expect(deps).toMatch(/readOps: allOps/);
    expect(deps).toMatch(/\.syncNow\(\)/);
  });

  it('maps "not found" only for a bill this device knows', () => {
    expect(SRC).toMatch(/mapMissing: knownHere\(saleId\)/);
  });
});

it('isBillWaitingError is the one test the screens use', () => {
  expect(isBillWaitingError({ code: BILL_WAITING_CODE })).toBe(true);
  expect(isBillWaitingError(new Error('x'))).toBe(false);
});
