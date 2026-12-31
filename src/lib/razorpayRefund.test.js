// Paid but not applied -> automatic full refund (migration 20270182): the
// edge-function side, run with fakes. Never calls Razorpay: every fetch is
// a stub, the keys are made-up strings.
import { describe, it, expect } from 'vitest';
import { hmacHex } from '../../supabase/functions/_shared/razorpay.ts';
import {
  handleVerifyPayment, handleWebhook, handleRefundRetry, processRefund, NOT_APPLIED_MESSAGE,
} from '../../supabase/functions/_shared/billingHandlers.ts';

const KEY_ID = 'rzp_test_fakeid';
const KEY_SECRET = 'unit-test-not-a-real-secret';
const WH_SECRET = 'unit-test-webhook-secret';
const TENANT = '00000000-0000-0000-0000-0000000000bb';
const PAY = 'pay_B2';
const ORDER = 'order_B';
const KEY = 'blrf_pay_B2_g1';

const json = (b, status = 200) => new Response(JSON.stringify(b), { status, headers: { 'content-type': 'application/json' } });
const post = (body, { token = 'jwt', headers = {} } = {}) => new Request('https://x/fn', {
  method: 'POST',
  headers: { 'content-type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}), ...headers },
  body: typeof body === 'string' ? body : JSON.stringify(body),
});

/**
 * A fake database with the 20270182 refund state machine, just enough to
 * prove the edge side never asks Razorpay twice and stores every answer.
 */
function fakeDb({ grant, mode = 'test' } = {}) {
  const row = { status: 'pending', amount: 299900, gen: 1, refund_id: null, last_error: null, attempts: 0 };
  const rpc = {
    grant_paid_plan: () => ({ data: grant ?? { ok: false, reason: 'order_superseded', not_applied: true, refund_due: true, current_plan: 'PRO', plan_paid_until: '2027-06-10T00:00:00Z' }, error: null }),
    billing_refund_claim: ({ p_mode }) => {
      if (p_mode !== mode) return { data: { claimed: false, reason: 'mode_mismatch' }, error: null };
      if (!['pending', 'failed'].includes(row.status)) return { data: { claimed: false, reason: row.status === 'processing' ? 'in_progress' : 'done', razorpay_refund_id: row.refund_id }, error: null };
      row.status = 'processing'; row.attempts += 1;
      return { data: { claimed: true, payment_id: PAY, order_id: ORDER, amount_paise: row.amount, reason: 'order_superseded', attempt: row.attempts, idempotency_key: `blrf_${PAY}_g${row.gen}` }, error: null };
    },
    billing_refund_record: ({ p_ok, p_refund_id, p_refund_status, p_error }) => {
      if (p_ok) { row.status = p_refund_status === 'processed' ? 'processed' : 'requested'; row.refund_id = p_refund_id ?? row.refund_id; row.last_error = null; }
      else if (row.status !== 'requested') { row.status = 'failed'; row.last_error = p_error; }
      return { data: { ok: true, status: row.status }, error: null };
    },
    billing_refund_failed: ({ p_refund_id }) => { row.status = 'failed'; row.gen += 1; row.last_error = `failed ${p_refund_id}`; return { data: { ok: true, status: 'failed' }, error: null }; },
  };
  return { row, rpc };
}

function deps({ env = {}, rpc = {}, fetch: f } = {}) {
  const calls = { rpc: [], fetch: [] };
  const logs = [];
  return {
    calls, logs,
    env: (k) => ({ RAZORPAY_KEY_ID: KEY_ID, RAZORPAY_KEY_SECRET: KEY_SECRET, RAZORPAY_WEBHOOK_SECRET: WH_SECRET, RAZORPAY_MODE: 'test', BILLING_TEST_TENANTS: TENANT, ...env })[k] ?? undefined,
    userIdFromToken: async () => 'u1',
    rpc: async (fn, args) => {
      calls.rpc.push([fn, args]);
      const h = rpc[fn];
      return h ? h(args) : { data: null, error: { message: `unexpected rpc ${fn}` } };
    },
    fetch: async (url, init) => { calls.fetch.push([url, init]); return f ? f(url, init) : json({}, 500); },
    log: (...a) => logs.push(a.join(' ')),
  };
}

/** Razorpay stub: GET payment, POST refund. */
function razorpay({ payment = {}, refund = () => json({ id: 'rfnd_1', status: 'pending', amount: 299900 }) } = {}) {
  return (url, init) => {
    if (url.endsWith('/refund')) return refund(url, init);
    if (url.includes('/payments/')) return json({ id: PAY, order_id: ORDER, amount: 299900, currency: 'INR', status: 'captured', amount_refunded: 0, ...payment });
    return json({}, 404);
  };
}

const refundCalls = (d) => d.calls.fetch.filter(([u]) => u.endsWith('/refund'));

describe('processRefund', () => {
  it('claims, reads the payment back, refunds the full amount with the idempotency header, stores the refund id', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay() });
    const out = await processRefund(d, PAY);
    expect(out).toEqual({ status: 'requested', refund_id: 'rfnd_1' });
    expect(d.calls.fetch[0][0]).toBe(`https://api.razorpay.com/v1/payments/${PAY}`);
    const [url, init] = refundCalls(d)[0];
    expect(url).toBe(`https://api.razorpay.com/v1/payments/${PAY}/refund`);
    expect(init.method).toBe('POST');
    expect(init.headers['X-Refund-Idempotency']).toBe(KEY);
    expect(JSON.parse(init.body)).toMatchObject({ amount: 299900, speed: 'normal' });
    expect(db.row).toMatchObject({ status: 'requested', refund_id: 'rfnd_1' });
  });

  it('called again (webhook retry, verify after webhook): the database says done, Razorpay is not asked twice', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay() });
    await processRefund(d, PAY);
    await processRefund(d, PAY);
    await processRefund(d, PAY);
    expect(refundCalls(d)).toHaveLength(1);
  });

  it('Razorpay refuses: the real reason is stored, nothing is swallowed, the next try refunds once', async () => {
    const db = fakeDb();
    let fail = true;
    const d = deps({ rpc: db.rpc, fetch: razorpay({ refund: () => (fail
      ? json({ error: { code: 'BAD_REQUEST_ERROR', description: 'Refunds are not enabled for this account' } }, 400)
      : json({ id: 'rfnd_2', status: 'pending' })) }) });
    const first = await processRefund(d, PAY);
    expect(first.status).toBe('failed');
    expect(db.row.status).toBe('failed');
    expect(db.row.last_error).toContain('Refunds are not enabled');
    expect(d.logs.join('\n')).toContain('will retry');
    fail = false;
    expect((await processRefund(d, PAY)).status).toBe('requested');
    expect(refundCalls(d)).toHaveLength(2);
    expect(refundCalls(d).map(([, i]) => i.headers['X-Refund-Idempotency'])).toEqual([KEY, KEY]);
  });

  it('network failure on the refund call is stored as a failure (retryable), never as success', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay({ refund: () => { throw new Error('socket hang up'); } }) });
    expect((await processRefund(d, PAY)).status).toBe('failed');
    expect(db.row.last_error).toContain('unreachable');
  });

  it('already refunded at Razorpay (lost answer, or by hand): recorded, no second refund asked', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay({ payment: { amount_refunded: 299900, status: 'refunded' } }) });
    expect((await processRefund(d, PAY)).status).toBe('requested');
    expect(refundCalls(d)).toHaveLength(0);
  });

  it('partly refunded by hand, or not captured yet: no refund call, reason stored', async () => {
    for (const payment of [{ amount_refunded: 100 }, { status: 'authorized' }]) {
      const db = fakeDb();
      const d = deps({ rpc: db.rpc, fetch: razorpay({ payment }) });
      expect((await processRefund(d, PAY)).status).toBe('failed');
      expect(refundCalls(d)).toHaveLength(0);
      expect(db.row.last_error).toMatch(/partly refunded|not captured/);
    }
  });

  it('Razorpay fails the refund at once: marked failed under a new key for the next try', async () => {
    const db = fakeDb();
    let n = 0;
    const d = deps({ rpc: db.rpc, fetch: razorpay({ refund: () => json(n++ ? { id: 'rfnd_ok', status: 'pending' } : { id: 'rfnd_bad', status: 'failed' }) }) });
    expect((await processRefund(d, PAY)).status).toBe('failed');
    expect(db.row.gen).toBe(2);
    expect((await processRefund(d, PAY)).status).toBe('requested');
    expect(refundCalls(d).map(([, i]) => i.headers['X-Refund-Idempotency'])).toEqual([KEY, `blrf_${PAY}_g2`]);
  });

  it('other key mode, or no keys: nothing claimed, nothing sent', async () => {
    const db = fakeDb({ mode: 'live' });
    const d = deps({ rpc: db.rpc, fetch: razorpay() });
    expect((await processRefund(d, PAY)).status).toBe('mode_mismatch');
    expect(d.calls.fetch).toHaveLength(0);
    const d2 = deps({ env: { RAZORPAY_KEY_SECRET: undefined }, rpc: fakeDb().rpc, fetch: razorpay() });
    expect((await processRefund(d2, PAY)).status).toBe('not_configured');
    expect(d2.calls.rpc).toHaveLength(0);
  });

  it('the key secret never reaches a log line', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay({ refund: () => json({ error: { description: 'nope' } }, 401) }) });
    await processRefund(d, PAY);
    expect(d.logs.join('\n')).not.toContain(KEY_SECRET);
  });
});

