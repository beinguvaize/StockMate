/**
 * verify-payment: confirm a Razorpay Checkout payment and grant the plan.
 * Body: { razorpay_order_id, razorpay_payment_id, razorpay_signature }.
 * Checks the HMAC signature, that the order is the caller's shop's, and
 * Razorpay's own record of the payment, then calls grant_paid_plan()
 * (idempotent on the payment id). Logic: ../_shared/billingHandlers.ts.
 */
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { handleVerifyPayment } from "../_shared/billingHandlers.ts";
import { billingDeps } from "../_shared/billingDeps.ts";

const deps = billingDeps();
Deno.serve((req) => handleVerifyPayment(req, deps));
