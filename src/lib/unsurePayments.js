/**
 * Client payments on their way to the server, and those whose answer was lost
 * and which have not been checked yet (lib/clientPaymentCheck asks about them).
 *
 * Kept on the device, one entry per shop and client, so another tab, a reload
 * or a browser opened again next week all see it. It has no expiry: only the
 * server's answer, or signing out, ends it. Every look reads the stored entry
 * again, because another tab may have added or settled it. Holds ids, the
 * amount and the error's words; no names.
 *
 * A payment on an invoice (lib/invoicePayment) is kept here too, under its client. A
 * walk-in bill has no client: it is kept under the bill (walkInParty).
 */
import { messageOf } from './serverReach';

const PREFIX = 'sm:unsure-payment:';
const keyOf = (tenantId, clientId) => `${PREFIX}${tenantId}:${clientId}`;
// Only for what the device refused to store (storage blocked or full): this
// tab still knows it, and signing out still clears it.
const unstored = new Map();
/** What stands in for the client on a walk-in bill's payment. */
export const walkInParty = (saleId) => `bill:${saleId}`;

const listeners = new Set();
const changed = (key) => { for (const tell of [...listeners]) tell(key); };
/** Tells when this party's entry is written or settled, by this tab or another. Returns the way to stop. */
export function onPending(tenantId, party, tell) {
  const key = keyOf(tenantId, party);
  const here = (k) => { if (k === key) tell(); };
  const there = (e) => here(e.key);
  listeners.add(here);
  window.addEventListener?.('storage', there);
  return () => { listeners.delete(here); window.removeEventListener?.('storage', there); };
}

// The payment a form on this tab was last told about. Its answer can come, and
// clear the entry, while that form still shows the hold (sent from another tab,
// or from the page this one left and came back to): "Check again" must then
// still ask for THAT payment, not find nothing to ask for.
const lastSeen = new Map();
export const lastSeenPayment = (tenantId, clientId) => lastSeen.get(keyOf(tenantId, clientId)) || null;

/**
 * { id, amount, method, date, ... } of the payment still in doubt, or null.
 * `sending` (with `at`, when it was sent): no answer yet. `error`: the answer
 * was lost. `checked`: asked, and not there. `tried`: other amounts sent
 * before under the same id; the server may have taken any one of them.
 */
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

// A page that is left or loaded again: the browser gives up its open requests, which reads
// like a lost answer. The payment is still on its way, so its entry stays as it was sent.
let leaving = false;
const leaves = () => { leaving = true; };
const comesBack = () => { leaving = false; };
function watchLeaving() {   // the same listener added again counts once
  if (typeof window === 'undefined' || !window.addEventListener) return;
  window.addEventListener('pagehide', leaves);
  window.addEventListener('pageshow', comesBack);
}

export function keepPending(tenantId, clientId, payment) {
  const key = keyOf(tenantId, clientId);
  if (leaving && payment.error) {
    const now = pendingPayment(tenantId, clientId);
    if (now?.sending && now.id === payment.id) return;
  }
  const { error, ...rest } = payment;
  const kept = {
    ...rest,
    error: error && { name: error.name, message: messageOf(error), status: error.status, code: error.code },
  };
  lastSeen.set(key, kept);
  try {
    window.localStorage.setItem(key, JSON.stringify(kept));
    unstored.delete(key);
  } catch (err) {
    console.error('[payments] a payment in doubt is remembered by this tab only:', err);
    unstored.set(key, kept);
  }
  changed(key);
}

/** Every amount that went out under this entry's id, the last one first. */
export const amountsTried = (payment) => (payment ? [...new Set([payment.amount, ...(payment.tried || [])].map(Number))] : []);

/**
 * Written BEFORE a payment is sent, so another tab, or this one after a
 * reload, knows of it in the seconds before the answer. Returns the way back
 * for a refusal: nothing was saved, so the entry becomes what it was before
 * (nothing, or an earlier try that was looked for and not found, whose id is
 * still to be used). Another tab's later try is left alone.
 */
export function keepSending(tenantId, clientId, payment) {
  watchLeaving();
  const before = pendingPayment(tenantId, clientId);
  const at = Date.now();
  keepPending(tenantId, clientId, { ...payment, sending: true, at });
  return () => {
    const now = pendingPayment(tenantId, clientId);
    if (now?.id !== payment.id || now.at !== at) return;
    if (before) keepPending(tenantId, clientId, before);
    else clearPending(tenantId, clientId, payment.id);
  };
}

/** Sent so short a time ago that "not there" may only mean "not there yet". */
export const ARRIVING_MS = 30_000;
export function mayStillArrive(payment) {
  const age = Date.now() - payment?.at;
  return !!payment?.sending && age >= 0 && age < ARRIVING_MS;
}

/** That one payment is settled. Another payment's entry is not its to clear. */
export function clearPending(tenantId, clientId, paymentId) {
  const key = keyOf(tenantId, clientId);
  if (pendingPayment(tenantId, clientId)?.id !== paymentId) return;
  unstored.delete(key);
  try { window.localStorage.removeItem(key); }
  catch (err) { console.error('[payments] could not clear a payment in doubt:', err); }
  changed(key);
}

/** Signing out: nothing of this login's payments stays on the device. */
export function clearAllPending() {
  unstored.clear();
  lastSeen.clear();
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
  lastSeen.set(keyOf(tenantId, clientId), p);
  if (p.sending) {
    // 408: no answer in time, which every screen reads as "may have been saved".
    return Object.assign(new Error('A payment to this client was sent and has no answer yet.'), { status: 408 });
  }
  return Object.assign(new Error(p.error?.message || 'The server did not answer.'), {
    name: p.error?.name || 'Error', status: p.error?.status, code: p.error?.code,
  });
}
