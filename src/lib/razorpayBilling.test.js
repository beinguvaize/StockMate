// Server side of "pay once for a year" (Razorpay Orders): the signature checks
// and the three edge-function handlers, run with fakes. No network, no keys:
// the secrets below are made-up strings for HMAC arithmetic only.
import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'node:fs';
import {
  hmacHex, safeEqual, checkoutSignatureOk, webhookSignatureOk, paymentMatchesOrder,
} from '../../supabase/functions/_shared/razorpay.ts';
import {
  handleCreateOrder, handleVerifyPayment, handleWebhook, tenantAllowed, testTenants, billingMode,
} from '../../supabase/functions/_shared/billingHandlers.ts';

const KEY_ID = 'rzp_test_fakeid';
const KEY_SECRET = 'unit-test-not-a-real-secret';
const WH_SECRET = 'unit-test-webhook-secret';
const USER = '00000000-0000-0000-0000-0000000000aa';
const TENANT = '00000000-0000-0000-0000-0000000000bb';

const json = (b, status = 200) => new Response(JSON.stringify(b), { status, headers: { 'content-type': 'application/json' } });
const post = (body, { token = 'jwt', headers = {} } = {}) => new Request('https://x/fn', {
  method: 'POST',
  headers: { 'content-type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}), ...headers },
  body: typeof body === 'string' ? body : JSON.stringify(body),
});

function deps({ env = {}, user = USER, rpc = {}, fetch: f } = {}) {
  const calls = { rpc: [], fetch: [] };
  const logs = [];
  return {
    calls, logs,
    env: (k) => ({ RAZORPAY_KEY_ID: KEY_ID, RAZORPAY_KEY_SECRET: KEY_SECRET, RAZORPAY_WEBHOOK_SECRET: WH_SECRET, RAZORPAY_MODE: 'test', BILLING_TEST_TENANTS: TENANT, ...env })[k] ?? undefined,
    userIdFromToken: async () => user,
    rpc: async (fn, args) => {
      calls.rpc.push([fn, args]);
      const h = rpc[fn];
      return h ? h(args) : { data: null, error: { message: `unexpected rpc ${fn}` } };
    },
    fetch: async (url, init) => { calls.fetch.push([url, init]); return f ? f(url, init) : json({}, 500); },
    log: (...a) => logs.push(a.join(' ')),
  };
}

const terms = (amount = 299900) => () => ({ data: { tenant_id: TENANT, plan: 'PRO', amount_paise: amount, currency: 'INR' }, error: null });

describe('checkout signature (HMAC-SHA256 of order|payment)', () => {
  it('matches a known HMAC-SHA256 vector', async () => {
    // RFC 4231 test case 2.
    expect(await hmacHex('what do ya want for nothing?', 'Jefe'))
      .toBe('5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
  });
  it('accepts the right signature', async () => {
    const sig = await hmacHex('order_A|pay_B', KEY_SECRET);
    expect(await checkoutSignatureOk('order_A', 'pay_B', sig, KEY_SECRET)).toBe(true);
  });
  it('rejects a tampered signature, payment id or order id', async () => {
    const sig = await hmacHex('order_A|pay_B', KEY_SECRET);
    const flipped = sig.slice(0, -1) + (sig.endsWith('0') ? '1' : '0');
    expect(await checkoutSignatureOk('order_A', 'pay_B', flipped, KEY_SECRET)).toBe(false);
    expect(await checkoutSignatureOk('order_A', 'pay_C', sig, KEY_SECRET)).toBe(false);
    expect(await checkoutSignatureOk('order_X', 'pay_B', sig, KEY_SECRET)).toBe(false);
    expect(await checkoutSignatureOk('order_A', 'pay_B', sig, 'other-secret')).toBe(false);
  });
  it('rejects anything missing', async () => {
    const sig = await hmacHex('order_A|pay_B', KEY_SECRET);
    expect(await checkoutSignatureOk('', 'pay_B', sig, KEY_SECRET)).toBe(false);
    expect(await checkoutSignatureOk('order_A', undefined, sig, KEY_SECRET)).toBe(false);
    expect(await checkoutSignatureOk('order_A', 'pay_B', '', KEY_SECRET)).toBe(false);
    expect(await checkoutSignatureOk('order_A', 'pay_B', sig, undefined)).toBe(false);
  });
  it('safeEqual: length mismatch and non-strings are false', () => {
    expect(safeEqual('abc', 'abcd')).toBe(false);
    expect(safeEqual('abc', null)).toBe(false);
    expect(safeEqual('abc', 'abc')).toBe(true);
  });
  it('webhook signature is over the raw body with the webhook secret', async () => {
    const raw = '{"event":"payment.captured"}';
    const sig = await hmacHex(raw, WH_SECRET);
    expect(await webhookSignatureOk(raw, sig, WH_SECRET)).toBe(true);
    expect(await webhookSignatureOk(raw + ' ', sig, WH_SECRET)).toBe(false);
    expect(await webhookSignatureOk(raw, sig, KEY_SECRET)).toBe(false);
    expect(await webhookSignatureOk(raw, null, WH_SECRET)).toBe(false);
    expect(await webhookSignatureOk(raw, sig, undefined)).toBe(false);
  });
});

describe('paymentMatchesOrder', () => {
  const p = { order_id: 'order_A', amount: 299900, currency: 'INR', status: 'captured' };
  it('captured or authorized for the same order and amount is ok', () => {
    expect(paymentMatchesOrder(p, 'order_A', 299900).ok).toBe(true);
    expect(paymentMatchesOrder({ ...p, status: 'authorized' }, 'order_A', 299900).ok).toBe(true);
  });
  it('anything else is refused with a reason', () => {
    expect(paymentMatchesOrder({ ...p, order_id: 'order_Z' }, 'order_A', 299900).reason).toBe('order_mismatch');
    expect(paymentMatchesOrder({ ...p, amount: 100 }, 'order_A', 299900).reason).toBe('amount_mismatch');
    expect(paymentMatchesOrder({ ...p, status: 'failed' }, 'order_A', 299900).reason).toBe('status_failed');
    expect(paymentMatchesOrder(null, 'order_A', 299900).reason).toBe('no_payment');
  });
});

describe('prices: billing_plan_prices seed (paise a year)', () => {
  // Display prices live in src/lib/tenancy.js and change on their own branch;
  // these are the server amounts the customer is actually charged.
  const sql = readFileSync(new URL('../../supabase/migrations/20270172_razorpay_orders.sql', import.meta.url), 'utf8');
  const want = { GROWTH: 199900, PRO: 299900, ENTERPRISE: 799900 };
  for (const [plan, paise] of Object.entries(want)) {
    it(plan, () => {
      const m = sql.match(new RegExp(`\\('${plan}',\\s*(\\d+)\\)`));
      expect(Number(m?.[1])).toBe(paise);
    });
  }
  it('the plan_map seed agrees', () => {
    const seed = readFileSync(new URL('../../supabase/seed/billing_plan_map.sql', import.meta.url), 'utf8');
    for (const [plan, paise] of Object.entries(want)) {
      const rows = [...seed.matchAll(new RegExp(`'${plan}',\\s*'(test|live)',\\s*(\\d+)`, 'g'))];
      expect(rows.length).toBe(2);
      for (const r of rows) expect(Number(r[2])).toBe(paise);
    }
  });
});

describe('create-order', () => {
  const okFetch = (url, init) => json({ id: 'order_NEW', amount: JSON.parse(init.body).amount, currency: 'INR', status: 'created' });

  it('401 when not signed in, before anything else runs', async () => {
    const d = deps({ user: null });
    const r = await handleCreateOrder(post({ plan: 'PRO' }, { token: '' }), d);
    expect(r.status).toBe(401);
    expect(d.calls.rpc).toHaveLength(0);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('400 for a bad plan (database says BAD_PLAN)', async () => {
    const d = deps({ rpc: { billing_order_terms: () => ({ data: null, error: { message: 'That is not a plan that can be bought.', hint: 'BAD_PLAN' } }) } });
    const r = await handleCreateOrder(post({ plan: 'GOLD' }), d);
    expect(r.status).toBe(400);
    expect(d.calls.fetch).toHaveLength(0);
    expect((await handleCreateOrder(post({}), d)).status).toBe(400);
  });

  it('403 when the caller is not the owner', async () => {
    const d = deps({ rpc: { billing_order_terms: () => ({ data: null, error: { message: 'Only the shop owner can buy a plan.', hint: 'NOT_OWNER' } }) } });
    const r = await handleCreateOrder(post({ plan: 'PRO' }), d);
    expect(r.status).toBe(403);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('the amount comes from the database, never the request body', async () => {
    const d = deps({ fetch: okFetch, rpc: { billing_order_terms: terms(299900), billing_record_order: () => ({ data: 'id', error: null }) } });
    const r = await handleCreateOrder(post({ plan: 'pro', amount: 100, amount_paise: 100 }), d);
    expect(r.status).toBe(200);
    const sent = JSON.parse(d.calls.fetch[0][1].body);
    expect(sent.amount).toBe(299900);
    expect(sent.currency).toBe('INR');
    expect(d.calls.fetch[0][0]).toBe('https://api.razorpay.com/v1/orders');
    expect(d.calls.fetch[0][1].headers.authorization).toBe('Basic ' + btoa(`${KEY_ID}:${KEY_SECRET}`));
    const body = await r.json();
    expect(body).toMatchObject({ order_id: 'order_NEW', amount: 299900, currency: 'INR', key_id: KEY_ID, plan: 'PRO' });
    expect(JSON.stringify(body)).not.toContain(KEY_SECRET);
    const rec = d.calls.rpc.find(([fn]) => fn === 'billing_record_order')[1];
    expect(rec).toMatchObject({ p_user_id: USER, p_plan: 'PRO', p_razorpay_order_id: 'order_NEW', p_amount_paise: 299900, p_mode: 'test' });
  });

  it('401 when Razorpay refuses the key, 500 on any other Razorpay error; secret never logged', async () => {
    const d1 = deps({ fetch: () => json({ error: { description: 'Authentication failed' } }, 401), rpc: { billing_order_terms: terms() } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d1)).status).toBe(401);
    const d2 = deps({ fetch: () => json({ error: { description: 'Bad request' } }, 400), rpc: { billing_order_terms: terms() } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d2)).status).toBe(500);
    const d3 = deps({ fetch: () => { throw new Error('ECONNRESET'); }, rpc: { billing_order_terms: terms() } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d3)).status).toBe(500);
    for (const d of [d1, d2, d3]) {
      expect(d.logs.length).toBeGreaterThan(0);
      expect(d.logs.join('\n')).not.toContain(KEY_SECRET);
      expect(d.calls.rpc.some(([fn]) => fn === 'billing_record_order')).toBe(false);
    }
  });

  it('500 when keys are not configured', async () => {
    const d = deps({ env: { RAZORPAY_KEY_SECRET: undefined } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d)).status).toBe(500);
    expect(d.calls.fetch).toHaveLength(0);
  });
});

describe('verify-payment', () => {
  const ORDER = 'order_A', PAY = 'pay_B';
  const own = (extra = {}) => () => ({ data: { tenant_id: TENANT, plan: 'PRO', amount_paise: 299900, currency: 'INR', status: 'created', ...extra }, error: null });
  const rzPayment = (extra = {}) => () => json({ id: PAY, order_id: ORDER, amount: 299900, currency: 'INR', status: 'captured', ...extra });
  const granted = () => ({ data: { ok: true, plan: 'PRO', period_end: '2027-12-10T00:00:00Z' }, error: null });
  const signed = async () => ({ razorpay_order_id: ORDER, razorpay_payment_id: PAY, razorpay_signature: await hmacHex(`${ORDER}|${PAY}`, KEY_SECRET) });

  it('400 for missing fields; nothing is granted', async () => {
    const d = deps({ rpc: { grant_paid_plan: granted } });
    const r = await handleVerifyPayment(post({ razorpay_order_id: ORDER, razorpay_payment_id: PAY }), d);
    expect(r.status).toBe(400);
    expect(d.calls.rpc).toHaveLength(0);
  });

  it('400 for a tampered signature; nothing is granted, Razorpay is not called', async () => {
    const d = deps({ fetch: rzPayment(), rpc: { billing_order_for_payment: own(), grant_paid_plan: granted } });
    const body = await signed();
    body.razorpay_payment_id = 'pay_OTHER';
    const r = await handleVerifyPayment(post(body), d);
    expect(r.status).toBe(400);
    expect(d.calls.rpc).toHaveLength(0);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('403 when the order belongs to another shop', async () => {
    const d = deps({ fetch: rzPayment(), rpc: { billing_order_for_payment: () => ({ data: null, error: { message: 'No such order for this shop.', hint: 'NOT_YOUR_ORDER' } }), grant_paid_plan: granted } });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(403);
    expect(d.calls.rpc.map(([fn]) => fn)).toEqual(['billing_order_for_payment']);
  });

  it('good signature + Razorpay says captured -> grant_paid_plan once', async () => {
    const d = deps({ fetch: rzPayment(), rpc: { billing_order_for_payment: own(), grant_paid_plan: granted } });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(200);
    expect(await r.json()).toMatchObject({ ok: true, status: 'paid', plan: 'PRO' });
    expect(d.calls.fetch[0][0]).toBe(`https://api.razorpay.com/v1/payments/${PAY}`);
    const g = d.calls.rpc.filter(([fn]) => fn === 'grant_paid_plan');
    expect(g).toHaveLength(1);
    expect(g[0][1]).toEqual({ p_razorpay_order_id: ORDER, p_razorpay_payment_id: PAY, p_amount_paise: 299900, p_source: 'verify', p_mode: 'test', p_test_tenants: [TENANT] });
  });

  it('Razorpay record does not match (amount / status) -> 400, nothing granted', async () => {
    for (const extra of [{ amount: 100 }, { status: 'failed' }, { order_id: 'order_Z' }]) {
      const d = deps({ fetch: rzPayment(extra), rpc: { billing_order_for_payment: own(), grant_paid_plan: granted } });
      expect((await handleVerifyPayment(post(await signed()), d)).status).toBe(400);
      expect(d.calls.rpc.some(([fn]) => fn === 'grant_paid_plan')).toBe(false);
    }
  });

  it('already paid with this payment: answers paid without calling Razorpay', async () => {
    const d = deps({ fetch: rzPayment(), rpc: { billing_order_for_payment: own({ status: 'paid', razorpay_payment_id: PAY, period_end: 'x' }) } });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(200);
    expect((await r.json()).duplicate).toBe(true);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('Razorpay unreachable -> 502 marked unconfirmed (never "not paid")', async () => {
    const d = deps({ fetch: () => { throw new Error('timeout'); }, rpc: { billing_order_for_payment: own() } });
    const r = await handleVerifyPayment(post(await signed()), d);
    expect(r.status).toBe(502);
    expect((await r.json()).status).toBe('unconfirmed');
  });

  it('401 when not signed in', async () => {
    const d = deps({ user: null });
    expect((await handleVerifyPayment(post(await signed()), d)).status).toBe(401);
  });
});

describe('razorpay-webhook', () => {
  const capture = { event: 'payment.captured', payload: { payment: { entity: { id: 'pay_W', order_id: 'order_W', amount: 199900, status: 'captured' } } } };
  const send = async (obj, d, { sig, eventId } = {}) => {
    const raw = JSON.stringify(obj);
    const headers = { 'x-razorpay-signature': sig ?? await hmacHex(raw, WH_SECRET) };
    if (eventId) headers['x-razorpay-event-id'] = eventId;
    return handleWebhook(post(raw, { token: '', headers }), d);
  };

  it('bad signature -> 400 and no database call', async () => {
    const d = deps({ rpc: { grant_paid_plan: () => ({ data: { ok: true }, error: null }) } });
    expect((await send(capture, d, { sig: 'deadbeef' })).status).toBe(400);
    expect(d.calls.rpc).toHaveLength(0);
  });

  it('missing webhook secret fails closed (500)', async () => {
    const d = deps({ env: { RAZORPAY_WEBHOOK_SECRET: undefined } });
    expect((await send(capture, d, { sig: 'x' })).status).toBe(500);
  });

  it('payment.captured for an order -> grant_paid_plan with the event id', async () => {
    const d = deps({ rpc: { grant_paid_plan: () => ({ data: { ok: true, plan: 'GROWTH' }, error: null }) } });
    const r = await send(capture, d, { eventId: 'evt_1' });
    expect(r.status).toBe(200);
    expect(d.calls.rpc[0][0]).toBe('grant_paid_plan');
    expect(d.calls.rpc[0][1]).toMatchObject({ p_razorpay_order_id: 'order_W', p_razorpay_payment_id: 'pay_W', p_amount_paise: 199900, p_source: 'webhook', p_event_id: 'evt_1' });
  });

  it('order.paid works too; without the header the event id is deterministic', async () => {
    const d = deps({ rpc: { grant_paid_plan: () => ({ data: { ok: true, duplicate: true }, error: null }) } });
    const ev = { ...capture, event: 'order.paid', payload: { ...capture.payload, order: { entity: { id: 'order_W' } } } };
    expect((await send(ev, d)).status).toBe(200);
    expect(d.calls.rpc[0][1].p_event_id).toBe('order.paid:pay_W');
  });

  it('database error -> 500 so Razorpay retries', async () => {
    const d = deps({ rpc: { grant_paid_plan: () => ({ data: null, error: { message: 'boom' } }) } });
    expect((await send(capture, d)).status).toBe(500);
  });

  it('subscription events still go to apply_subscription_event', async () => {
    const d = deps({ rpc: { apply_subscription_event: () => ({ data: { ok: true }, error: null }) } });
    const ev = { event: 'subscription.charged', created_at: 1, payload: { subscription: { entity: { id: 'sub_1', plan_id: 'plan_1', status: 'active', current_end: 1800000000 } } } };
    expect((await send(ev, d)).status).toBe(200);
    expect(d.calls.rpc[0][0]).toBe('apply_subscription_event');
    expect(d.calls.rpc[0][1].p_period_end).toBe(new Date(1800000000 * 1000).toISOString());
  });

  it('unrelated events are acknowledged and ignored', async () => {
    const d = deps();
    expect((await send({ event: 'refund.created', payload: {} }, d)).status).toBe(200);
    expect(d.calls.rpc).toHaveLength(0);
  });
});

vi.mock('./supabase', () => ({ supabase: {} }));

describe('test-mode guard (BILLING_TEST_TENANTS)', () => {
  const OTHER = '00000000-0000-0000-0000-0000000000cc';
  const envOf = (o) => (k) => o[k];
  const okFetch = (url, init) => json({ id: 'order_NEW', amount: JSON.parse(init.body).amount, currency: 'INR' });
  const termsFor = (tenant) => () => ({ data: { tenant_id: tenant, plan: 'PRO', amount_paise: 299900, currency: 'INR' }, error: null });

  it('rules: listed allowed in test, unlisted refused, empty list refuses all, live ignores the list', () => {
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'test', BILLING_TEST_TENANTS: `${TENANT}, ${OTHER.toUpperCase()}` }), TENANT)).toBe(true);
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'test', BILLING_TEST_TENANTS: TENANT }), OTHER)).toBe(false);
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'test', BILLING_TEST_TENANTS: '' }), TENANT)).toBe(false);
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'test' }), TENANT)).toBe(false);
    expect(tenantAllowed(envOf({ BILLING_TEST_TENANTS: TENANT }), TENANT)).toBe(true); // mode unset = test
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'LIVE', BILLING_TEST_TENANTS: '' }), TENANT)).toBe(false); // not exactly "live"
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'live' }), OTHER)).toBe(true);
    expect(tenantAllowed(envOf({ RAZORPAY_MODE: 'live', BILLING_TEST_TENANTS: TENANT }), OTHER)).toBe(true);
    expect(testTenants(envOf({ BILLING_TEST_TENANTS: `${TENANT},not-a-uuid,,` }))).toEqual([TENANT]);
    expect(billingMode(envOf({ RAZORPAY_MODE: 'live ' }))).toBe('test');
  });

  it('create-order: listed shop gets an order in test mode', async () => {
    const d = deps({ fetch: okFetch, rpc: { billing_order_terms: termsFor(TENANT), billing_record_order: () => ({ data: 'id', error: null }) } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d)).status).toBe(200);
  });

  it('create-order: unlisted shop refused 403 before Razorpay is called', async () => {
    const d = deps({ fetch: okFetch, rpc: { billing_order_terms: termsFor(OTHER) } });
    const r = await handleCreateOrder(post({ plan: 'PRO' }), d);
    expect(r.status).toBe(403);
    expect((await r.json()).message).toBe('Online payment is not open for this shop yet.');
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('create-order: empty list refuses everyone in test mode', async () => {
    const d = deps({ env: { BILLING_TEST_TENANTS: '' }, fetch: okFetch, rpc: { billing_order_terms: termsFor(TENANT) } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d)).status).toBe(403);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('create-order: live mode ignores the list and records mode=live', async () => {
    const d = deps({ env: { RAZORPAY_MODE: 'live', BILLING_TEST_TENANTS: '' }, fetch: okFetch, rpc: { billing_order_terms: termsFor(OTHER), billing_record_order: () => ({ data: 'id', error: null }) } });
    expect((await handleCreateOrder(post({ plan: 'PRO' }), d)).status).toBe(200);
    expect(d.calls.rpc.find(([fn]) => fn === 'billing_record_order')[1].p_mode).toBe('live');
  });

  it('verify-payment: unlisted shop refused 403, nothing granted, Razorpay not asked', async () => {
    const ORDER = 'order_A', PAY = 'pay_B';
    const d = deps({
      fetch: () => json({ order_id: ORDER, amount: 299900, currency: 'INR', status: 'captured' }),
      rpc: { billing_order_for_payment: () => ({ data: { tenant_id: OTHER, plan: 'PRO', amount_paise: 299900, status: 'created' }, error: null }), grant_paid_plan: () => ({ data: { ok: true }, error: null }) },
    });
    const body = { razorpay_order_id: ORDER, razorpay_payment_id: PAY, razorpay_signature: await hmacHex(`${ORDER}|${PAY}`, KEY_SECRET) };
    expect((await handleVerifyPayment(post(body), d)).status).toBe(403);
    expect(d.calls.rpc.some(([fn]) => fn === 'grant_paid_plan')).toBe(false);
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('webhook: passes mode and list to grant_paid_plan, which refuses (DB guard)', async () => {
    const d = deps({ env: { BILLING_TEST_TENANTS: '' }, rpc: { grant_paid_plan: () => ({ data: { ok: false, reason: 'test_tenant_not_allowed' }, error: null }) } });
    const raw = JSON.stringify({ event: 'payment.captured', payload: { payment: { entity: { id: 'pay_W', order_id: 'order_W', amount: 199900 } } } });
    const r = await handleWebhook(post(raw, { token: '', headers: { 'x-razorpay-signature': await hmacHex(raw, WH_SECRET) } }), d);
    expect(r.status).toBe(200);
    expect(d.calls.rpc[0][1]).toMatchObject({ p_mode: 'test', p_test_tenants: [] });
    expect(d.logs.join('\n')).toContain('test_tenant_not_allowed');
  });

  it('availability: owner of a listed shop yes; unlisted, staff, live-any-owner as expected', async () => {
    const ask = async (d) => (await (await handleCreateOrder(post({ action: 'availability' }), d)).json()).online_payment_available;
    expect(await ask(deps({ rpc: { billing_order_terms: termsFor(TENANT) } }))).toBe(true);
    expect(await ask(deps({ rpc: { billing_order_terms: termsFor(OTHER) } }))).toBe(false);
    expect(await ask(deps({ env: { BILLING_TEST_TENANTS: '' }, rpc: { billing_order_terms: termsFor(TENANT) } }))).toBe(false);
    expect(await ask(deps({ rpc: { billing_order_terms: () => ({ data: null, error: { message: 'Only the shop owner can buy a plan.', hint: 'NOT_OWNER' } }) } }))).toBe(false);
    expect(await ask(deps({ env: { RAZORPAY_MODE: 'live', BILLING_TEST_TENANTS: '' }, rpc: { billing_order_terms: termsFor(OTHER) } }))).toBe(true);
    const off = deps({ env: { RAZORPAY_KEY_SECRET: undefined } });
    expect((await handleCreateOrder(post({ action: 'availability' }), off)).status).toBe(500);
  });
});


describe('plan change (20270181): create-order', () => {
  const okFetch = (url, init) => json({ id: 'order_UP', amount: JSON.parse(init.body).amount, currency: 'INR' });
  const upgradeTerms = () => ({ data: {
    tenant_id: TENANT, plan: 'PRO', currency: 'INR', kind: 'upgrade', from_plan: 'GROWTH',
    list_price_paise: 299900, new_part_paise: 150300, credit_paise: 100200, amount_paise: 50100,
    days_left: 183, valid_until: '2027-12-12T06:30:00Z', minimum_applied: false, segments: [{ order_id: 'x' }],
  }, error: null });

  it('charges the server\'s prorated amount and returns the breakdown it was priced on', async () => {
    const d = deps({ fetch: okFetch, rpc: { billing_order_terms: upgradeTerms, billing_record_order: () => ({ data: 'id', error: null }) } });
    const r = await handleCreateOrder(post({ plan: 'PRO', amount: 1 }), d);
    expect(r.status).toBe(200);
    expect(JSON.parse(d.calls.fetch[0][1].body).amount).toBe(50100);
    expect(JSON.parse(d.calls.fetch[0][1].body).notes.kind).toBe('upgrade');
    const body = await r.json();
    expect(body.amount).toBe(50100);
    expect(body.quote).toEqual({
      kind: 'upgrade', plan: 'PRO', from_plan: 'GROWTH', from_paid_until: null, list_price_paise: 299900, new_part_paise: 150300,
      credit_paise: 100200, amount_paise: 50100, days_left: 183, valid_until: '2027-12-12T06:30:00Z', minimum_applied: false,
    });
    expect(d.calls.rpc.find(([fn]) => fn === 'billing_record_order')[1].p_amount_paise).toBe(50100);
  });

  it('a lower plan while paid (or below a hand-set plan) is refused 409 before Razorpay', async () => {
    for (const refused of ['DOWNGRADE_SCHEDULE', 'MANAGED_PLAN']) {
      const d = deps({ fetch: okFetch, rpc: { billing_order_terms: () => ({ data: { tenant_id: TENANT, plan: 'GROWTH', refused, amount_paise: null }, error: null }) } });
      const r = await handleCreateOrder(post({ plan: 'GROWTH' }), d);
      expect(r.status).toBe(409);
      expect((await r.json()).error).toBe(refused.toLowerCase());
      expect(d.calls.fetch).toHaveLength(0);
    }
  });

  it('availability is not blocked by a refused quote (the owner may still upgrade)', async () => {
    const d = deps({ rpc: { billing_order_terms: () => ({ data: { tenant_id: TENANT, plan: 'PRO', refused: 'DOWNGRADE_SCHEDULE' }, error: null }) } });
    const r = await handleCreateOrder(post({ action: 'availability' }), d);
    expect((await r.json()).online_payment_available).toBe(true);
  });

  it('billing_record_order refusing after Razorpay made the order: 500, logged, no payment started', async () => {
    const d = deps({ fetch: okFetch, rpc: { billing_order_terms: upgradeTerms, billing_record_order: () => ({ data: null, error: { message: 'x', hint: 'DOWNGRADE_SCHEDULE' } }) } });
    const r = await handleCreateOrder(post({ plan: 'PRO' }), d);
    expect(r.status).toBe(500); // recorded after Razorpay made the order: logged, payment not started
    expect(d.logs.join('\n')).toContain('could not record order');
  });
});

describe('plan change (20270181): refund webhook', () => {
  const refundEvent = (amount_refunded, extra = {}) => ({
    event: 'refund.processed',
    payload: {
      refund: { entity: { id: 'rfnd_1', payment_id: 'pay_R', amount: amount_refunded, status: 'processed' } },
      payment: { entity: { id: 'pay_R', order_id: 'order_R', amount: 50100, amount_refunded, refund_status: amount_refunded >= 50100 ? 'full' : 'partial' } },
    },
    ...extra,
  });
  const send = async (obj, d, { sig, eventId } = {}) => {
    const raw = JSON.stringify(obj);
    const headers = { 'x-razorpay-signature': sig ?? await hmacHex(raw, WH_SECRET) };
    if (eventId) headers['x-razorpay-event-id'] = eventId;
    return handleWebhook(post(raw, { token: '', headers }), d);
  };

  it('full refund -> revert_paid_plan with the payment, total refunded, event id and mode', async () => {
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: { ok: true, reverted: true, plan: 'GROWTH' }, error: null }) } });
    const r = await send(refundEvent(50100), d, { eventId: 'evt_rf' });
    expect(r.status).toBe(200);
    expect(d.calls.rpc).toHaveLength(1);
    expect(d.calls.rpc[0][0]).toBe('revert_paid_plan');
    expect(d.calls.rpc[0][1]).toMatchObject({ p_razorpay_payment_id: 'pay_R', p_refunded_paise: 50100, p_refund_id: 'rfnd_1', p_event_id: 'evt_rf', p_mode: 'test' });
  });

  it('partial refund -> passed through, plan unchanged, logged', async () => {
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: { ok: true, partial: true, refunded_paise: 100, amount_paise: 50100 }, error: null }) } });
    expect((await send(refundEvent(100), d)).status).toBe(200);
    expect(d.calls.rpc[0][1].p_refunded_paise).toBe(100);
    expect(d.logs.join('\n')).toContain('partial refund');
  });

  it('replayed refund event: the database says duplicate, answered 200 once more', async () => {
    let n = 0;
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: n++ ? { ok: true, duplicate: true } : { ok: true, reverted: true }, error: null }) } });
    expect((await send(refundEvent(50100), d, { eventId: 'evt_same' })).status).toBe(200);
    expect((await send(refundEvent(50100), d, { eventId: 'evt_same' })).status).toBe(200);
    expect(d.calls.rpc.map(([, a]) => a.p_event_id)).toEqual(['evt_same', 'evt_same']);
  });

  it('without the header the event id is the refund id (deterministic)', async () => {
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: { ok: true }, error: null }) } });
    await send(refundEvent(50100), d);
    expect(d.calls.rpc[0][1].p_event_id).toBe('refund.processed:rfnd_1');
  });

  it('a recorded refund the database could not revert is logged for a person', async () => {
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: { ok: true, reverted: false, reason: 'later_orders_exist' }, error: null }) } });
    expect((await send(refundEvent(50100), d)).status).toBe(200);
    expect(d.logs.join('\n')).toContain('plan NOT reverted');
  });

  it('database error -> 500 so Razorpay retries; bad signature -> 400 and no call', async () => {
    const d = deps({ rpc: { revert_paid_plan: () => ({ data: null, error: { message: 'boom' } }) } });
    expect((await send(refundEvent(50100), d)).status).toBe(500);
    const d2 = deps({ rpc: { revert_paid_plan: () => ({ data: { ok: true }, error: null }) } });
    expect((await send(refundEvent(50100), d2, { sig: 'deadbeef' })).status).toBe(400);
    expect(d2.calls.rpc).toHaveLength(0);
  });

  it('refund.created is acknowledged and changes nothing', async () => {
    const d = deps();
    expect((await send({ ...refundEvent(50100), event: 'refund.created' }, d)).status).toBe(200);
    expect(d.calls.rpc).toHaveLength(0);
  });

  it('refund.failed goes to billing_refund_failed (20270182); not ours = ignored, 200', async () => {
    const d = deps({ rpc: { billing_refund_failed: () => ({ data: { ok: true, ignored: true }, error: null }) } });
    expect((await send({ ...refundEvent(50100), event: 'refund.failed' }, d)).status).toBe(200);
    expect(d.calls.rpc).toEqual([['billing_refund_failed', { p_payment_id: 'pay_R', p_refund_id: 'rfnd_1', p_error: 'processed', p_mode: 'test' }]]);
  });

  it('live mode passes mode live (a test refund never reverts a live order)', async () => {
    const d = deps({ env: { RAZORPAY_MODE: 'live' }, rpc: { revert_paid_plan: () => ({ data: { ok: true }, error: null }) } });
    await send(refundEvent(50100), d);
    expect(d.calls.rpc[0][1].p_mode).toBe('live');
  });
});
