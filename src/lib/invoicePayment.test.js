import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  planInvoicePayment, optimisticAfterPayment, sendInvoicePayment, invoicePaymentKey, takeRepeat,
} from './invoicePayment';
import { clearAllPending, keepPending, pendingPayment } from './unsurePayments';
import { createResendKeys } from './resendKeys';
import { holdGate } from './moneyGate';

/**
 * Record payment on an invoice goes through the server's payment function,
 * never a write of the invoice row; it is queued first where bills are kept on
 * the device, and every outcome is named truthfully.
 */

const TENANT = '00000000-0000-4000-8000-000000000001';
const INV = {
  id: 'INV-SAL-1', invoice_number: 'INV/26-27/0007', sale_id: 'SAL-1', client_id: 'CLI-1',
  grand_total: 1000, paid_amount: 200, payment_status: 'PARTIAL', status: 'ISSUED',
};
const SALE = { id: 'SAL-1', shopId: 'CLI-1', totalAmount: 1000, paidAmount: 200, paymentMethod: 'CREDIT', paymentStatus: 'PARTIAL' };
const WALKIN_INV = { ...INV, id: 'INV-SAL-2', sale_id: 'SAL-2', client_id: null };
const WALKIN_SALE = { id: 'SAL-2', shopId: null, totalAmount: 1000, paidAmount: 200, paymentMethod: 'CASH', paymentStatus: 'PARTIAL' };
const ARGS = { invoice: INV, sale: SALE, amount: 300, tenantId: TENANT, userId: 'U-1', today: '2026-12-11' };

let n = 0;
const keys = () => createResendKeys(() => `op-${++n}`);
const drop = () => new TypeError('Failed to fetch');
const deps = (over = {}) => ({
  localCopy: false,
  offline: () => false,
  gate: holdGate(),
  keys: keys(),
  restRpc: vi.fn(async () => ({ data: {}, error: null })),
  queueFirst: vi.fn(async () => ({ queued: true, opIds: ['q1'], stop: null })),
  queueAfterTransportFailure: vi.fn(async () => true),
  isOfflineError: (e) => /failed to fetch/i.test(String(e?.message || e)),
  ...over,
});

beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}); });

describe('planInvoicePayment: which server function', () => {
  it('a client bill: settle_client_payment on THIS bill (p_bills), the op id as the receipt id', () => {
    const p = planInvoicePayment({ ...ARGS, opId: 'op-x' });
    expect(p.fn).toBe('settle_client_payment');
    expect(p.payload).toEqual({
      p_id: 'op-x', p_tenant_id: TENANT, p_client_id: 'CLI-1', p_amount: 300, p_date: '2026-12-11',
      p_method: 'CASH', p_notes: 'Payment on invoice INV/26-27/0007', p_recorded_by: 'U-1', p_bills: ['SAL-1'],
    });
  });

  it('a walk-in bill: settle_sale_payment with the op id', () => {
    const p = planInvoicePayment({ ...ARGS, invoice: WALKIN_INV, sale: WALKIN_SALE, opId: 'op-y' });
    expect(p.fn).toBe('settle_sale_payment');
    expect(p.payload).toEqual({
      p_sale_id: 'SAL-2', p_amount: 300, p_tenant_id: TENANT, p_method: 'CASH', p_date: '2026-12-11', p_op_id: 'op-y',
    });
  });

  it('the bill is not loaded here (e.g. still waiting to be sent): the invoice says whose it is', () => {
    expect(planInvoicePayment({ ...ARGS, sale: null, opId: 'o' }).fn).toBe('settle_client_payment');
    expect(planInvoicePayment({ ...ARGS, invoice: WALKIN_INV, sale: null, opId: 'o' }).fn).toBe('settle_sale_payment');
  });

  it("the bill's own client wins over the invoice's copy", () => {
    const p = planInvoicePayment({ ...ARGS, invoice: { ...INV, client_id: null }, opId: 'o' });
    expect(p.payload.p_client_id).toBe('CLI-1');
  });

  it('refuses what neither function can put on the books, in plain words', () => {
    const r = (over) => planInvoicePayment({ ...ARGS, opId: 'o', ...over }).error?.code;
    expect(r({ invoice: { ...INV, sale_id: null } })).toBe('INVOICE_HAS_NO_BILL');
    expect(r({ sale: { ...SALE, voided_at: '2026-12-01' } })).toBe('BILL_NOT_LIVE');
    expect(r({ sale: { ...SALE, deleted_at: '2026-12-01' } })).toBe('BILL_NOT_LIVE');
    expect(r({ invoice: { ...INV, status: 'CANCELLED' } })).toBe('INVOICE_NOT_LIVE');
    expect(r({ amount: 801 })).toBe('ABOVE_BALANCE');
    expect(r({ amount: 0 })).toBe('BAD_AMOUNT');
    expect(r({ amount: 800 })).toBeUndefined();
  });
});

