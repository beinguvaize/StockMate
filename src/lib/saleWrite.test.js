import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { sendSale } from './saleWrite';
import {
  saleFailureMessage, saleIdForAttempt, saleSignature, SALE_NOT_SAVED_OFFLINE, SALE_UNCONFIRMED,
} from '../pages/sales/lib/saleSaveOutcome';

/**
 * A sale is only ever reported as recorded when it is: queued on disk, or
 * accepted by the server. Every other branch says what is actually known.
 */

const OPS = [
  { table: 'process_sale', type: 'rpc', payload: { p_id: 'SAL-X' } },
  { table: 'sales', type: 'update', payload: { id: 'SAL-X', amount_received: 500 } },
];
const ARGS = { id: 'SAL-X', rpcParams: { p_id: 'SAL-X' }, saleOps: OPS };
const notSavedStop = { success: false, data: null, error: { code: 'LOCAL_WRITE_FAILED', message: 'Not saved. ...' } };

const deps = (over = {}) => ({
  isElectron: () => true,
  queueFirst: vi.fn(async () => ({ queued: true, opIds: ['a', 'b'], stop: null })),
  queueAfterTransportFailure: vi.fn(async () => true),
  restRpc: vi.fn(async () => ({ error: null })),
  isOfflineError: (e) => /failed to fetch/i.test(String(e?.message || e)),
  ...over,
});

describe('sendSale', () => {
  it('desktop, queued: every op of the sale goes to the queue in one call, no network', async () => {
    const d = deps();
    expect(await sendSale(d, ARGS)).toEqual({ kind: 'queued' });
    expect(d.queueFirst).toHaveBeenCalledWith(OPS, 'placeSale SAL-X');
    expect(d.restRpc).not.toHaveBeenCalled();
  });

  it('desktop, local write failed, OFFLINE: notSaved, nothing sent', async () => {
    const d = deps({ queueFirst: vi.fn(async () => ({ queued: false, stop: notSavedStop })) });
    expect(await sendSale(d, ARGS)).toEqual({ kind: 'notSaved', stop: notSavedStop });
    expect(d.restRpc).not.toHaveBeenCalled();
  });

  it('desktop, local write failed, ONLINE: sent to the server, and the server answer is reported', async () => {
    const d = deps({ queueFirst: vi.fn(async () => ({ queued: false, stop: null })) });
    expect(await sendSale(d, ARGS)).toEqual({ kind: 'sent' });
    expect(d.restRpc).toHaveBeenCalledWith('process_sale', { p_id: 'SAL-X' });

    const refused = { message: 'CREDIT_LIMIT_EXCEEDED: limit reached' };
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const d2 = deps({ queueFirst: vi.fn(async () => ({ queued: false, stop: null })), restRpc: vi.fn(async () => ({ error: refused })) });
    expect(await sendSale(d2, ARGS)).toEqual({ kind: 'rejected', error: refused });
  });

  it('connection dropped and cannot queue: unconfirmed, NOT "not saved"', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const drop = new TypeError('Failed to fetch');
    const d = deps({
      queueFirst: vi.fn(async () => ({ queued: false, stop: null })),
      restRpc: vi.fn(async () => ({ error: drop })),
      queueAfterTransportFailure: vi.fn(async () => false),
    });
    expect(await sendSale(d, ARGS)).toEqual({ kind: 'unconfirmed', error: drop });
  });

  it('web, connection dropped, queue works: queuedAfterDrop with ALL the sale ops', async () => {
    const d = deps({ isElectron: () => false, restRpc: vi.fn(async () => ({ error: new TypeError('Failed to fetch') })) });
    expect(await sendSale(d, ARGS)).toEqual({ kind: 'queuedAfterDrop' });
    expect(d.queueFirst).not.toHaveBeenCalled();
    expect(d.queueAfterTransportFailure).toHaveBeenCalledWith(OPS, 'placeSale SAL-X');
  });
});

describe('what the till says', () => {
  it('local write failed offline: plain "Bill NOT saved", bill kept, nothing printed', () => {
    expect(saleFailureMessage({ error: notSavedStop.error, notSaved: true })).toBe(SALE_NOT_SAVED_OFFLINE);
    expect(SALE_NOT_SAVED_OFFLINE).toMatch(/^Bill NOT saved\./);
    expect(SALE_NOT_SAVED_OFFLINE).toMatch(/Nothing was printed/);
    expect(SALE_NOT_SAVED_OFFLINE).toMatch(/still on screen/);
  });

  it('server unreachable: "Couldn\'t confirm", never "not saved"', () => {
    const msg = saleFailureMessage({ error: new TypeError('Failed to fetch'), unconfirmed: true });
    expect(msg).toBe(SALE_UNCONFIRMED);
    expect(msg).not.toMatch(/not saved/i);
    expect(msg).toMatch(/may have been saved/);
  });

  it('other failures keep the caller\'s own wording', () => {
    expect(saleFailureMessage({ error: { message: 'CREDIT_LIMIT_EXCEEDED: x' } })).toBeNull();
    expect(saleFailureMessage({ success: true })).toBeNull();
  });

  it('retry after an unconfirmed attempt resends the SAME id only for the SAME bill', () => {
    const bill = { id: null, items: [{ productId: 'p', quantity: 2 }], totalAmount: 100 };
    const sig = saleSignature(bill);
    let n = 0;
    const fresh = () => `SAL-NEW${++n}`;
    expect(saleIdForAttempt(null, sig, fresh)).toBe('SAL-NEW1');
    expect(saleIdForAttempt({ id: 'SAL-OLD', sig }, sig, fresh)).toBe('SAL-OLD');
    const changed = saleSignature({ ...bill, totalAmount: 120 });
    expect(saleIdForAttempt({ id: 'SAL-OLD', sig }, changed, fresh)).toBe('SAL-NEW2');
    // The id itself is not part of the signature.
    expect(saleSignature({ ...bill, id: 'SAL-OLD' })).toBe(sig);
  });

  it('the POS returns before clearing the cart or printing when the message applies', () => {
    const here = dirname(fileURLToPath(import.meta.url));
    const src = readFileSync(join(here, '..', 'pages', 'sales', 'components', 'InvoiceBuilder.jsx'), 'utf8')
      .replace(/\r\n/g, '\n'); // a Windows checkout may hold CRLF
    const at = (needle) => { const i = src.indexOf(needle); expect(i).toBeGreaterThan(-1); return i; };
    const guard = at('const plain = saleFailureMessage(result);');
    const ret = src.indexOf('return;', guard);
    expect(ret).toBeGreaterThan(guard);
    expect(ret).toBeLessThan(at('setPrintSale({\n          id: saleId,'));
    expect(ret).toBeLessThan(at('setCart([]);\n      setDiscount'));
  });
});
