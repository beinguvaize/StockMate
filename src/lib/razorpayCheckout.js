/**
 * Pay once for a year: Razorpay Standard Checkout on the web (and desktop).
 * ===========================================================================
 *   startCheckout(planKey, opts) -> { status, ... }
 *
 *   status 'paid'        the server confirmed it; the plan is on (refreshed).
 *   status 'cancelled'   the customer closed the Razorpay sheet. Not an error.
 *   status 'failed'      Razorpay said the payment failed; `reason` is
 *                        Razorpay's own text. Nothing was taken.
 *   status 'unconfirmed' Razorpay handed us a payment but we could not get
 *                        the server to confirm it (network, timeout). The
 *                        money MAY have gone: never shown as "not paid". The
 *                        webhook will still grant the plan.
 *   status 'error'       the payment never started (not signed in, not the
 *                        owner, not configured). `message` says why.
 *   status 'changed'     the server priced the order differently from the
 *                        quote on screen (the plan changed meanwhile):
 *                        Razorpay is NOT opened; `quote` is the new price.
 *   status 'not_applied' the payment went through but bought nothing (paid
 *                        in another tab first, plan changed): the server is
 *                        refunding it in full. `plan` is the shop's plan now.
 *
 * The browser sends a plan key and nothing else: the price, the owner check
 * and the grant are all server-side (create-order, verify-payment,
 * grant_paid_plan). No key secret is ever here; key_id comes back from
 * create-order.
 *
 * Dependencies are injectable so the flow is tested without a browser
 * (razorpayCheckout.test.js). The defaults are the real ones.
 */
import { supabase } from './supabase';
import { quoteChanged, QUOTE_CHANGED_TEXT } from './billing';

export const CHECKOUT_SRC = 'https://checkout.razorpay.com/v1/checkout.js';
const TIMEOUT_MS = 25000;

/** Load checkout.js once, on demand. Resolves to window.Razorpay. */
let loading = null;
export function loadCheckoutScript(win = typeof window !== 'undefined' ? window : undefined) {
  if (win?.Razorpay) return Promise.resolve(win.Razorpay);
  if (loading) return loading;
  loading = new Promise((resolve, reject) => {
    const doc = win?.document;
    if (!doc) { reject(new Error('no_document')); return; }
    const s = doc.createElement('script');
    s.src = CHECKOUT_SRC;
    s.async = true;
    s.onload = () => (win.Razorpay ? resolve(win.Razorpay) : reject(new Error('script_empty')));
    s.onerror = () => reject(new Error('script_blocked'));
    doc.head.appendChild(s);
  }).catch((e) => { loading = null; throw e; });
  return loading;
}