describe('sendInvoicePayment, server first (no device copy)', () => {
  it('full payment: one call, nothing written to the invoice row', async () => {
    const d = deps();
    const out = await sendInvoicePayment(d, { ...ARGS, amount: 800 });
    expect(out.kind).toBe('sent');
    expect(d.restRpc).toHaveBeenCalledTimes(1);
    expect(d.restRpc.mock.calls[0][0]).toBe('settle_client_payment');
    expect(d.restRpc.mock.calls[0][1].p_amount).toBe(800);
    expect(d.queueFirst).not.toHaveBeenCalled();
  });

  it('part payment: the same one call', async () => {
    const d = deps();
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('sent');
    expect(d.restRpc).toHaveBeenCalledTimes(1);
    expect(d.restRpc.mock.calls[0][1].p_amount).toBe(300);
  });

  it("a refusal comes back in the server's own words", async () => {
    const refused = { message: 'Bill SAL-1 was voided or deleted. Refresh the list and tick the bills again.', hint: 'BILL_NOT_LIVE' };
    const d = deps({ restRpc: vi.fn(async () => ({ error: refused })) });
    expect(await sendInvoicePayment(d, ARGS)).toMatchObject({ kind: 'rejected', error: refused });
  });

  it('a refusal made here sends nothing', async () => {
    const d = deps();
    const out = await sendInvoicePayment(d, { ...ARGS, invoice: { ...INV, sale_id: null } });
    expect(out.kind).toBe('refused');
    expect(d.restRpc).not.toHaveBeenCalled();
  });

  it('pressing Record again after a dropped connection resends the SAME id; a later payment gets a new one', async () => {
    const rpc = vi.fn()
      .mockResolvedValueOnce({ error: drop() })
      .mockResolvedValueOnce({ data: { duplicate: true }, error: null })
      .mockResolvedValueOnce({ data: {}, error: null });
    const d = deps({ restRpc: rpc });
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('unconfirmed');
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('sent');
    expect(rpc.mock.calls[1][1].p_id).toBe(rpc.mock.calls[0][1].p_id);
    await sendInvoicePayment(d, ARGS);
    expect(rpc.mock.calls[2][1].p_id).not.toBe(rpc.mock.calls[0][1].p_id);
  });

  it('a walk-in resend carries the same p_op_id', async () => {
    const rpc = vi.fn().mockResolvedValueOnce({ error: { message: 'deadlock detected' } }).mockResolvedValueOnce({ error: null });
    const d = deps({ restRpc: rpc });
    const a = { ...ARGS, invoice: WALKIN_INV, sale: WALKIN_SALE };
    expect((await sendInvoicePayment(d, a)).kind).toBe('rejected');
    expect((await sendInvoicePayment(d, a)).kind).toBe('sent');
    expect(rpc.mock.calls[1][1].p_op_id).toBe(rpc.mock.calls[0][1].p_op_id);
  });

  it('a dropped connection is "could not confirm", never "Not saved"', async () => {
    const err = drop();
    const d = deps({ restRpc: vi.fn(async () => ({ error: err })) });
    expect(await sendInvoicePayment(d, ARGS)).toMatchObject({ kind: 'unconfirmed', error: err });
  });

  it('online with an unconfirmed figure: held, nothing sent or queued', async () => {
    const gate = holdGate({ savedCopy: true, updating: true });
    const d = deps({ gate });
    const out = await sendInvoicePayment(d, ARGS);
    expect(out.kind).toBe('held');
    expect(out.error.held).toBe(true);
    expect(d.restRpc).not.toHaveBeenCalled();
    expect(d.queueFirst).not.toHaveBeenCalled();
  });
});

