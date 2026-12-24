/**
 * Client payments whose answer was lost and which have not been checked yet
 * (lib/clientPaymentCheck asks the server about them).
 *
 * Kept on the device, one entry per shop and client, so another tab, a reload
 * or a browser opened again next week all see it. It has no expiry: only the
 * server's answer, or signing out, ends it. Every look reads the stored entry
 * again, because another tab may have added or settled it. Holds ids, the
 * amount and the error's words; no names.
 */
import { messageOf } from './serverReach';

const PREFIX = 'sm:unsure-payment:';
const keyOf = (tenantId, clientId) => `${PREFIX}${tenantId}:${clientId}`;
// Only for what the device refused to store (storage blocked or full): this
// tab still knows it, and signing out still clears it.
const unstored = new Map();

/** { id, amount, method, date, error, checked } of the payment still in doubt, or null. */
export function pendingPayment(tenantId, clientId) {
  const key = keyOf(tenantId, clientId);
  if (unstored.has(key)) return unstored.get(key);
  try {
    const raw = window.localStorage.getItem(key);
    return raw ? JSON.parse(raw) : null;
  } catch (err) {
    console.error('[payments] could not read whether a payment is in doubt:', err);
    return null;
  }
}

export function keepPending(tenantId, clientId, payment) {
  const key = keyOf(tenantId, clientId);
  const { error, ...rest } = payment;
  const kept = {
    ...rest,
    error: error && { name: error.name, message: messageOf(error), status: error.status, code: error.code },
  };
  try {
    window.localStorage.setItem(key, JSON.stringify(kept));
    unstored.delete(key);
  } catch (err) {
    console.error('[payments] a payment in doubt is remembered by this tab only:', err);
    unstored.set(key, kept);
  }
}

export function clearPending(tenantId, clientId) {
  const key = keyOf(tenantId, clientId);
  unstored.delete(key);
  try { window.localStorage.removeItem(key); }
  catch (err) { console.error('[payments] could not clear a payment in doubt:', err); }
}

/** Signing out: nothing of this login's payments stays on the device. */
export function clearAllPending() {
  unstored.clear();
  try {
    const store = window.localStorage;
    const keys = Array.from({ length: store.length }, (_, i) => store.key(i));
    for (const key of keys) if (key?.startsWith(PREFIX)) store.removeItem(key);
  } catch (err) { console.error('[payments] could not clear the payments in doubt:', err); }
}

/** The error to show while a payment to this client is in doubt and not yet checked; else null. */
export function unsurePayment(tenantId, clientId) {
  const p = clientId == null ? null : pendingPayment(tenantId, clientId);
  if (!p || p.checked) return null;
  return Object.assign(new Error(p.error?.message || 'The server did not answer.'), {
    name: p.error?.name || 'Error', status: p.error?.status, code: p.error?.code,
  });
}