describe('verify-payment: paid but not applied', () => {
  const own = () => ({ data: { tenant_id: TENANT, plan: 'ENTERPRISE', amount_paise: 299900, currency: 'INR', status: 'superseded' }, error: null });
  const signed = async () => ({ razorpay_order_id: ORDER, razorpay_payment_id: PAY, razorpay_signature: await hmacHex(`${ORDER}|${PAY}`, KEY_SECRET) });

  it('409 not_applied with the plain message, the current plan, and the refund already asked for', async () => {
    const db = fakeDb();
    const d = deps({ rpc: { ...db.rpc, billing_order_for_payment: own }, fetch: razorpay() });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(409);
    const b = await r.json();
    expect(b).toMatchObject({ error: 'not_applied', reason: 'order_superseded', refund: 'requested', plan: 'PRO', plan_paid_until: '2027-06-10T00:00:00Z' });
    expect(b.message).toBe(NOT_APPLIED_MESSAGE);
    expect(refundCalls(d)).toHaveLength(1);
  });

  it('refund call fails: still 409 not_applied (the refund stays queued), never "paid"', async () => {
    const db = fakeDb();
    const d = deps({ rpc: { ...db.rpc, billing_order_for_payment: own }, fetch: razorpay({ refund: () => json({}, 503) }) });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(409);
    expect(await r.json()).toMatchObject({ error: 'not_applied', refund: 'failed' });
  });

  it('a payment already refunded at Razorpay gets a plain answer', async () => {
    const d = deps({ rpc: { billing_order_for_payment: own }, fetch: razorpay({ payment: { status: 'refunded' } }) });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(409);
    expect((await r.json()).error).toBe('refunded');
  });

  it('other refusals keep the old grant_refused answer and refund nothing', async () => {
    const d = deps({ rpc: { billing_order_for_payment: own, grant_paid_plan: () => ({ data: { ok: false, reason: 'payment_already_used' }, error: null }) }, fetch: razorpay() });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect((await r.json()).error).toBe('grant_refused');
    expect(refundCalls(d)).toHaveLength(0);
  });
});