/** POST to an edge function with the signed-in user's token. */
export async function callBillingFn(name, body, { fetchImpl = fetch, getToken, baseUrl, anonKey } = {}) {
  const token = getToken
    ? await getToken()
    : (await supabase.auth.getSession())?.data?.session?.access_token;
  if (!token) return { ok: false, status: 401, network: false, data: { error: 'not_signed_in', message: 'Please sign in again.' } };
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), TIMEOUT_MS);
  try {
    const res = await fetchImpl(`${baseUrl ?? import.meta.env.VITE_SUPABASE_URL}/functions/v1/${name}`, {
      method: 'POST',
      signal: ctl.signal,
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${token}`,
        apikey: anonKey ?? import.meta.env.VITE_SUPABASE_ANON_KEY,
      },
      body: JSON.stringify(body),
    });
    let data = null;
    try { data = await res.json(); } catch { /* a gateway error can have no JSON body */ }
    return { ok: res.ok, status: res.status, network: false, data: data ?? {} };
  } catch {
    // Timed out or never reached: the request may or may not have run.
    return { ok: false, status: 0, network: true, data: {} };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * May this signed-in person pay online for their shop right now? Asked of
 * create-order ({ action: 'availability' }); any failure (function not
 * deployed, offline, not configured) means no.
 */
export async function onlinePaymentAvailable({ call = callBillingFn } = {}) {
  const r = await call('create-order', { action: 'availability' });
  return !!(r.ok && r.data?.online_payment_available === true);
}

/** The order's row as the shop can read it (RLS: own shop only). */
async function readOrderStatus(orderId) {
  const { data, error } = await supabase
    .from('billing_orders').select('status, plan, period_end')
    .eq('razorpay_order_id', orderId).maybeSingle();
  if (error) throw error;
  return data;
}

const wait = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * After Razorpay hands back a payment: confirm it, retrying through network
 * failures, and fall back to reading the order row (the webhook may have
 * granted it already). Never concludes "not paid".
 */
export async function confirmPayment(resp, {
  call = callBillingFn, readOrder = readOrderStatus, sleep = wait,
  retryDelays = [2000, 4000, 8000],
} = {}) {
  const body = {
    razorpay_order_id: resp?.razorpay_order_id,
    razorpay_payment_id: resp?.razorpay_payment_id,
    razorpay_signature: resp?.razorpay_signature,
  };
  let last = null;
  for (let i = 0; i <= retryDelays.length; i++) {
    if (i > 0) await sleep(retryDelays[i - 1]);
    const r = await call('verify-payment', body);
    if (r.ok && r.data?.ok) return { status: 'paid', plan: r.data.plan, periodEnd: r.data.period_end };
    last = r;
    try {
      const row = await readOrder(body.razorpay_order_id);
      if (row?.status === 'paid') return { status: 'paid', plan: row.plan, periodEnd: row.period_end };
    } catch { /* the read can fail too; keep trying */ }
    // Paid, but it bought nothing: the server is refunding it in full.
    if (r.status === 409 && (r.data?.error === 'not_applied' || r.data?.error === 'refunded')) {
      return {
        status: 'not_applied', reason: r.data.reason || r.data.error, refund: r.data.refund ?? null,
        message: r.data.message, plan: r.data.plan ?? null, planPaidUntil: r.data.plan_paid_until ?? null,
      };
    }
    // A definite answer from the server (bad signature, mismatch, refused
    // grant) will not change by asking again.
    if (!r.network && r.status > 0 && r.status < 500) break;
  }
  return {
    status: 'unconfirmed',
    reason: last?.data?.reason || last?.data?.error || (last?.network ? 'network' : 'server'),
    message: 'We could not confirm the payment yet. If money left your account, your plan switches on by itself once Razorpay tells us. Check Plan & billing in a few minutes.',
    orderId: body.razorpay_order_id,
  };
}

/**
 * Open the Razorpay sheet for `planKey` and settle the result.
 *
 * opts.onStage(stage) is told 'starting' | 'open' | 'confirming' so the UI
 * can say "payment may have gone through, checking…" while confirming.
 * opts.refreshPlan() re-reads the shop after a confirmed payment.
 */
export async function startCheckout(planKey, opts = {}) {
  const {
    onStage = () => {}, refreshPlan = async () => {}, prefill, shopName, expectedQuote,
    call = callBillingFn, loadScript = loadCheckoutScript, confirm = confirmPayment,
  } = opts;

  onStage('starting');
  const created = await call('create-order', { plan: planKey });
  if (!created.ok || !created.data?.order_id) {
    return {
      status: 'error',
      reason: created.data?.error || (created.network ? 'network' : 'server'),
      message: created.data?.message || 'Could not start the payment. Check your connection and try again.',
    };
  }
  const { order_id: orderId, amount, currency, key_id: keyId } = created.data;
  // The order is priced on the shop as it is NOW. If that is not the price on
  // screen (another tab or device changed the plan), do not open Razorpay.
  if (expectedQuote && quoteChanged(expectedQuote, created.data.quote ?? { ...expectedQuote, amount_paise: amount })) {
    return { status: 'changed', quote: created.data.quote ?? null, message: QUOTE_CHANGED_TEXT };
  }

  let Razorpay;
  try {
    Razorpay = await loadScript();
  } catch {
    return { status: 'error', reason: 'script_blocked', message: 'Could not open Razorpay. Check your connection and try again.' };
  }

  return new Promise((resolve) => {
    let lastFailure = null;
    let settled = false;
    const done = (r) => { if (!settled) { settled = true; resolve(r); } };

    const rzp = new Razorpay({
      key: keyId,
      order_id: orderId,
      amount,
      currency,
      name: shopName ? `bookledger · ${shopName}` : 'bookledger',
      description: `${planKey[0]}${planKey.slice(1).toLowerCase()} plan, one year`,
      prefill: prefill || undefined,
      notes: { plan: planKey },
      handler: async (resp) => {
        settled = true; // dismiss can no longer win
        onStage('confirming');
        const r = await confirm(resp);
        if (r.status === 'paid') {
          try { await refreshPlan(); } catch { /* plan shows on next load */ }
        }
        resolve(r);
      },
      modal: {
        ondismiss: () => done(lastFailure
          ? { status: 'failed', reason: lastFailure.reason, message: lastFailure.message }
          : { status: 'cancelled' }),
      },
    });
    rzp.on?.('payment.failed', (resp) => {
      // Razorpay keeps the sheet open so the customer can try again; the
      // reason is shown if they close it.
      const e = resp?.error || {};
      lastFailure = {
        reason: e.reason || e.code || 'payment_failed',
        message: e.description || 'The payment did not go through.',
      };
    });
    onStage('open');
    rzp.open();
  });
}

/**
 * The server's price for moving to `planKey` (get_plan_quote, migration
 * 20270181): kind, breakdown, pay-now amount and valid-until. Throws on
 * failure; the caller shows the reason and offers no Pay button.
 */
export async function getPlanQuote(planKey, { client = supabase } = {}) {
  const { data, error } = await client.rpc('get_plan_quote', { p_plan: planKey });
  if (error) throw error;
  return data;
}

/**
 * Choose the plan this shop moves to when its paid period ends (a lower plan,
 * or 'FREE' to cancel); null undoes the choice. No payment, no refund.
 */
export async function setPlanAfterPeriod(planKey, { client = supabase } = {}) {
  const { data, error } = await client.rpc('set_plan_after_period', { p_plan: planKey });
  if (error) throw error;
  return data;
}

/**
 * The shop's refunds of payments that were not needed (billing_refunds,
 * migration 20270182; RLS: own shop only), newest first. [] on any failure:
 * this only adds a line to Plan & billing.
 */
export async function getOpenRefunds({ client = supabase } = {}) {
  try {
    const { data, error } = await client
      .from('billing_refunds').select('amount_paise, status, created_at')
      .neq('status', 'processed').order('created_at', { ascending: false }).limit(10);
    if (error) throw error;
    return data || [];
  } catch (e) {
    console.warn('[plan] could not read refunds:', e?.message || e);
    return [];
  }
}
