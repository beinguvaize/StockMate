/**
 * Money and stock-quantity actions wait while a figure on screen is a saved copy.
 *
 * Recording, editing or deleting a payment, and adjusting or moving stock, are
 * decided by the person looking at a number on screen. While that number is a
 * saved copy the server has not confirmed -- or the confirmation failed --
 * the action is held. The server stays the authority on every balance: this
 * computes nothing, it only refuses to act on an unconfirmed copy.
 *
 * New sales, purchase bills and expenses are NOT held: they do not start from
 * a figure on screen, and the server prices and posts them itself.
 *
 *   const gate = holdGate(peopleFreshness, salesFreshness);
 *   <HeldButton held={gate.held} reason={gate.reason}>Record payment</HeldButton>
 *   if (gate.held) return { success: false, error: gate.error };   // in a hook
 */
export const HOLD_UPDATING = 'Waits for the latest figures from the server, so it goes against the right balance.';
export const HOLD_FAILED = 'Waits for the latest figures. Could not get them from the server; use Try again at the top of the page.';

export function holdGate(...freshnesses) {
  const fs = freshnesses.filter(Boolean);
  const held = fs.some((f) => f.savedCopy);
  const failed = fs.some((f) => f.savedCopy && f.error && !f.updating);
  const reason = held ? (failed ? HOLD_FAILED : HOLD_UPDATING) : '';
  return { held, failed, reason, error: held ? Object.assign(new Error(reason), { held: true }) : null };
}

/**
 * The lists a client payment (record, edit, delete) starts from: the client's
 * balance (clients) and the bills the server allocates against (sales,
 * invoices). Staff and user lists never touch a payment, so a failed re-check
 * of those no longer holds it. Sales returns are left out too: the Edit and
 * Delete payment dialogs show the receipt and clients.outstanding_balance
 * only, never a return, and the server works the allocation out itself.
 * `salesKey` is useSales's own key for its sales list (sales:lean / sales:nested).
 */
export const CLIENT_PAYMENT_PEOPLE_KEYS = Object.freeze(['clients']);
export const clientPaymentSalesKeys = (salesKey) => [salesKey, 'clients', 'invoices'];

/** For hooks: a refusal in the { success, error } shape most writes return. */
export const heldResult = (gate) => ({ success: false, error: gate.error, data: null, held: true });

/** Defaults for a screen whose hook reports nothing (tests, desktop paths). */
export const NO_HOLD = Object.freeze({ held: false, failed: false, reason: '', error: null });
export const NO_FRESHNESS = Object.freeze({ savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} });
