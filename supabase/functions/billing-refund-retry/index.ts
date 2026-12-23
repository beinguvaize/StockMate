/**
 * billing-refund-retry: retries automatic refunds of payments that bought
 * nothing (migration 20270182) whose first try failed or was cut short.
 * After the refunds it mails the operator any refund alert the database says
 * is owed (migration 20270183, ../_shared/refundAlerts.ts; settings
 * RESEND_API_KEY, BILLING_ALERT_EMAIL, optional BILLING_ALERT_FROM).
 * Called by pg_cron (job billing-refund-retry, every 10 minutes, only when a
 * refund is due or an alert is owed) with x-cron-secret from the vault; logic
 * in ../_shared/billingHandlers.ts (handleRefundRetry, processRefund).
 * Deploy with --no-verify-jwt: the cron call has no Supabase JWT.
 */
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { handleRefundRetry } from "../_shared/billingHandlers.ts";
import { billingDeps } from "../_shared/billingDeps.ts";

// @ts-ignore EdgeRuntime is provided by the Supabase runtime (as in drive-backup)
const deps = { ...billingDeps(), background: (p: Promise<unknown>) => EdgeRuntime.waitUntil(p) };
Deno.serve((req) => handleRefundRetry(req, deps));
