// Operator alerts about automatic refunds (migration 20270183): the edge side,
// run with fakes. Never sends a mail: every fetch is a stub and the key is a
// made-up string.
import { describe, it, expect } from 'vitest';
import {
  alertMessage, sendRefundAlerts, RESEND_API, DEFAULT_ALERT_FROM,
} from '../../supabase/functions/_shared/refundAlerts.ts';
import { handleRefundRetry } from '../../supabase/functions/_shared/billingHandlers.ts';

const FAKE_KEY = 're_unit_test_not_a_real_key';
const json = (b, status = 200) => new Response(JSON.stringify(b), { status, headers: { 'content-type': 'application/json' } });

const alert = (over = {}) => ({
  alert_id: 7, kind: 'manual', send_attempt: 1, payment_id: 'pay_A1', order_id: 'order_A',
  mode: 'live', amount_paise: 299900, reason: 'order_superseded', status: 'manual',
  refund_attempts: 20, last_error: 'refund: 400 BAD_REQUEST_ERROR: something', razorpay_refund_id: null,
  created_at: '2026-12-10T10:00:00Z', requested_at: null, ...over,
});

function deps({ env = {}, due = [alert()], dueError = null, fetch: f, resultError = null } = {}) {
  const calls = { rpc: [], fetch: [] };
  const logs = [];
  return {
    calls, logs,
    env: (k) => ({ RESEND_API_KEY: FAKE_KEY, BILLING_ALERT_EMAIL: 'ops@example.test', ...env })[k] ?? undefined,
    rpc: async (fn, args) => {
      calls.rpc.push([fn, args]);
      if (fn === 'billing_refund_alerts_due') return dueError ? { data: null, error: { message: dueError } } : { data: due, error: null };
      if (fn === 'billing_refund_alert_result') return resultError ? { data: null, error: { message: resultError } } : { data: { ok: true }, error: null };
      return { data: null, error: { message: `unexpected rpc ${fn}` } };
    },
    fetch: async (url, init) => { calls.fetch.push([url, init]); return f ? f(url, init) : json({ id: 'msg_1' }); },
    log: (...a) => logs.push(a.join(' ')),
  };
}
const results = (d) => d.calls.rpc.filter(([fn]) => fn === 'billing_refund_alert_result').map(([, a]) => a);

describe('alertMessage', () => {
  it('manual: plain subject without shop data, body carries the payment and what to do', () => {
    const m = alertMessage(alert());
    expect(m.subject).toBe('bookledger: Refund needs you: automatic refund gave up');
    expect(m.text).toContain('Payment: pay_A1');
    expect(m.text).toContain('Amount: Rs 2999.00');
    expect(m.text).toContain('Last error: refund: 400');
    expect(m.text).toMatch(/Refund this payment by hand in the Razorpay dashboard/);
  });

  it('every kind has its own subject; test mode is marked', () => {
    const kinds = ['manual', 'first_failure', 'not_sent', 'not_confirmed', 'refund_sent'];
    const subjects = kinds.map((kind) => alertMessage(alert({ kind })).subject);
    expect(new Set(subjects).size).toBe(5);
    expect(alertMessage(alert({ mode: 'test' })).subject).toMatch(/\(test mode\)$/);
    expect(alertMessage(alert({ mode: 'live' })).subject).not.toMatch(/test mode/);
    expect(alertMessage(alert({ kind: 'refund_sent' })).text).toMatch(/alert_on_refund_sent = false/);
  });

  it('leaves out empty fields', () => {
    const m = alertMessage(alert({ order_id: null, razorpay_refund_id: null, requested_at: null }));
    expect(m.text).not.toMatch(/Order:|Razorpay refund:|Sent to Razorpay:/);
  });
});

