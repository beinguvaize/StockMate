/**
 * Razorpay webhook → tenants.plan
 * ===========================================================================
 * The logic now lives in ../_shared/billingHandlers.ts (handleWebhook), so it
 * can be tested without a network. What it guarantees is unchanged:
 *
 *  1. The signature is verified over the RAW body. Parsing first and
 *     re-serialising produces a different byte string and the HMAC will not
 *     match.
 *  2. The comparison is constant-time.
 *  3. The signing key is the WEBHOOK SECRET from the dashboard, not the API
 *     key secret. A missing secret fails closed (500).
 *  4. Idempotency lives in the database, keyed on Razorpay's event id.
 *
 * Events handled:
 *  - subscription.*            → apply_subscription_event (as before)
 *  - payment.captured, order.paid for one of our one-year orders
 *                              → grant_paid_plan (20270172), the same function
 *                                verify-payment uses; whichever is second is a
 *                                no-op.
 *
 *   supabase secrets set RAZORPAY_WEBHOOK_SECRET=...
 * Deploy with --no-verify-jwt: Razorpay sends no Supabase JWT.
 */
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { handleWebhook } from "../_shared/billingHandlers.ts";
import { billingDeps } from "../_shared/billingDeps.ts";

const deps = billingDeps();
Deno.serve((req) => handleWebhook(req, deps));
