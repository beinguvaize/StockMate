/**
 * Pay once for a year (Razorpay Orders API): the three request handlers.
 * ===========================================================================
 * create-order, verify-payment and razorpay-webhook are thin index.ts files
 * that pass real dependencies in here. Everything that decides something is in
 * this file, with its dependencies injected, so src/lib/razorpayBilling.test.js
 * can run it with fakes: no network, no database, no keys.
 *
 * Who decides what:
 *  - The PRICE comes from billing_plan_prices through billing_order_terms().
 *    The browser names a plan and nothing else.
 *  - OWNER-only is billing_order_terms() too (the database, not this file).
 *  - The GRANT is grant_paid_plan(), idempotent on the payment id. Both the
 *    verify path and the webhook call it; whichever comes second is a no-op.
 *  - What an order BUYS (new year, renewal, or an upgrade for the days left)
 *    is decided and stored by the database when the order is recorded
 *    (_billing_quote, migration 20270181); the grant gives exactly that.
 *  - A FULL refund (refund.processed, issued by the owner in the Razorpay
 *    dashboard) is undone by revert_paid_plan(); partial refunds only log.
 *  - A captured payment that buys NOTHING (another tab paid first, the shop
 *    changed, ...: migration 20270182) is refunded in full automatically.
 *    grant_paid_plan() decides and records the intent; billing_refund_claim()
 *    hands one due refund to processRefund() below, which only makes the
 *    Razorpay calls and stores the answer with billing_refund_record().
 *
 * Keys come from deps.env (Deno.env in production): RAZORPAY_KEY_ID,
 * RAZORPAY_KEY_SECRET, RAZORPAY_WEBHOOK_SECRET, RAZORPAY_MODE, and
 * BILLING_TEST_TENANTS (comma-separated tenant ids allowed to pay while
 * RAZORPAY_MODE is not exactly "live"; empty = nobody). The secret is
 * used for the HMAC and the basic-auth header only, and never logged or
 * returned. key_id is publishable and goes to the browser.
 */
import {
  basicAuth, checkoutSignatureOk, paymentMatchesOrder, RAZORPAY_API, webhookSignatureOk,
} from "./razorpay.ts";
import { sendRefundAlerts } from "./refundAlerts.ts";

type RpcError = { message: string; hint?: string | null; code?: string | null } | null;
export type BillingDeps = {
  env: (k: string) => string | undefined;
  /** Supabase auth: the user id for this access token, or null. */
  userIdFromToken: (jwt: string) => Promise<string | null>;
  /** Service-role RPC. */
  rpc: (fn: string, args: Record<string, unknown>) => Promise<{ data: any; error: RpcError }>;
  fetch: typeof fetch;
  log?: (...a: unknown[]) => void;
  cors?: Record<string, string>;
};

const DEFAULT_CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const reply = (deps: BillingDeps, body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...(deps.cors ?? DEFAULT_CORS), "content-type": "application/json" },
  });

const logOf = (deps: BillingDeps) => deps.log ?? ((...a: unknown[]) => console.error(...a));

async function callerId(req: Request, deps: BillingDeps): Promise<string | null> {
  const h = req.headers.get("Authorization") ?? "";
  const token = h.startsWith("Bearer ") ? h.slice(7).trim() : "";
  if (!token) return null;
  try { return await deps.userIdFromToken(token); } catch { return null; }
}

async function readJson(req: Request): Promise<Record<string, unknown> | null> {
  try {
    const b = await req.json();
    return b && typeof b === "object" ? b as Record<string, unknown> : null;
  } catch { return null; }
}

// ─────────────────────────────────────────────────────────────────────────────
// Test-mode guard
// ─────────────────────────────────────────────────────────────────────────────
// With test keys on a real database, any owner calling create-order directly
// could "pay" with a test UPI id. So unless RAZORPAY_MODE is exactly "live",
// only the shops listed in BILLING_TEST_TENANTS (comma-separated tenant ids)
// may create an order or be granted a plan. An empty or missing list allows
// nobody. In live mode the list is ignored. grant_paid_plan() repeats the same
// check with the mode and list passed in, so the webhook cannot skip it.
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export const billingMode = (env: BillingDeps["env"]): "live" | "test" =>
  env("RAZORPAY_MODE") === "live" ? "live" : "test";