describe('sendRefundAlerts', () => {
  it('sends each owed alert through Resend once and stores the message id', async () => {
    const d = deps({ due: [alert(), alert({ alert_id: 8, kind: 'first_failure' })] });
    const r = await sendRefundAlerts(d);
    expect(r).toEqual({ owed: 2, sent: 2, failed: 0 });
    expect(d.calls.fetch).toHaveLength(2);
    const [url, init] = d.calls.fetch[0];
    expect(url).toBe(RESEND_API);
    expect(init.method).toBe('POST');
    expect(init.headers.authorization).toBe(`Bearer ${FAKE_KEY}`);
    expect(init.headers['Idempotency-Key']).toBe('refund-alert-7');
    const body = JSON.parse(init.body);
    expect(body).toMatchObject({ from: DEFAULT_ALERT_FROM, to: ['ops@example.test'] });
    expect(body.subject).not.toContain(FAKE_KEY);
    expect(results(d)).toEqual([
      { p_alert_id: 7, p_ok: true, p_error: null, p_message_id: 'msg_1' },
      { p_alert_id: 8, p_ok: true, p_error: null, p_message_id: 'msg_1' },
    ]);
  });

  it('several recipients and a custom sender come from the settings', async () => {
    const d = deps({ env: { BILLING_ALERT_EMAIL: ' a@x.test, b@x.test ,', BILLING_ALERT_FROM: 'Ops <ops@x.test>' } });
    await sendRefundAlerts(d);
    expect(JSON.parse(d.calls.fetch[0][1].body)).toMatchObject({ from: 'Ops <ops@x.test>', to: ['a@x.test', 'b@x.test'] });
  });

  it('no recipient set: nothing is sent, the reason is stored, it stays owed', async () => {
    const d = deps({ env: { BILLING_ALERT_EMAIL: '' } });
    const r = await sendRefundAlerts(d);
    expect(r).toEqual({ owed: 1, sent: 0, failed: 1 });
    expect(d.calls.fetch).toHaveLength(0);
    expect(results(d)[0]).toMatchObject({ p_alert_id: 7, p_ok: false, p_error: 'BILLING_ALERT_EMAIL not set' });
  });

  it('no API key: the reason is stored', async () => {
    const d = deps({ env: { RESEND_API_KEY: '' } });
    await sendRefundAlerts(d);
    expect(d.calls.fetch).toHaveLength(0);
    expect(results(d)[0]).toMatchObject({ p_ok: false, p_error: 'RESEND_API_KEY not set' });
  });

  it('a provider refusal stores the real reason and does not stop the next alert', async () => {
    let n = 0;
    const d = deps({
      due: [alert(), alert({ alert_id: 8 })],
      fetch: () => (++n === 1 ? json({ name: 'validation_error', message: 'domain not verified' }, 403) : json({ id: 'msg_2' })),
    });
    const r = await sendRefundAlerts(d);
    expect(r).toEqual({ owed: 2, sent: 1, failed: 1 });
    expect(results(d)[0]).toMatchObject({ p_ok: false, p_error: 'Resend 403: validation_error domain not verified' });
    expect(results(d)[1]).toMatchObject({ p_ok: true, p_message_id: 'msg_2' });
    expect(d.logs.join('\n')).toMatch(/not sent, will retry/);
  });

  it('network failure is stored, never thrown', async () => {
    const d = deps({ fetch: () => { throw new Error('connect timeout'); } });
    const r = await sendRefundAlerts(d);
    expect(r.failed).toBe(1);
    expect(results(d)[0]).toMatchObject({ p_ok: false, p_error: 'connect timeout' });
  });

  it('the decision call failing is reported, nothing is sent', async () => {
    const d = deps({ dueError: 'permission denied' });
    const r = await sendRefundAlerts(d);
    expect(r).toEqual({ owed: 0, sent: 0, failed: 0, error: 'permission denied' });
    expect(d.calls.fetch).toHaveLength(0);
  });

  it('a failure to store the result is logged loudly', async () => {
    const d = deps({ resultError: 'db down' });
    await sendRefundAlerts(d);
    expect(d.logs.join('\n')).toMatch(/could not store the result.*db down/);
  });

  it('nothing owed: no mail', async () => {
    const d = deps({ due: [] });
    expect(await sendRefundAlerts(d)).toEqual({ owed: 0, sent: 0, failed: 0 });
    expect(d.calls.fetch).toHaveLength(0);
  });
});

describe('handleRefundRetry runs alerts after refunds', () => {
  const cronReq = () => new Request('https://x/fn', { method: 'POST', headers: { 'x-cron-secret': 'k'.repeat(64) }, body: '{}' });

  function sweepDeps({ refundsDue, alertsDue, fetch: f } = {}) {
    const order = [];
    const d = {
      env: (k) => ({ RAZORPAY_KEY_ID: 'rzp_test_fake', RAZORPAY_KEY_SECRET: 'x', RAZORPAY_MODE: 'test', RESEND_API_KEY: FAKE_KEY, BILLING_ALERT_EMAIL: 'ops@example.test' })[k],
      userIdFromToken: async () => null,
      rpc: async (fn) => {
        order.push(fn);
        if (fn === 'billing_cron_secret_ok') return { data: true, error: null };
        if (fn === 'billing_refunds_due') return refundsDue();
        if (fn === 'billing_refund_alerts_due') return alertsDue();
        if (fn === 'billing_refund_alert_result') return { data: { ok: true }, error: null };
        return { data: null, error: { message: `unexpected ${fn}` } };
      },
      fetch: async (url, init) => (f ? f(url, init) : json({ id: 'msg_1' })),
      log: () => {},
    };
    return { d, order };
  }

  it('alerts are sent after the refund list, even when the refund list fails', async () => {
    const { d, order } = sweepDeps({
      refundsDue: () => ({ data: null, error: { message: 'boom' } }),
      alertsDue: () => ({ data: [alert()], error: null }),
    });
    const r = await handleRefundRetry(cronReq(), d);
    const out = await r.json();
    expect(out).toMatchObject({ ok: true, error: 'boom', alerts: { owed: 1, sent: 1, failed: 0 } });
    expect(order).toEqual(['billing_cron_secret_ok', 'billing_refunds_due', 'billing_refund_alerts_due', 'billing_refund_alert_result']);
  });

  it('a crashing alert step never changes the refund results', async () => {
    const { d } = sweepDeps({
      refundsDue: () => ({ data: [], error: null }),
      alertsDue: () => { throw new Error('alerts exploded'); },
    });
    const out = await (await handleRefundRetry(cronReq(), d)).json();
    expect(out).toMatchObject({ ok: true, tried: 0, alerts: { error: 'alerts exploded' } });
  });
});
