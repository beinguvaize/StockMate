import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';
import {
  writeDeliveryDetails, sendDeliveryDetails, deliveryFailureWords, deliveryFieldsOf, heldDeliveryStore, NO_ROW_CODE,
} from './deliveryDetails';
import { BILL_STILL_SAVING, BILL_WAITING_CODE } from './returnWaitsForBill';

/**
 * Delivery details on the invoice of a bill still uploading (lib/deliveryDetails).
 * Sample data is made up.
 */

const SALE = 'SAL-7';
const INV = `INV-${SALE}`;
const FIELDS = deliveryFieldsOf({ deliveryAddress: '12 Test Road', deliveryZone: 'North', deliveryFee: 30 });
const saleOp = () => ({ opId: 'op1', table: 'process_sale', type: 'rpc', payload: { p_id: SALE } });

function clock() {
  let t = 0;
  return { now: () => t, sleep: async (ms) => { t += ms; } };
}
// restUpdate's own words for a PATCH that matched nothing (expectRow).
const noRow = () => new Error(`No matching row was updated in invoices (looked for id=${INV}, tenant_id=T-1). It may have been removed already, or you may not have permission to change it.`);

function memoryStorage() {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) };
}

let warn; let error;
beforeEach(() => {
  warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  error = vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { warn.mockRestore(); error.mockRestore(); });

describe('the fault, from the code', () => {
  const sales = readFileSync(join(process.cwd(), 'src', 'hooks', 'useSales.js'), 'utf8');
  const page = readFileSync(join(process.cwd(), 'src', 'pages', 'sales', 'index.jsx'), 'utf8');
  const supa = readFileSync(join(process.cwd(), 'src', 'lib', 'supabase.js'), 'utf8');

  it('PostgREST answers a PATCH that matched nothing with 204: restUpdate only reports it with expectRow', () => {
    expect(supa).toMatch(/PATCH that matched NOTHING\s+\* with 204 No Content -- a success/);
    expect(supa).toMatch(/if \(expectRow\) \{/);
  });

  it('updateInvoiceDelivery now waits for the bill and asks for the row (expectRow)', () => {
    const fn = sales.slice(sales.indexOf('updateInvoiceDelivery: async'), sales.indexOf('addWaitingInvoice:'));
    expect(fn).toContain('writeDeliveryDetails(');
    expect(fn).toContain('billDeps()');
    expect(fn).toMatch(/restUpdate\('invoices', f, \{ id, tenant_id: tenantId \}, \{ expectRow: true \}\)/);
  });

  it('the sales page keeps the details and reports a failure; it no longer ignores the answer', () => {
    expect(page).not.toMatch(/await updateInvoiceDelivery\(/);
    expect(page).toContain('sendDelivery({ invoiceId: `INV-${result.id}`, saleId: result.id, fields: deliveryFieldsOf(saleData) })');
    expect(page).toContain('<HeldDeliveryBanner');
  });
});

describe('writeDeliveryDetails', () => {
  it('a bill still in the outbox: the existing sync is asked to send it; the details go once it has left', async () => {
    const c = clock();
    let queue = [saleOp()];
    const flush = vi.fn(async () => { queue = []; });
    const order = [];
    const patch = vi.fn(async () => { order.push('patch'); return { error: null }; });
    const res = await writeDeliveryDetails({
      billDeps: { localCopy: true, readOps: async () => { order.push(queue.length ? 'waiting' : 'gone'); return queue; }, flush, online: () => true, ...c },
      patch,
    }, { invoiceId: INV, saleId: SALE, fields: FIELDS });
    expect(res).toEqual({ success: true });
    expect(flush).toHaveBeenCalledTimes(1);
    expect(patch).toHaveBeenCalledWith(INV, FIELDS);
    expect(order.indexOf('patch')).toBeGreaterThan(order.indexOf('gone'));
  });

  it('offline with the bill still in the outbox: nothing is sent, "still being saved"', async () => {
    const patch = vi.fn();
    const res = await writeDeliveryDetails({
      billDeps: { localCopy: true, readOps: async () => [saleOp()], flush: vi.fn(), online: () => false, ...clock() },
      patch,
    }, { invoiceId: INV, saleId: SALE, fields: FIELDS });
    expect(patch).not.toHaveBeenCalled();
    expect(res.error.code).toBe(BILL_WAITING_CODE);
    expect(res.error.message).toBe(BILL_STILL_SAVING);
  });

  it('still in the outbox after the bounded wait: nothing is sent', async () => {
    const patch = vi.fn();
    const res = await writeDeliveryDetails({
      billDeps: { localCopy: true, readOps: async () => [saleOp()], flush: vi.fn(async () => {}), online: () => true, ...clock() },
      patch,
    }, { invoiceId: INV, saleId: SALE, fields: FIELDS });
    expect(patch).not.toHaveBeenCalled();
    expect(res.error.reason).toBe('timeout');
  });

  it('a PATCH that changed no row is a failure, logged, with the server\'s text kept', async () => {
    const res = await writeDeliveryDetails({
      billDeps: { localCopy: true, readOps: async () => [], flush: vi.fn(), online: () => true },
      patch: async () => ({ error: noRow() }),
    }, { invoiceId: INV, saleId: SALE, fields: FIELDS });
    expect(res.error.code).toBe(NO_ROW_CODE);
    expect(res.error.cause.message).toMatch(/^No matching row was updated in invoices/);
    expect(error).toHaveBeenCalled();
  });

  it('a shop with no outbox sends at once, as before', async () => {
    const patch = vi.fn(async () => ({ error: null }));
    const readOps = vi.fn();
    const res = await writeDeliveryDetails({ billDeps: { localCopy: false, readOps, flush: vi.fn() }, patch },
      { invoiceId: INV, saleId: SALE, fields: FIELDS });
    expect(res).toEqual({ success: true });
    expect(readOps).not.toHaveBeenCalled();
  });
});

describe('what the person reads', () => {
  it('bill still uploading: the existing sentence, and the details are kept', () => {
    const w = deliveryFailureWords(Object.assign(new Error(BILL_STILL_SAVING), { code: BILL_WAITING_CODE }));
    expect(w.startsWith(BILL_STILL_SAVING)).toBe(true);
    expect(w).toContain('kept on this device');
  });
  it('a transport failure may have committed: never "Not saved"', () => {
    const w = deliveryFailureWords(new TypeError('Failed to fetch'));
    expect(w).toMatch(/^Couldn't confirm this delivery update\. It may have been saved\./);
    expect(w).not.toMatch(/not saved/i);
  });
  it('a refusal: "not saved" with the server\'s own words', () => {
    expect(deliveryFailureWords(Object.assign(new Error('permission denied for table invoices'), { code: '42501' })))
      .toMatch(/^Delivery details not saved: permission denied for table invoices/);
  });
  it('no invoice row: said plainly', () => {
    const e = Object.assign(new Error('The bill\'s invoice was not found, so the delivery details were not written.'), { code: NO_ROW_CODE });
    expect(deliveryFailureWords(e)).toMatch(/^Delivery details not saved: The bill's invoice was not found/);
  });
});

describe('sendDeliveryDetails: what was typed is never lost', () => {
  const entry = { invoiceId: INV, saleId: SALE, fields: FIELDS };

  it('kept BEFORE sending (a closed tab mid-wait keeps it), let go once written', async () => {
    const storage = memoryStorage();
    const held = heldDeliveryStore(storage, 'T-1');
    let seenWhileSending = null;
    const res = await sendDeliveryDetails({
      update: async () => { seenWhileSending = heldDeliveryStore(storage, 'T-1').list(); return { success: true }; },
      held,
    }, entry);
    expect(res.ok).toBe(true);
    expect(seenWhileSending.map((h) => h.fields.delivery_address)).toEqual(['12 Test Road']);
    expect(held.list()).toEqual([]);
  });

  it('a failure keeps the details with the words, survives a reload, and Try again sends the same fields', async () => {
    const storage = memoryStorage();
    const notify = vi.fn();
    const failed = await sendDeliveryDetails({
      update: async () => ({ error: Object.assign(new Error(BILL_STILL_SAVING), { code: BILL_WAITING_CODE }) }),
      held: heldDeliveryStore(storage, 'T-1'), notify,
    }, entry);
    expect(failed.ok).toBe(false);
    expect(notify).toHaveBeenCalledWith(failed.words);
    // a reload: a new store over the same storage
    const kept = heldDeliveryStore(storage, 'T-1').list();
    expect(kept).toHaveLength(1);
    expect(kept[0]).toMatchObject({ invoiceId: INV, saleId: SALE, fields: FIELDS });
    expect(kept[0].words.startsWith(BILL_STILL_SAVING)).toBe(true);
    // another shop does not see it
    expect(heldDeliveryStore(storage, 'T-2').list()).toEqual([]);

    const update = vi.fn(async () => ({ success: true }));
    const retry = await sendDeliveryDetails({ update, held: heldDeliveryStore(storage, 'T-1') }, kept[0]);
    expect(retry.ok).toBe(true);
    expect(update).toHaveBeenCalledWith(INV, FIELDS, { saleId: SALE });
    expect(heldDeliveryStore(storage, 'T-1').list()).toEqual([]);
  });

  it('a thrown error is a failure too, not a crash', async () => {
    const held = heldDeliveryStore(memoryStorage(), 'T-1');
    const res = await sendDeliveryDetails({ update: async () => { throw new TypeError('Failed to fetch'); }, held }, entry);
    expect(res.ok).toBe(false);
    expect(held.list()).toHaveLength(1);
  });
});