describe('sendInvoicePayment, device copy (desktop or local-first web)', () => {
  it('queued first: one rpc op in the outbox, no network', async () => {
    const d = deps({ localCopy: true });
    const out = await sendInvoicePayment(d, ARGS);
    expect(out.kind).toBe('queued');
    expect(d.queueFirst).toHaveBeenCalledTimes(1);
    const [op] = d.queueFirst.mock.calls[0];
    expect(op).toMatchObject({ table: 'settle_client_payment', type: 'rpc' });
    expect(op.payload.p_bills).toEqual(['SAL-1']);
    expect(d.restRpc).not.toHaveBeenCalled();
  });

  it('still held when ONLINE on an unconfirmed figure', async () => {
    const d = deps({ localCopy: true, gate: holdGate({ savedCopy: true, error: new Error('x') }) });
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('held');
    expect(d.queueFirst).not.toHaveBeenCalled();
  });

  it('OFFLINE on a device copy: not held, queued; the server checks it at sync', async () => {
    const d = deps({ localCopy: true, offline: () => true, gate: holdGate({ savedCopy: true, error: new Error('x') }) });
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('queued');
  });

  it('the device could not keep it and there is no connection: not saved, nothing sent', async () => {
    const stop = { success: false, data: null, error: { code: 'LOCAL_WRITE_FAILED', message: 'Not saved.' } };
    const d = deps({ localCopy: true, offline: () => true, queueFirst: vi.fn(async () => ({ queued: false, stop })) });
    expect(await sendInvoicePayment(d, ARGS)).toMatchObject({ kind: 'notSaved', stop });
    expect(d.restRpc).not.toHaveBeenCalled();
  });

  it('the device could not keep it but is online: sent now, and the answer reported', async () => {
    const d = deps({ localCopy: true, queueFirst: vi.fn(async () => ({ queued: false, stop: null })) });
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('sent');
    expect(d.restRpc).toHaveBeenCalledTimes(1);
  });

  it('sent now and the connection drops: kept for replay under the same id', async () => {
    const d = deps({
      localCopy: true,
      queueFirst: vi.fn(async () => ({ queued: false, stop: null })),
      restRpc: vi.fn(async () => ({ error: drop() })),
    });
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('queuedAfterDrop');
    const sentId = d.restRpc.mock.calls[0][1].p_id;
    expect(d.queueAfterTransportFailure.mock.calls[0][0].payload.p_id).toBe(sentId);
  });
});

/**
 * A small outbox + server, to check order and once-only: the outbox replays
 * FIFO like syncEngine.pushOutbox, and the server records an op id once, as
 * settle_client_payment's processed_ops guard does.
 */
function world() {
  const outbox = [];
  const server = { sales: new Set(), receipts: new Map(), calls: [] };
  const rpc = vi.fn(async (fn, p) => {
    server.calls.push(fn);
    if (fn === 'process_sale') { server.sales.add(p.p_id); return { error: null }; }
    if (fn === 'settle_client_payment') {
      if (server.receipts.has(p.p_id)) return { data: { duplicate: true }, error: null };
      for (const b of p.p_bills || []) {
        if (!server.sales.has(b)) return { error: { message: `Bill ${b} was not found in this shop.` } };
      }
      server.receipts.set(p.p_id, p.p_amount);
      return { data: {}, error: null };
    }
    return { error: null };
  });
  const queueFirst = vi.fn(async (ops) => {
    for (const op of [].concat(ops)) outbox.push(op);
    return { queued: true, opIds: [String(outbox.length)], stop: null };
  });
  const sync = async () => {
    while (outbox.length) {
      const op = outbox[0];
      const { error } = await rpc(op.table, op.payload);
      if (error) return error;
      outbox.shift();
    }
    return null;
  };
  return { outbox, server, rpc, queueFirst, sync };
}

describe('queued payments reach the server once, behind their bill', () => {
  it('queued offline, then synced: recorded exactly once, even if the sync runs twice', async () => {
    const w = world();
    w.server.sales.add('SAL-1');
    const d = deps({ localCopy: true, offline: () => true, queueFirst: w.queueFirst, restRpc: w.rpc });
    expect((await sendInvoicePayment(d, ARGS)).kind).toBe('queued');
    expect(w.rpc).not.toHaveBeenCalled();
    const queued = { ...w.outbox[0] };
    expect(await w.sync()).toBeNull();
    // The same op replayed (a sync that sent it but lost the answer).
    w.outbox.push(queued);
    expect(await w.sync()).toBeNull();
    expect(w.server.receipts.size).toBe(1);
    expect([...w.server.receipts.values()]).toEqual([300]);
  });

  it('a payment on a bill still waiting to be sent goes AFTER that bill', async () => {
    const w = world();
    // The sale was rung up on this device and is still in the outbox.
    await w.queueFirst([{ table: 'process_sale', type: 'rpc', payload: { p_id: 'SAL-1' } }]);
    const d = deps({ localCopy: true, queueFirst: w.queueFirst, restRpc: w.rpc });
    expect((await sendInvoicePayment(d, { ...ARGS, sale: null })).kind).toBe('queued');
    expect(w.outbox.map((o) => o.table)).toEqual(['process_sale', 'settle_client_payment']);
    expect(await w.sync()).toBeNull();
    expect(w.server.calls).toEqual(['process_sale', 'settle_client_payment']);
    expect(w.server.receipts.size).toBe(1);
  });
});

