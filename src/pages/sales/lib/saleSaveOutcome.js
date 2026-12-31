/**
 * What the till says when Complete sale did not go through cleanly.
 * ==========================================================================
 *
 * Two failures need their own words, because the generic "Checkout failed"
 * claims too little in one case and too much in the other:
 *
 *   NOT SAVED      The bill could not be stored on this computer and there is
 *                  no internet, so nothing left the machine. Certain.
 *
 *   UNCONFIRMED    The bill went to the server and the connection dropped
 *                  before it answered (and it could not be kept on this
 *                  computer either). The server MAY have recorded it, so the
 *                  screen must not say "Not saved" (project rule, see
 *                  lib/writeOutcome.js).
 *
 * In both cases the cart stays on screen and no receipt prints: the cashier
 * re-enters nothing and the customer is not handed a bill for a sale that may
 * not exist.
 */

import { refusalSentence } from './posSaveFailure';

export const SALE_NOT_SAVED_OFFLINE =
  'Bill NOT saved. This computer could not store it and there is no internet connection. '
  + 'Nothing was printed. The bill is still on screen: connect to the internet and press Complete again.';

export const SALE_UNCONFIRMED =
  "Couldn't confirm this sale. The connection dropped before the server answered, so it may have been saved. "
  + 'Nothing was printed. The bill is still on screen: check Sales history before pressing Complete again.';

/**
 * The message for a failed placeSale / editSale result, or null when the
 * result is not one of these two cases (the caller's own wording applies).
 */
export function saleFailureMessage(result) {
  if (!result?.error) return null;
  if (result.notSaved || result.error?.code === 'LOCAL_WRITE_FAILED') return SALE_NOT_SAVED_OFFLINE;
  if (result.unconfirmed) return SALE_UNCONFIRMED;
  return null;
}

export const EDIT_UNCONFIRMED =
  "Couldn't confirm this edit. The connection dropped before the server answered, so it may have been saved. "
  + 'Check the bill in Sales history before editing it again.';

/**
 * The message for a failed editSale result, or null when it did not fail.
 * A dropped connection may have committed the edit, so it never says "Not
 * saved"; a server refusal is shown in the server's own words.
 */
export function editFailureMessage(result) {
  if (!result?.error) return null;
  const reason = String(result.error?.message || result.error || '').trim();
  if (result.unconfirmed) return reason ? `${EDIT_UNCONFIRMED} (${reason})` : EDIT_UNCONFIRMED;
  // The bill is still being uploaded (lib/returnWaitsForBill): its words alone.
  if (result.error?.code === 'BILL_NOT_UPLOADED') return reason;
  // A shop rule's refusal (e.g. PAID_BELOW_COLLECTED): its sentence, no marker.
  return 'Update failed: ' + refusalSentence(reason);
}

/**
 * The toast for a failed edit, or null when the payment step's error card
 * already says it (posSaveFailure gives a card for every failed result, a
 * shop rule's refusal included). Showing both said it twice, the toast in
 * the server's words. Only a failure with no card gets a toast.
 */
export function editToastMessage(result, cardFor) {
  if (!result?.error) return null;
  if (typeof cardFor === 'function' && cardFor(result)) return null;
  return editFailureMessage(result);
}

/**
 * Which id to send for this attempt.
 *
 * After an UNCONFIRMED attempt the next press of Complete, for the SAME bill,
 * reuses the same sale id. process_sale treats an id it already holds as a
 * replay, so if the first attempt did commit, the second one is a no-op
 * instead of a second sale. Any change to the bill gets a fresh id: a
 * different sale must never travel under an id the server may already hold.
 *
 * @param {{id: string, sig: string} | null} pending  kept from the last unconfirmed attempt
 * @param {string} sig    signature of the bill being sent now
 * @param {() => string} fresh  id maker
 */
export function saleIdForAttempt(pending, sig, fresh) {
  if (pending && pending.id && pending.sig === sig) return pending.id;
  return fresh();
}

/** Signature of a bill for saleIdForAttempt: everything except its id. */
export function saleSignature(saleData) {
  const { id: _id, ...rest } = saleData || {};
  try { return JSON.stringify(rest); } catch { return String(Math.random()); }
}