describe('webhook: paid but not applied', () => {
  const capture = { event: 'payment.captured', payload: { payment: { entity: { id: PAY, order_id: ORDER, amount: 299900, status: 'captured' } } } };
  const send = async (obj, d, eventId) => {
    const raw = JSON.stringify(obj);
    const headers = { 'x-razorpay-signature': await hmacHex(raw, WH_SECRET) };
    if (eventId) headers['x-razorpay-event-id'] = eventId;
    return handleWebhook(post(raw, { token: '', headers }), d);
  };

  it('payment.captured not applied -> refund asked, 200', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay() });
    const r = await send(capture, d, 'evt_1');
    expect(r.status).toBe(200);
    expect((await r.json()).refund).toBe('requested');
    expect(refundCalls(d)).toHaveLength(1);
  });

  it('redelivery after a failed refund call retries it; after success a redelivery asks nothing', async () => {
    const db = fakeDb();
    let fail = true;
    const d = deps({ rpc: { ...db.rpc,
      // The database reports refund_due on a replayed event only while due.
      grant_paid_plan: () => ({ data: { ok: true, duplicate: true, refund_due: ['pending', 'failed'].includes(db.row.status) }, error: null }) },
      fetch: razorpay({ refund: () => (fail ? json({}, 502) : json({ id: 'rfnd_9', status: 'pending' })) }) });
    expect((await send(capture, d, 'evt_1')).status).toBe(200);
    expect(db.row.status).toBe('failed');
    fail = false;
    expect((await send(capture, d, 'evt_1')).status).toBe(200);
    expect(db.row.status).toBe('requested');
    expect((await send({ ...capture, event: 'order.paid' }, d)).status).toBe(200);
    expect(refundCalls(d)).toHaveLength(2); // one failed, one succeeded, none after
  });

  it('refund failure does not make the webhook fail (200; the sweep retries)', async () => {
    const db = fakeDb();
    const d = deps({ rpc: db.rpc, fetch: razorpay({ refund: () => json({}, 500) }) });
    expect((await send(capture, d)).status).toBe(200);
    expect(db.row.last_error).toContain('500');
  });

  it('refund.processed for an unapplied payment: not reported as "plan NOT reverted"', async () => {
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: { ok: true, reverted: false, unapplied: true, reason: 'unapplied_payment_refunded' }, error: null }) } });
    const ev = { event: 'refund.processed', payload: { refund: { entity: { id: 'rfnd_1', payment_id: PAY, amount: 299900 } }, payment: { entity: { id: PAY, amount: 299900, amount_refunded: 299900 } } } };
    expect((await send(ev, d)).status).toBe(200);
    expect(d.logs.join('\n')).not.toContain('plan NOT reverted');
  });
});