export function testTenants(env: BillingDeps["env"]): string[] {
  return String(env("BILLING_TEST_TENANTS") ?? "")
    .split(",").map((t) => t.trim().toLowerCase()).filter((t) => UUID_RE.test(t));
}

export function tenantAllowed(env: BillingDeps["env"], tenantId: unknown): boolean {
  if (billingMode(env) === "live") return true;
  return testTenants(env).includes(String(tenantId ?? "").toLowerCase());
}

const NOT_OPEN = { error: "test_mode_not_allowed", message: "Online payment is not open for this shop yet." };

const HINT_STATUS: Record<string, [number, string]> = {
  BAD_PLAN: [400, "bad_plan"],
  NOT_OWNER: [403, "not_owner"],
  NOT_YOUR_ORDER: [403, "not_your_order"],
  AMOUNT_MISMATCH: [500, "amount_mismatch"],
  DOWNGRADE_SCHEDULE: [409, "downgrade_schedule"],
  MANAGED_PLAN: [409, "managed_plan"],
};

// Why a plan cannot be bought online right now (billing_order_terms answers
// `refused` instead of a price). Said plainly; the dialog offers the way out.
const REFUSED: Record<string, string> = {
  DOWNGRADE_SCHEDULE: "Your current plan is paid for. To move to a lower plan, choose it to start when your paid period ends.",
  MANAGED_PLAN: "Your plan was set up with us. Contact us to change it.",
};

/**
 * The breakdown the customer is shown before paying, from the server's own
 * quote (billing_order_terms -> _billing_quote, migration 20270181). The
 * browser never sends an amount; it shows these numbers and pays this order.
 */
export function quoteSummary(q: any) {
  return {
    kind: q?.kind ?? null,
    plan: q?.plan ?? null,
    from_plan: q?.from_plan ?? null,
    from_paid_until: q?.from_paid_until ?? null,
    list_price_paise: q?.list_price_paise ?? null,
    new_part_paise: q?.new_part_paise ?? null,
    credit_paise: q?.credit_paise ?? null,
    amount_paise: q?.amount_paise ?? null,
    days_left: q?.days_left ?? null,
    valid_until: q?.valid_until ?? null,
    minimum_applied: !!q?.minimum_applied,
  };
}

// ─────────────────────────────────────────────────────────────────────────────
// Automatic refund of a payment that bought nothing (migration 20270182)
// ─────────────────────────────────────────────────────────────────────────────
/** What the customer is told after paying for something that was not applied. */
export const NOT_APPLIED_MESSAGE =
  "This payment was not needed. Your plan had already changed. It is being refunded in full to the same payment method; refunds usually reach you in 5 to 7 working days.";

export type RefundOutcome = {
  status: string;           // requested | processed | failed | in_progress | not_due | done | no_refund | mode_mismatch | not_configured | error
  refund_id?: string | null;
  error?: string;
};

const rzError = (status: number, body: any) =>
  `${status} ${body?.error?.code ?? ""}: ${body?.error?.description ?? "no description"}`.trim();

/**
 * Refund one payment in full if the database says a refund is due for it.
 * Never decides whether to refund: billing_refund_claim() does (one caller at
 * a time, right key mode, not already done). Steps:
 *   1. read the payment back from Razorpay: if it is already refunded (a
 *      retry after a lost answer, or the owner refunded it by hand), record
 *      that instead of asking again;
 *   2. otherwise POST /payments/:id/refund with X-Refund-Idempotency set to
 *      the key the database gave (stable per payment), so a retried call can
 *      never create a second refund;
 *   3. store the answer, or the real failure reason (it stays retryable).
 */
