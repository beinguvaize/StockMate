/**
 * create-order: start a one-year plan payment (Razorpay Orders API).
 * Body: { plan }. The price comes from the database; the caller must be the
 * shop's owner. Returns { order_id, amount, currency, key_id }.
 * Logic: ../_shared/billingHandlers.ts (handleCreateOrder).
 *
 * Secrets (set by the owner, never in this repo):
 *   supabase secrets set RAZORPAY_KEY_ID=... RAZORPAY_KEY_SECRET=... RAZORPAY_MODE=test
 *   supabase secrets set BILLING_TEST_TENANTS=<tenant-uuid>[,<tenant-uuid>]  (test mode only)
 *
 * Also answers { action: "availability" } -> { online_payment_available }.
 */
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { handleCreateOrder } from "../_shared/billingHandlers.ts";
import { billingDeps } from "../_shared/billingDeps.ts";

const deps = billingDeps();
Deno.serve((req) => handleCreateOrder(req, deps));
