/**
 * Operator email alerts about automatic refunds (migration 20270183).
 *
 * The database decides what is owed (billing_refund_alerts_due: once per
 * refund and kind, with a lease); this file only writes and sends the mail
 * and stores the answer with billing_refund_alert_result. A failed send keeps
 * the real reason in billing_refund_alerts.last_error and is retried by a
 * later sweep. Nothing here touches a refund.
 *
 * Channel: Resend (the provider that already sends bookledger's auth mail
 * from bookledger.in). Settings, read by NAME from deps.env:
 *   RESEND_API_KEY       Resend API key (sending access is enough)
 *   BILLING_ALERT_EMAIL  who gets the alerts; comma-separated for several
 *   BILLING_ALERT_FROM   optional sender, default "bookledger alerts <noreply@bookledger.in>"
 * Missing key or recipient: every owed alert is recorded as not sent, with
 * that reason, and retried later. The key is only put in the auth header.
 */
type RpcError = { message: string } | null;
export type AlertDeps = {
  env: (k: string) => string | undefined;
  rpc: (fn: string, args: Record<string, unknown>) => Promise<{ data: any; error: RpcError }>;
  fetch: typeof fetch;
  log?: (...a: unknown[]) => void;
};

export const RESEND_API = "https://api.resend.com/emails";
export const DEFAULT_ALERT_FROM = "bookledger alerts <noreply@bookledger.in>";

export type DueAlert = {
  alert_id: number;
  kind: "manual" | "first_failure" | "not_sent" | "not_confirmed" | "refund_sent" | string;
  send_attempt?: number;
  payment_id: string;
  order_id?: string | null;
  mode?: string | null;
  amount_paise: number;
  reason?: string | null;
  status?: string | null;
  refund_attempts?: number | null;
  last_error?: string | null;
  razorpay_refund_id?: string | null;
  created_at?: string | null;
  requested_at?: string | null;
  next_attempt_at?: string | null;
};

const HEADLINE: Record<string, string> = {
  manual: "Refund needs you: automatic refund gave up",
  first_failure: "Refund failed, retrying by itself",
  not_sent: "Refund not sent to Razorpay after 30 minutes",
  not_confirmed: "Refund not confirmed by Razorpay after 10 days",
  refund_sent: "Refund sent to Razorpay",
};

const WHAT_HAPPENED: Record<string, string> = {
  manual: "The automatic refund failed 20 times and has stopped trying.",
  first_failure: "The automatic refund failed. It will keep retrying on its own.",
  not_sent: "This refund has not reached Razorpay for over 30 minutes.",
  not_confirmed: "Razorpay accepted this refund over 10 days ago but has not confirmed that the money went back.",
  refund_sent: "Razorpay accepted an automatic refund. The money is on its way back to the customer.",
};

const TODO: Record<string, string> = {
  manual: "Refund this payment by hand in the Razorpay dashboard (Payments, find the payment id, Refund, full amount). When Razorpay confirms it, the refund webhook marks it done here.",
  first_failure: "Nothing yet. You will get one more mail only if it gives up. If the error looks like a setup problem (keys, key mode), fix that.",
  not_sent: "Check that the billing-refund-retry function and its cron job are running and that RAZORPAY_KEY_ID and RAZORPAY_KEY_SECRET are set. Or refund this payment by hand in Razorpay.",
  not_confirmed: "Look up the refund in Razorpay. If it shows processed, the webhook was missed and nothing is owed. If it failed, refund the payment by hand.",
  refund_sent: "Nothing. Refunds usually reach the customer in 5 to 7 working days. To stop these mails: update billing_alert_settings set alert_on_refund_sent = false;",
};

export const rupees = (paise: number) =>
  `Rs ${(Number(paise || 0) / 100).toFixed(2)}`;

