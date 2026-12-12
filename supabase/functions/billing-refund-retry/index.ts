/**
 * billing-refund-retry: retries automatic refunds of payments that bought
 * nothing (migration 20270182) whose first try failed or was cut short.
 * Called by pg_cron (job billing-refund-retry, every 10 minutes, only when a
 * refund is due) with x-cron-secret from the vault; logic in
 * ../_shared/billingHandlers.ts (handleRefundRetry, processRefund).
 * Deploy with --no-verify-jwt: the cron call has no Supabase JWT.
 */
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { handleRefundRetry } from "../_shared/billingHandlers.ts";
import { billingDeps } from "../_shared/billingDeps.ts";

const deps = { ...billingDeps(), background: (p: Promise<unknown>) => EdgeRuntime.waitUntil(p) };
Deno.serve((req) => handleRefundRetry(req, deps));