export async function processRefund(deps: BillingDeps, paymentId: string): Promise<RefundOutcome> {
  const log = logOf(deps);
  const keyId = deps.env("RAZORPAY_KEY_ID");
  const keySecret = deps.env("RAZORPAY_KEY_SECRET");
  if (!keyId || !keySecret) {
    log("refund: RAZORPAY_KEY_ID / RAZORPAY_KEY_SECRET not set; refund left pending", paymentId);
    return { status: "not_configured" };
  }
  const claim = await deps.rpc("billing_refund_claim", { p_payment_id: paymentId, p_mode: billingMode(deps.env) });
  if (claim.error) {
    log("refund: billing_refund_claim failed", paymentId, claim.error.message);
    return { status: "error", error: claim.error.message };
  }
  const c = claim.data ?? {};
  if (!c.claimed) {
    if (c.reason === "mode_mismatch") log("refund: payment belongs to the other key mode; left for a person", paymentId);
    return { status: String(c.reason ?? c.status ?? "not_claimed"), refund_id: c.razorpay_refund_id ?? null };
  }
  const amount = Number(c.amount_paise);
  const auth = basicAuth(keyId, keySecret);

  const record = async (ok: boolean, refundId: string | null, refundStatus: string | null, err: string | null): Promise<RefundOutcome> => {
    const rec = await deps.rpc("billing_refund_record", {
      p_payment_id: paymentId, p_ok: ok, p_refund_id: refundId, p_refund_status: refundStatus, p_error: err,
    });
    if (rec.error) {
      // The lease runs out and the next try reads the payment back first, so
      // nothing is refunded twice; but say it loudly.
      log("refund: could not store the result", paymentId, ok ? `refund ${refundId}` : err, rec.error.message);
    }
    if (!ok) {
      log("refund: failed, will retry", paymentId, err);
      return { status: "failed", error: err ?? undefined };
    }
    return { status: refundStatus === "processed" ? "processed" : "requested", refund_id: refundId };
  };

  // 1. Razorpay's own record of the payment.
  let payment: any = null;
  try {
    const pr = await deps.fetch(`${RAZORPAY_API}/payments/${encodeURIComponent(paymentId)}`, { headers: { authorization: auth } });
    try { payment = await pr.json(); } catch { /* empty body */ }
    if (!pr.ok) return record(false, null, null, `payment read: ${rzError(pr.status, payment)}`);
  } catch (e) {
    return record(false, null, null, `payment read: Razorpay unreachable: ${String((e as Error)?.message ?? e)}`);
  }
  const refunded = Number(payment?.amount_refunded ?? 0);
  if (refunded >= amount) {
    return record(true, null, "requested", null);
  }
  if (refunded > 0) {
    // Someone refunded part of it by hand. Asking for the full amount again
    // would fail or over-refund: a person decides.
    return record(false, null, null, `payment already partly refunded (${refunded} of ${amount} paise); refund the rest by hand`);
  }
  if (payment?.status !== "captured") {
    return record(false, null, null, `payment is ${String(payment?.status ?? "unknown")}, not captured yet`);
  }

  // 2. The refund itself, idempotent at Razorpay.
  try {
    const rr = await deps.fetch(`${RAZORPAY_API}/payments/${encodeURIComponent(paymentId)}/refund`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: auth,
        "X-Refund-Idempotency": String(c.idempotency_key),
      },
      body: JSON.stringify({
        amount, speed: "normal",
        notes: { reason: "plan_not_applied", why: String(c.reason ?? ""), order_id: String(c.order_id ?? "") },
      }),
    });
    let refund: any = null;
    try { refund = await rr.json(); } catch { /* empty body */ }
    if (!rr.ok || !refund?.id) return record(false, null, null, `refund: ${rzError(rr.status, refund)}`);
    if (refund.status === "failed") {
      // The same key would only return this failed refund again: the database
      // marks it failed and moves to a new key for the next try.
      const f = await deps.rpc("billing_refund_failed", {
        p_payment_id: paymentId, p_refund_id: String(refund.id),
        p_error: "failed at once by Razorpay", p_mode: billingMode(deps.env),
      });
      if (f.error) log("refund: could not store the failure", paymentId, refund.id, f.error.message);
      log("refund: Razorpay failed the refund at once, will retry with a new key", paymentId, refund.id);
      return { status: "failed", refund_id: String(refund.id), error: "failed at Razorpay" };
    }
    return record(true, String(refund.id), String(refund.status ?? "pending"), null);
  } catch (e) {
    return record(false, null, null, `refund: Razorpay unreachable: ${String((e as Error)?.message ?? e)}`);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// create-order
// ─────────────────────────────────────────────────────────────────────────────
export async function handleCreateOrder(req: Request, deps: BillingDeps): Promise<Response> {
  const log = logOf(deps);
  if (req.method === "OPTIONS") return new Response("ok", { headers: deps.cors ?? DEFAULT_CORS });
  if (req.method !== "POST") return reply(deps, { error: "method_not_allowed" }, 405);

  const userId = await callerId(req, deps);
  if (!userId) return reply(deps, { error: "not_signed_in", message: "Please sign in again." }, 401);

  const keyId = deps.env("RAZORPAY_KEY_ID");
  const keySecret = deps.env("RAZORPAY_KEY_SECRET");
  if (!keyId || !keySecret) {
    log("create-order: RAZORPAY_KEY_ID / RAZORPAY_KEY_SECRET not set");
    return reply(deps, { error: "not_configured", message: "Online payment is not set up yet." }, 500);
  }
  const mode = billingMode(deps.env);

  const body = await readJson(req);

  // { action: "availability" }: may THIS signed-in person pay online? The
  // Upgrade dialog asks before showing a Pay button. Same rules as an order:
  // the shop's owner, and in test mode a listed shop. Never says why not.
  if (body?.action === "availability") {
    const t = await deps.rpc("billing_order_terms", { p_user_id: userId, p_plan: "PRO" });
    if (t.error && !HINT_STATUS[String(t.error.hint ?? "")]) {
      log("create-order: availability check failed", t.error.message);
    }
    const available = !t.error && tenantAllowed(deps.env, t.data?.tenant_id);
    return reply(deps, { online_payment_available: available, mode });
  }
  const plan = typeof body?.plan === "string" ? body.plan.trim().toUpperCase() : "";
  if (!plan) return reply(deps, { error: "bad_plan", message: "Pick a plan." }, 400);

  // Price and owner check, both from the database.
  const terms = await deps.rpc("billing_order_terms", { p_user_id: userId, p_plan: plan });
  if (terms.error) {
    const mapped = HINT_STATUS[String(terms.error.hint ?? "")];
    if (mapped) return reply(deps, { error: mapped[1], message: terms.error.message }, mapped[0]);
    log("create-order: billing_order_terms failed", terms.error.message);
    return reply(deps, { error: "server_error", message: "Could not start the payment. Try again." }, 500);
  }
  if (!tenantAllowed(deps.env, terms.data?.tenant_id)) {
    log("create-order: test mode, shop not in BILLING_TEST_TENANTS", terms.data?.tenant_id);
    return reply(deps, NOT_OPEN, 403);
  }
  const refused = terms.data?.refused ? String(terms.data.refused) : "";
  if (refused) {
    return reply(deps, {
      error: refused.toLowerCase(),
      message: REFUSED[refused] ?? "This plan cannot be bought online right now.",
    }, 409);
  }
  const amount = Number(terms.data?.amount_paise);
  const currency = String(terms.data?.currency ?? "INR");
  if (!Number.isInteger(amount) || amount < 100) {
    log("create-order: bad price row", plan, amount);
    return reply(deps, { error: "server_error", message: "Could not start the payment. Try again." }, 500);
  }

  let rz: Response;
  try {
    rz = await deps.fetch(`${RAZORPAY_API}/orders`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: basicAuth(keyId, keySecret) },
      body: JSON.stringify({
        amount, currency,
        receipt: `bl_${String(terms.data.tenant_id).slice(0, 8)}_${Date.now()}`.slice(0, 40),
        notes: { tenant_id: String(terms.data.tenant_id), plan, kind: String(terms.data?.kind ?? "") },
      }),
    });
  } catch (e) {
    log("create-order: Razorpay unreachable", String((e as Error)?.message ?? e));
    return reply(deps, { error: "razorpay_error", message: "Could not reach the payment service. Try again." }, 500);
  }
  let order: any = null;
  try { order = await rz.json(); } catch { /* empty body */ }
  if (rz.status === 401) {
    log("create-order: Razorpay refused the API key (401)");
    return reply(deps, { error: "razorpay_auth", message: "Online payment is not set up correctly." }, 401);
  }
  if (!rz.ok || !order?.id) {
    log("create-order: Razorpay order failed", rz.status, order?.error?.description);
    return reply(deps, { error: "razorpay_error", message: "Could not start the payment. Try again." }, 500);
  }
  if (Number(order.amount) !== amount) {
    log("create-order: Razorpay returned a different amount", order.amount, amount);
    return reply(deps, { error: "razorpay_error", message: "Could not start the payment. Try again." }, 500);
  }

  // Stored BEFORE the customer pays: verify and the webhook need it.
  const rec = await deps.rpc("billing_record_order", {
    p_user_id: userId, p_plan: plan, p_razorpay_order_id: order.id,
    p_amount_paise: amount, p_currency: currency, p_mode: mode,
  });
  if (rec.error) {
    log("create-order: could not record order", order.id, rec.error.message);
    return reply(deps, { error: "server_error", message: "Could not start the payment. Try again." }, 500);
  }

  return reply(deps, {
    order_id: order.id, amount, currency, key_id: keyId, plan,
    quote: quoteSummary(terms.data),
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// verify-payment
// ─────────────────────────────────────────────────────────────────────────────
export async function handleVerifyPayment(req: Request, deps: BillingDeps): Promise<Response> {
  const log = logOf(deps);
  if (req.method === "OPTIONS") return new Response("ok", { headers: deps.cors ?? DEFAULT_CORS });
  if (req.method !== "POST") return reply(deps, { error: "method_not_allowed" }, 405);

  const userId = await callerId(req, deps);
  if (!userId) return reply(deps, { error: "not_signed_in", message: "Please sign in again." }, 401);

  const body = await readJson(req);
  const orderId = typeof body?.razorpay_order_id === "string" ? body.razorpay_order_id : "";
  const paymentId = typeof body?.razorpay_payment_id === "string" ? body.razorpay_payment_id : "";
  const signature = typeof body?.razorpay_signature === "string" ? body.razorpay_signature : "";
  if (!orderId || !paymentId || !signature) {
    return reply(deps, { error: "missing_fields", message: "Payment details are missing." }, 400);
  }

  const keyId = deps.env("RAZORPAY_KEY_ID");
  const keySecret = deps.env("RAZORPAY_KEY_SECRET");
  if (!keyId || !keySecret) {
    log("verify-payment: RAZORPAY_KEY_ID / RAZORPAY_KEY_SECRET not set");
    return reply(deps, { error: "not_configured", status: "unconfirmed", message: "Could not confirm the payment yet." }, 500);
  }

  if (!(await checkoutSignatureOk(orderId, paymentId, signature, keySecret))) {
    log("verify-payment: signature mismatch", orderId);
    return reply(deps, { error: "bad_signature", message: "The payment could not be verified." }, 400);
  }

  const own = await deps.rpc("billing_order_for_payment", { p_user_id: userId, p_razorpay_order_id: orderId });
  if (own.error) {
    const mapped = HINT_STATUS[String(own.error.hint ?? "")];
    if (mapped) return reply(deps, { error: mapped[1], message: own.error.message }, mapped[0]);
    log("verify-payment: order lookup failed", own.error.message);
    return reply(deps, { error: "server_error", status: "unconfirmed", message: "Could not confirm the payment yet." }, 500);
  }
  const o = own.data ?? {};
  if (!tenantAllowed(deps.env, o.tenant_id)) {
    log("verify-payment: test mode, shop not in BILLING_TEST_TENANTS", o.tenant_id);
    return reply(deps, NOT_OPEN, 403);
  }
  if (o.status === "paid" && o.razorpay_payment_id === paymentId) {
    return reply(deps, { ok: true, status: "paid", plan: o.plan, period_end: o.period_end, duplicate: true });
  }

  // Razorpay's own record of the payment, not the browser's word for it.
  let pr: Response;
  try {
    pr = await deps.fetch(`${RAZORPAY_API}/payments/${encodeURIComponent(paymentId)}`, {
      headers: { authorization: basicAuth(keyId, keySecret) },
    });
  } catch (e) {
    log("verify-payment: Razorpay unreachable", String((e as Error)?.message ?? e));
    return reply(deps, { error: "razorpay_unreachable", status: "unconfirmed", message: "Could not confirm the payment yet." }, 502);
  }
  let payment: any = null;
  try { payment = await pr.json(); } catch { /* empty body */ }
  if (!pr.ok) {
    log("verify-payment: Razorpay payment fetch failed", pr.status, payment?.error?.description);
    return reply(deps, { error: "razorpay_error", status: "unconfirmed", message: "Could not confirm the payment yet." }, pr.status === 401 ? 500 : 502);
  }
  const match = paymentMatchesOrder(payment, orderId, Number(o.amount_paise));
  if (!match.ok && match.reason === "status_refunded") {
    return reply(deps, { error: "refunded", message: "This payment has already been refunded in full." }, 409);
  }
  if (!match.ok) {
    log("verify-payment: payment does not match order", orderId, match.reason);
    return reply(deps, { error: "payment_mismatch", reason: match.reason, message: "This payment does not match the order." }, 400);
  }

  const g = await deps.rpc("grant_paid_plan", {
    p_razorpay_order_id: orderId, p_razorpay_payment_id: paymentId,
    p_amount_paise: Number(payment.amount), p_source: "verify",
    p_mode: billingMode(deps.env), p_test_tenants: testTenants(deps.env),
  });
  if (g.error) {
    log("verify-payment: grant_paid_plan failed", orderId, g.error.message);
    return reply(deps, { error: "server_error", status: "unconfirmed", message: "Could not confirm the payment yet." }, 500);
  }
  if (!g.data?.ok && g.data?.not_applied) {
    // Paid, but it bought nothing: refunded in full (or queued for retry).
    log("verify-payment: payment not applied, refunding", orderId, g.data?.reason);
    const refund = g.data?.refund_due ? await processRefund(deps, paymentId) : { status: "queued" };
    return reply(deps, {
      error: "not_applied", reason: g.data?.reason, refund: refund.status,
      plan: g.data?.current_plan ?? null, plan_paid_until: g.data?.plan_paid_until ?? null,
      message: NOT_APPLIED_MESSAGE,
    }, 409);
  }
  if (!g.data?.ok) {
    log("verify-payment: grant refused", orderId, g.data?.reason);
    return reply(deps, { error: "grant_refused", reason: g.data?.reason, message: "The payment was received but the plan could not be applied. We will sort it out." }, 409);
  }
  return reply(deps, { ok: true, status: "paid", plan: g.data.plan, period_end: g.data.period_end, duplicate: !!g.data.duplicate });
}

// ─────────────────────────────────────────────────────────────────────────────
// razorpay-webhook
// ─────────────────────────────────────────────────────────────────────────────
// Subscription events keep going to apply_subscription_event exactly as
// before. payment.captured / order.paid for one of OUR orders now grant the
// plan through grant_paid_plan: the backstop for a customer who paid and then
// closed the tab before verify-payment answered.
export async function handleWebhook(req: Request, deps: BillingDeps): Promise<Response> {
  const log = logOf(deps);
  const text = (body: string, status: number) =>
    new Response(body, { status, headers: { "content-type": "application/json" } });
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  const secret = deps.env("RAZORPAY_WEBHOOK_SECRET");
  if (!secret) {
    // Fail closed. A missing secret must never mean "skip verification".
    log("razorpay-webhook: RAZORPAY_WEBHOOK_SECRET is not set");
    return new Response("misconfigured", { status: 500 });
  }

  // RAW body: the signature is over these exact bytes.
  const raw = await req.text();
  if (!(await webhookSignatureOk(raw, req.headers.get("x-razorpay-signature"), secret))) {
    // 400, not 401: Razorpay should not retry a body that will never verify.
    log("razorpay-webhook: signature mismatch");
    return new Response("invalid signature", { status: 400 });
  }

  let body: any;
  try { body = JSON.parse(raw); } catch { return new Response("bad json", { status: 400 }); }
  const eventType = String(body?.event ?? "");
  const headerId = req.headers.get("x-razorpay-event-id");

  // ── One-off order payments ────────────────────────────────────────────────
  if (eventType === "payment.captured" || eventType === "order.paid") {
    const pay = body?.payload?.payment?.entity;
    const orderId = pay?.order_id ?? body?.payload?.order?.entity?.id;
    if (!pay?.id || !orderId) return text(JSON.stringify({ ok: true, ignored: eventType }), 200);
    const { data, error } = await deps.rpc("grant_paid_plan", {
      p_razorpay_order_id: orderId,
      p_razorpay_payment_id: pay.id,
      p_amount_paise: Number(pay.amount),
      p_source: "webhook",
      p_event_id: headerId ?? `${eventType}:${pay.id}`,
      p_payload: body,
      p_mode: billingMode(deps.env),
      p_test_tenants: testTenants(deps.env),
    });
    if (error) {
      // 500 so Razorpay retries: a database blip must not lose a payment.
      log("razorpay-webhook: grant_paid_plan failed", orderId, error.message);
      return new Response("rpc failed", { status: 500 });
    }
    if (data?.refund_due) {
      // Paid but not applied (or a redelivery while its refund is still due):
      // refund it now. A failure is stored and retried by the sweep; the
      // webhook is still acknowledged so Razorpay keeps delivering others.
      const refund = await processRefund(deps, pay.id);
      log("razorpay-webhook: payment not applied, refund", orderId, data?.reason ?? "redelivery", refund.status);
      return text(JSON.stringify({ ...data, refund: refund.status }), 200);
    }
    if (!data?.ok && data?.reason !== "unknown_order") {
      // Not refunded automatically (payment already used for another order,
      // key mode / test-shop guard): acknowledge, leave a line for a person.
      log("razorpay-webhook: order payment not granted", orderId, data?.reason);
    }
    return text(JSON.stringify(data ?? { ok: true }), 200);
  }

  // ── Refunds (issued by the owner in the Razorpay dashboard) ──────────────
  // refund.processed = the money has gone back. A FULL refund of one of our
  // orders puts the shop back to the plan it had before that order
  // (revert_paid_plan); a partial one changes nothing and is only logged.
  // refund.created is acknowledged and ignored: a refund that is created can
  // still fail. refund.failed is handled below.
  if (eventType === "refund.processed") {
    const refund = body?.payload?.refund?.entity;
    const pay = body?.payload?.payment?.entity;
    const paymentId = refund?.payment_id ?? pay?.id;
    if (!paymentId) return text(JSON.stringify({ ok: true, ignored: eventType }), 200);
    // The payment's running total refunded, when Razorpay sends it; else this
    // refund's own amount.
    const refunded = Number(pay?.amount_refunded ?? refund?.amount);
    const { data, error } = await deps.rpc("revert_paid_plan", {
      p_razorpay_payment_id: paymentId,
      p_refunded_paise: Number.isFinite(refunded) ? Math.trunc(refunded) : null,
      p_refund_id: refund?.id ?? null,
      p_event_id: headerId ?? `refund.processed:${refund?.id ?? paymentId}`,
      p_payload: body,
      p_mode: billingMode(deps.env),
    });
    if (error) {
      log("razorpay-webhook: revert_paid_plan failed", paymentId, error.message);
      return new Response("rpc failed", { status: 500 });
    }
    if (data?.unapplied) {
      // A payment that never granted anything: nothing to revert.
      if (data?.partial) log("razorpay-webhook: partial refund of an unapplied payment", paymentId);
    } else if (data?.partial) {
      log("razorpay-webhook: partial refund, plan unchanged", paymentId, data?.refunded_paise, "of", data?.amount_paise);
    } else if (data?.ok === false && data?.reason !== "unknown_order") {
      log("razorpay-webhook: refund not applied", paymentId, data?.reason);
    } else if (data?.reverted === false) {
      // Marked refunded, but the plan was left alone: a person must look.
      log("razorpay-webhook: refund recorded, plan NOT reverted", paymentId, data?.reason);
    }
    return text(JSON.stringify(data ?? { ok: true }), 200);
  }

  // refund.failed: if it is one of OUR automatic refunds, make it due again
  // (with a new idempotency key). Any other refund is only acknowledged.
  if (eventType === "refund.failed") {
    const refund = body?.payload?.refund?.entity;
    const paymentId = refund?.payment_id ?? body?.payload?.payment?.entity?.id;
    if (!paymentId) return text(JSON.stringify({ ok: true, ignored: eventType }), 200);
    const { data, error } = await deps.rpc("billing_refund_failed", {
      p_payment_id: paymentId, p_refund_id: refund?.id ?? null,
      p_error: String(refund?.error_description ?? refund?.status_details?.description ?? refund?.status ?? ""),
      p_mode: billingMode(deps.env),
    });
    if (error) {
      log("razorpay-webhook: billing_refund_failed failed", paymentId, error.message);
      return new Response("rpc failed", { status: 500 });
    }
    if (!data?.ignored) log("razorpay-webhook: automatic refund failed at Razorpay, will retry", paymentId, refund?.id);
    return text(JSON.stringify(data ?? { ok: true }), 200);
  }

  // ── Subscriptions (unchanged behaviour) ───────────────────────────────────
  const sub = body?.payload?.subscription?.entity;
  if (!sub?.id) return text(JSON.stringify({ ok: true, ignored: eventType }), 200);
  const eventId = headerId ?? `${eventType}:${sub.id}:${body.created_at}`;
  const periodEnd = sub.current_end ? new Date(sub.current_end * 1000).toISOString() : null;
  const { data, error } = await deps.rpc("apply_subscription_event", {
    p_event_id: eventId,
    p_event_type: eventType,
    p_subscription_id: sub.id,
    p_plan_id: sub.plan_id ?? null,
    p_status: sub.status ?? "unknown",
    p_period_end: periodEnd,
    p_payload: body,
  });
  if (error) {
    log("razorpay-webhook: apply_subscription_event failed", error.message);
    return new Response("rpc failed", { status: 500 });
  }
  return text(JSON.stringify(data), 200);
}

// ─────────────────────────────────────────────────────────────────────────────
// billing-refund-retry (pg_cron every 10 minutes, only when a refund is due)
// ─────────────────────────────────────────────────────────────────────────────
// Body { action: "cron" }, header x-cron-secret checked against the vault
// (billing_cron_secret_ok). Refunds every due payment of this key mode, up to
// 10 per run. deps.background, when given (EdgeRuntime.waitUntil), lets the
// function answer at once while the work finishes.
export async function handleRefundRetry(
  req: Request, deps: BillingDeps & { background?: (p: Promise<unknown>) => void },
): Promise<Response> {
  const log = logOf(deps);
  const out = (b: unknown, status = 200) =>
    new Response(JSON.stringify(b), { status, headers: { "content-type": "application/json" } });
  if (req.method !== "POST") return out({ error: "method_not_allowed" }, 405);
  const given = req.headers.get("x-cron-secret") ?? "";
  if (!given) return out({ error: "unauthorized" }, 401);
  const chk = await deps.rpc("billing_cron_secret_ok", { p_secret: given });
  if (chk.error) log("billing-refund-retry: cron key check failed", chk.error.message);
  if (chk.data !== true) return out({ error: "unauthorized" }, 401);

  const refunds = async () => {
    const due = await deps.rpc("billing_refunds_due", { p_mode: billingMode(deps.env), p_limit: 10 });
    if (due.error) {
      log("billing-refund-retry: billing_refunds_due failed", due.error.message);
      return { error: due.error.message };
    }
    const ids: string[] = (Array.isArray(due.data) ? due.data : [])
      .map((x: unknown) => (typeof x === "string" ? x : (x as any)?.billing_refunds_due))
      .filter((x: unknown): x is string => typeof x === "string" && x.length > 0);
    const results: Record<string, string> = {};
    for (const id of ids) results[id] = (await processRefund(deps, id)).status;
    if (ids.length) log("billing-refund-retry: done", JSON.stringify(results));
    return { tried: ids.length, results };
  };
  // Operator alerts (20270183) go AFTER the refund work, so the mail reports
  // what this sweep left, and a mail problem can never hold up a refund.
  const run = async () => {
    let out: Record<string, unknown>;
    try { out = await refunds(); } catch (e) {
      log("billing-refund-retry: refunds crashed", String((e as Error)?.message ?? e));
      out = { error: String((e as Error)?.message ?? e) };
    }
    try { out.alerts = await sendRefundAlerts(deps); } catch (e) {
      log("billing-refund-retry: alerts crashed", String((e as Error)?.message ?? e));
      out.alerts = { error: String((e as Error)?.message ?? e) };
    }
    return out;
  };
  if (deps.background) {
    deps.background(run().catch((e) => log("billing-refund-retry: crashed", String((e as Error)?.message ?? e))));
    return out({ ok: true, started: true }, 202);
  }
  return out({ ok: true, ...(await run()) });
}
