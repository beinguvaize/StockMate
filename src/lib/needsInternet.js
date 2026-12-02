/**
 * "Needs internet": the words and the rule for a figure that is only right
 * with the internet (approved mockup web-redesign/offline-message.html, boards
 * A to E). Pure, so the rule and the wording are tested without a screen.
 *
 * A read of such a figure ends in one of four ways:
 *
 *   ok       it came back: show the figure.
 *   loading  still reading, the first time.
 *   getting  reading again after a miss: the internet came back, or Try
 *            again was pressed. "Getting the latest" (board E, step 2).
 *   offline  no internet: say so calmly, grey, no figure, no zero (A, B, C).
 *   failed   the internet is on but the answer did not come (D). Keeps the
 *            real reason for the "Details" line, and offers Try again.
 *
 * Never a figure in place of the state, never ₹0 or 0%: a missing figure that
 * reads as a real one is the thing this replaces.
 */

/** Ceiling on a read of a figure that needs the internet (hookAdapter.readFromServer). */
export const ONLINE_READ_TIMEOUT_MS = 15000;

/** The Details line for a read that took too long, as drawn on board D. */
export const TIMEOUT_REASON = 'no answer after 15 seconds';

/** An error raised because there is no connection at all. */
export function offlineError() {
  const e = new Error('No internet connection. This needs the internet; it is not kept on this computer.');
  e.offline = true;
  return e;
}

/** An error raised when the server did not answer in time. */
export function timeoutError() {
  const e = new Error(TIMEOUT_REASON);
  e.timeout = true;
  return e;
}

export const isTimeout = (err) => !!err && (err.timeout === true || /timed out|no answer after/i.test(String(err.message || err)));

/** The reason for the Details line: the server's own words, or the timeout. */
export function reasonOf(err) {
  if (!err) return '';
  if (isTimeout(err)) return TIMEOUT_REASON;
  const msg = err.message || err.details || err.hint || (typeof err === 'string' ? err : '');
  return String(msg || err).trim();
}

/**
 * Which of the four a read is in.
 * @param {{ error?: any, loading?: boolean, online?: boolean }} r
 *   online: this computer's connection as the app knows it right now.
 */
export function readState({ error = null, loading = false, online = true } = {}) {
  if (error) {
    // Reading again after a miss (the internet came back, or Try again).
    if (loading) return 'getting';
    return error.offline || online === false ? 'offline' : 'failed';
  }
  return loading ? 'loading' : 'ok';
}

/** True when the figure must not be shown: the read is offline or failed. */
export const unavailable = (state) => state === 'offline' || state === 'failed';

/**
 * The words, exactly as the approved boards have them. Keys are the places
 * that show the state. The failed sentence for a read that was refused (not a
 * timeout) is not drawn on the boards; it keeps the drawn one's shape.
 */
export const WORDS = {
  chip: { offline: 'Needs internet', failed: 'Did not load', getting: 'Getting the latest', retry: 'Try again' },
  wait: 'Waiting for internet',
  stillWorks: 'Sales, stock and bills still work without internet.',
  details: 'Details:',
  accounts: {
    offlineTitle: 'Connect to the internet to see your accounts',
    offlineText: 'Cash and bank balances and their entries are not kept on this computer. They show here again as soon as you are online.',
    failedTitle: 'Accounts did not load',
    failedTextTimeout: 'Your internet is on, but bookledger took too long to answer. Nothing was changed. Try again in a moment.',
    failedText: 'Your internet is on, but bookledger could not read your accounts. Nothing was changed. Try again in a moment.',
    transferHeld: 'Needs internet: a transfer starts from the balances',
  },
  cash: { sub: 'Connect to see cash and bank', label: 'cash balance updated' },
  turnover: { sub: 'Connect to see how fast stock moves', label: 'stock turnover updated' },
  pay: {
    lastPay: 'Connect to the internet to see the last payment.',
    stillToPay: 'Connect to the internet to see what is owed.',
    yearSoFar: 'Connect to the internet to see pay for this year.',
    attendance: 'Connect to the internet to see days present.',
    held: 'Needs internet: this starts from pay figures that are not on this computer',
    historyTitle: 'Connect to the internet to see past pay runs',
    historyText: 'Pay runs are not kept on this computer. They show here again as soon as you are online.',
    historyFailedTitle: 'Pay history did not load',
    historyFailedText: 'Your internet is on, but bookledger could not read past pay runs. Nothing was changed. Try again in a moment.',
    label: 'pay figures updated',
  },
};

/** The failed sentence for the Accounts page: drawn wording for a timeout, its sibling otherwise. */
export const accountsFailedText = (err) => (isTimeout(err) ? WORDS.accounts.failedTextTimeout : WORDS.accounts.failedText);

/** How long the "just filled in" highlight and the top-bar note stay (board E). */
export const REFILL_MS = 2000;
export const NOTE_MS = 3000;