describe('billing-refund-retry (cron)', () => {
  const cronReq = (secret) => new Request('https://x/fn', { method: 'POST', headers: secret ? { 'x-cron-secret': secret } : {}, body: '{"action":"cron"}' });

  it('401 without the vault key; nothing listed, nothing sent', async () => {
    const d = deps({ rpc: { billing_cron_secret_ok: () => ({ data: false, error: null }) }, fetch: razorpay() });
    expect((await handleRefundRetry(cronReq('wrong'), d)).status).toBe(401);
    expect((await handleRefundRetry(cronReq(''), d)).status).toBe(401);
    expect(d.calls.rpc.map(([fn]) => fn)).toEqual(['billing_cron_secret_ok']);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('refunds every due payment of this key mode', async () => {
    const db = fakeDb();
    const d = deps({ rpc: { ...db.rpc,
      billing_cron_secret_ok: () => ({ data: true, error: null }),
      billing_refunds_due: ({ p_mode }) => ({ data: p_mode === 'test' ? [PAY] : [], error: null }) }, fetch: razorpay() });
    const r = await handleRefundRetry(cronReq('k'.repeat(64)), d);
    expect(r.status).toBe(200);
    expect(await r.json()).toMatchObject({ tried: 1, results: { [PAY]: 'requested' } });
    expect(refundCalls(d)).toHaveLength(1);
  });

  it('with a background hook it answers 202 at once and finishes the work', async () => {
    const db = fakeDb();
    let job;
    const d = { ...deps({ rpc: { ...db.rpc,
      billing_cron_secret_ok: () => ({ data: true, error: null }),
      billing_refunds_due: () => ({ data: [PAY], error: null }) }, fetch: razorpay() }), background: (p) => { job = p; } };
    expect((await handleRefundRetry(cronReq('k'.repeat(64)), d)).status).toBe(202);
    await job;
    expect(db.row.status).toBe('requested');
  });
});
