/**
 * Razorpay helpers shared by create-order, verify-payment and razorpay-webhook.
 *
 * No imports and no Deno globals, so the same file runs in the edge runtime and
 * under vitest (src/lib/razorpayBilling.test.js). Keys are always passed in by
 * the caller, which reads them from the function's environment; nothing here
 * reads, stores or logs a key.
 */

const enc = new TextEncoder();

const hex = (buf: ArrayBuffer) =>
  Array.from(new Uint8Array(buf)).map((b) => b.toString(16).padStart(2, "0")).join("");

/** HMAC-SHA256 of `message` with `secret`, lowercase hex. Web Crypto only. */
export async function hmacHex(message: string, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  return hex(await crypto.subtle.sign("HMAC", key, enc.encode(message)));
}

/** Constant time for equal-length strings; a length mismatch fails at once. */
export function safeEqual(a: string, b: string): boolean {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/**
 * Checkout signature: HMAC-SHA256(order_id + "|" + payment_id, KEY_SECRET).
 * False for any missing part; never throws.
 */
export async function checkoutSignatureOk(
  orderId: string | undefined, paymentId: string | undefined,
  signature: string | undefined, keySecret: string | undefined,
): Promise<boolean> {
  if (!orderId || !paymentId || !signature || !keySecret) return false;
  return safeEqual(await hmacHex(`${orderId}|${paymentId}`, keySecret), String(signature));
}

/** Webhook signature: HMAC-SHA256 of the RAW body with the WEBHOOK secret. */
export async function webhookSignatureOk(
  rawBody: string, signature: string | null | undefined, webhookSecret: string | undefined,
): Promise<boolean> {
  if (!webhookSecret || !signature) return false;
  return safeEqual(await hmacHex(rawBody, webhookSecret), String(signature));
}

export const basicAuth = (keyId: string, keySecret: string) => "Basic " + btoa(`${keyId}:${keySecret}`);

export const RAZORPAY_API = "https://api.razorpay.com/v1";

/**
 * Is this Razorpay payment entity a real payment of `amountPaise` for
 * `orderId`? 'captured' is money in; 'authorized' is a payment Razorpay will
 * capture (auto-capture is on by default for orders). Anything else is not.
 */
export function paymentMatchesOrder(
  payment: Record<string, unknown> | null | undefined, orderId: string, amountPaise: number,
): { ok: boolean; reason?: string } {
  if (!payment) return { ok: false, reason: "no_payment" };
  if (payment.order_id !== orderId) return { ok: false, reason: "order_mismatch" };
  if (Number(payment.amount) !== Number(amountPaise)) return { ok: false, reason: "amount_mismatch" };
  if (String(payment.currency ?? "INR") !== "INR") return { ok: false, reason: "currency_mismatch" };
  if (!["captured", "authorized"].includes(String(payment.status))) {
    return { ok: false, reason: `status_${String(payment.status)}` };
  }
  return { ok: true };
}