/** Subject and plain-text body. No shop name, no personal data in the subject. */
export function alertMessage(a: DueAlert): { subject: string; text: string } {
  const test = a.mode && a.mode !== "live" ? " (test mode)" : "";
  const subject = `bookledger: ${HEADLINE[a.kind] ?? "Refund needs a look"}${test}`;
  const line = (k: string, v: unknown) => (v === null || v === undefined || v === "" ? null : `${k}: ${v}`);
  const text = [
    WHAT_HAPPENED[a.kind] ?? "An automatic refund needs a look.",
    "",
    line("Payment", a.payment_id),
    line("Order", a.order_id),
    line("Amount", rupees(a.amount_paise)),
    line("Why it is refunded", a.reason),
    line("Refund status", a.status),
    line("Attempts", a.refund_attempts),
    line("Last error", a.last_error),
    line("Razorpay refund", a.razorpay_refund_id),
    line("Key mode", a.mode),
    line("Recorded", a.created_at),
    line("Sent to Razorpay", a.requested_at),
    "",
    `What to do: ${TODO[a.kind] ?? "Look at billing_refunds_attention."}`,
    "",
    "Details: select * from billing_refunds_attention;",
  ].filter((l) => l !== null).join("\n");
  return { subject, text };
}

const recipients = (env: AlertDeps["env"]) =>
  String(env("BILLING_ALERT_EMAIL") ?? "").split(",").map((s) => s.trim()).filter((s) => s.includes("@"));

/** Send one alert. Returns the provider's message id, or throws with the real reason. */
async function sendOne(deps: AlertDeps, a: DueAlert): Promise<string | null> {
  const key = deps.env("RESEND_API_KEY");
  const to = recipients(deps.env);
  if (!key) throw new Error("RESEND_API_KEY not set");
  if (!to.length) throw new Error("BILLING_ALERT_EMAIL not set");
  const { subject, text } = alertMessage(a);
  const res = await deps.fetch(RESEND_API, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${key}`,
      // A retry after a lost answer is not mailed twice (Resend keeps it 24 h).
      "Idempotency-Key": `refund-alert-${a.alert_id}`,
    },
    body: JSON.stringify({ from: deps.env("BILLING_ALERT_FROM") || DEFAULT_ALERT_FROM, to, subject, text }),
  });
  let body: any = null;
  try { body = await res.json(); } catch { /* empty body */ }
  if (!res.ok) {
    throw new Error(`Resend ${res.status}: ${body?.name ?? ""} ${body?.message ?? "no message"}`.replace(/\s+/g, " ").trim());
  }
  return body?.id ? String(body.id) : null;
}

export type AlertSweep = { owed: number; sent: number; failed: number; error?: string };

/**
 * Send every alert the database says is owed and store each answer. A send
 * failure is logged, stored on the alert row, and retried later; only a
 * crashing database call can throw (the sweep catches that too).
 */
export async function sendRefundAlerts(deps: AlertDeps): Promise<AlertSweep> {
  const log = deps.log ?? ((...a: unknown[]) => console.error(...a));
  const due = await deps.rpc("billing_refund_alerts_due", { p_limit: 20 });
  if (due.error) {
    log("refund alerts: billing_refund_alerts_due failed", due.error.message);
    return { owed: 0, sent: 0, failed: 0, error: due.error.message };
  }
  const list: DueAlert[] = Array.isArray(due.data) ? due.data : [];
  let sent = 0, failed = 0;
  for (const a of list) {
    let ok = false, messageId: string | null = null, err: string | null = null;
    try {
      messageId = await sendOne(deps, a);
      ok = true;
    } catch (e) {
      err = String((e as Error)?.message ?? e).slice(0, 1000);
    }
    const rec = await deps.rpc("billing_refund_alert_result", {
      p_alert_id: a.alert_id, p_ok: ok, p_error: err, p_message_id: messageId,
    });
    if (rec.error) log("refund alerts: could not store the result", a.alert_id, ok ? "sent" : err, rec.error.message);
    if (ok) sent++;
    else { failed++; log("refund alerts: not sent, will retry", a.alert_id, a.kind, a.payment_id, err); }
  }
  return { owed: list.length, sent, failed };
}