describe('optimisticAfterPayment: what the screen shows until the server copy lands', () => {
  it('part payment moves the invoice, its bill and the client', () => {
    const r = optimisticAfterPayment({ invoice: INV, sale: SALE, client: { id: 'CLI-1', outstanding_balance: 1500 }, amount: 300 });
    expect(r.invoice).toMatchObject({ paid_amount: 500, payment_status: 'PARTIAL' });
    expect(r.sale).toMatchObject({ paidAmount: 500, paymentStatus: 'PARTIAL' });
    expect(r.client).toMatchObject({ outstanding_balance: 1200 });
  });

  it('the full balance shows PAID; nothing goes past the total or below zero', () => {
    const r = optimisticAfterPayment({ invoice: INV, sale: SALE, client: { id: 'CLI-1', outstanding_balance: 100 }, amount: 800 });
    expect(r.invoice).toMatchObject({ paid_amount: 1000, payment_status: 'PAID' });
    expect(r.sale).toMatchObject({ paidAmount: 1000, paymentStatus: 'PAID' });
    expect(r.client.outstanding_balance).toBe(0);
  });

  it('a walk-in invoice with no bill loaded moves the invoice only', () => {
    const r = optimisticAfterPayment({ invoice: WALKIN_INV, amount: 100 });
    expect(r.invoice.paid_amount).toBe(300);
    expect(r.sale).toBeNull();
    expect(r.client).toBeNull();
  });
});

describe('invoicePaymentKey', () => {
  it('same invoice and amount is the same payment; a different amount is another', () => {
    expect(invoicePaymentKey('INV-1', 300)).toBe(invoicePaymentKey('INV-1', '300'));
    expect(invoicePaymentKey('INV-1', 300)).not.toBe(invoicePaymentKey('INV-1', 301));
  });
});

describe('sendInvoicePayment, an earlier payment has no answer', () => {
  const T = 'shop-of-lost-payments';
  const prior = { id: 'P-OLD', amount: 300, method: 'CASH', date: '2026-12-01', bill: 'SAL-1', checked: true };
  const note = () => pendingPayment(T, 'CLI-1');
  beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}); clearAllPending(); });
  afterEach(() => { clearAllPending(); vi.restoreAllMocks(); });

  it('a gateway that gave up is no answer: noted, with the id it went under', async () => {
    const d = deps({ restRpc: vi.fn(async () => ({ error: { message: 'failed (504)', status: 504 } })) });
    await sendInvoicePayment(d, { ...ARGS, tenantId: T });
    expect(note()).toMatchObject({ id: d.restRpc.mock.calls[0][1].p_id, amount: 300, bill: 'SAL-1' });
  });
  it('refused: nothing is noted, and an earlier note stays as it was', async () => {
    const d = deps({ restRpc: vi.fn(async () => ({ error: { message: 'the day is closed', code: 'P0001', status: 400 } })) });
    await sendInvoicePayment(d, { ...ARGS, tenantId: T });
    expect(note()).toBeNull();
    keepPending(T, 'CLI-1', prior); await sendInvoicePayment(d, { ...ARGS, tenantId: T });
    expect(note()).toMatchObject(prior);
  });
  it('queued on the device: the same payment keeps the id, another amount is one of its own', async () => {
    const d = deps({ localCopy: true });
    keepPending(T, 'CLI-1', prior); await sendInvoicePayment(d, { ...ARGS, tenantId: T });
    keepPending(T, 'CLI-1', prior); await sendInvoicePayment(d, { ...ARGS, tenantId: T, amount: 200 });
    const ids = d.queueFirst.mock.calls.map(([op]) => op.payload.p_id);
    expect(ids[0]).toBe('P-OLD'); expect(ids[1]).toBeTruthy(); expect(ids[1]).not.toBe('P-OLD');
    expect(note()).toBeNull();
  });
  it('only a repeat of an earlier payment is told as one', async () => {
    const d = deps({ restRpc: vi.fn(async () => ({ data: { duplicate: true, payment_row_amount: 0 }, error: null })) });
    await sendInvoicePayment(d, { ...ARGS, tenantId: T });
    expect(takeRepeat(INV.id)).toBeNull();
    keepPending(T, 'CLI-1', prior); await sendInvoicePayment(d, { ...ARGS, tenantId: T });
    expect(takeRepeat(INV.id)).toEqual({ amount: 300, deleted: true });
    expect(takeRepeat(INV.id)).toBeNull();
  });
});
