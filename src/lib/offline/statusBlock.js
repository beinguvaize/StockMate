/**
 * The shop's subscription was stopped while the desktop is online.
 * ==========================================================================
 *
 * Sign-in already refuses a SUSPENDED / CANCELLED / EXPIRED shop
 * ("Account suspended. Contact support to reactivate."). A desktop that was
 * already signed in never met that check again: each online refresh read the
 * status and only saved it. Now the refresh acts on it with the same outcome,
 * but never in the middle of a bill:
 *
 *   1. wait until it is safe: not on a billing screen (Sales, Van sale) and
 *      no dialog open (a payment, a checkout step);
 *   2. send what is waiting (bills rung up offline reach the server first;
 *      the server does not check shop status, so they go through);
 *   3. sign out. Nothing is deleted: anything that could not be sent stays
 *      on this computer, kept for this shop (outbox), and goes when the shop
 *      is reactivated and signs in again;
 *   4. the sign-in screen shows the same words as a refused sign-in.
 *
 * Desktop only (it rides on the offline bootstrap refresh).
 */

/** Statuses that stop a shop. The one list (authGuard isSubscriptionActive and the sign-in check use it). */
export const BLOCKED_STATUSES = Object.freeze(['SUSPENDED', 'CANCELLED', 'EXPIRED']);

/** The stopping status in capitals, or null. */
export function blockedStatus(status) {
  const s = String(status || '').trim().toUpperCase();
  return BLOCKED_STATUSES.includes(s) ? s : null;
}

/** The sign-in screen's words for a stopped shop (the same as a refused sign-in). */
export const blockedMessage = (status) => `Account ${String(status).toLowerCase()}. Contact support to reactivate.`;

/** Billing screens: a cart may be open there. */
const BILLING = [/\/sales\/?$/, /\/vehicles\/van-sale\/?$/];

/**
 * True when signing out now cannot cut into a bill: not on a billing screen
 * and no dialog open.
 */
export function safeToSignOutNow({ path = '', modalOpen = false } = {}) {
  if (modalOpen) return false;
  return !BILLING.some((re) => re.test(String(path).split('?')[0]));
}

const REASON_KEY = 'bl_signout_reason';

/** Leave the reason for the sign-in screen (one read). */
export function leaveSignOutReason(message, store = globalThis.sessionStorage) {
  try { store?.setItem(REASON_KEY, message); } catch { /* storage unavailable */ }
}

/** The reason left by a forced sign-out ('' when none). Reads only. */
export function peekSignOutReason(store = globalThis.sessionStorage) {
  try { return store?.getItem(REASON_KEY) || ''; } catch { return ''; }
}

/** Forget the reason (once the sign-in screen has shown it). */
export function clearSignOutReason(store = globalThis.sessionStorage) {
  try { store?.removeItem(REASON_KEY); } catch { /* storage unavailable */ }
}

/** The reason left by a forced sign-out, removed as it is read. */
export function takeSignOutReason(store = globalThis.sessionStorage) {
  const m = peekSignOutReason(store);
  if (m) clearSignOutReason(store);
  return m;
}

/**
 * Run the sign-out once it is safe. `env` supplies the world (so it can be
 * tested): where the user is, whether a dialog is open, how to send the
 * outbox, how to sign out. Answers 'waiting' or 'signed-out'.
 */
export async function actOnBlockedStatus(status, env) {
  if (!safeToSignOutNow({ path: env.path(), modalOpen: env.modalOpen() })) return 'waiting';
  try {
    await env.sendWaiting();
  } catch (err) {
    // Not sent now: kept on this computer, nothing is lost.
    console.warn('[statusBlock] could not send waiting changes before signing out (kept on this computer):', err);
  }
  env.leaveReason(blockedMessage(status));
  await env.signOut();
  return 'signed-out';
}
