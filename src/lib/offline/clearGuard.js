/**
 * The guard in front of "Clear Local Data & Re-download".
 * ==========================================================================
 *
 * Clearing wipes the outbox. Anything in it -- a bill rung up offline, a
 * payment, an expense -- exists nowhere else yet: the server has never seen
 * it. It used to be wiped after one OK on a generic confirm.
 *
 * Now:
 *   - nothing waiting         -> the old confirm, then clear.
 *   - anything waiting        -> says how many bills (and other changes) would
 *                                be lost, and clears only after the person
 *                                types DELETE.
 *   - outbox cannot be read   -> refuses. "Could not look" is not "nothing
 *                                to lose".
 *
 * The Electron menu item (electron/main.cjs, Troubleshoot > Clear Local Data)
 * sends 'reset-cache' to App.jsx TroubleshootListener, which runs this. There
 * is no other caller.
 */

export const CLEAR_CONFIRM_WORD = 'DELETE';

const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;

/**
 * Decide what Clear Local Data may do, from outboxSummary() (or null when the
 * outbox could not be read).
 *
 * @returns {{ kind: 'refuse'|'confirm'|'typed', message: string }}
 */
export function clearLocalDataPlan(summary) {
  if (!summary || typeof summary.total !== 'number') {
    return {
      kind: 'refuse',
      message: 'Not cleared. This computer could not check whether it holds bills that have not been sent yet, '
        + 'so nothing was deleted. Open Sync Diagnostics, or try again.',
    };
  }
  if (summary.total === 0) {
    return {
      kind: 'confirm',
      message: 'Clear local data and re-download everything from the cloud?\n\n'
        + 'Everything on this computer has been sent. Use this only if the app shows wrong or stale numbers.',
    };
  }
  const bills = summary.bills || 0;
  const other = summary.total - bills;
  const parts = [];
  if (bills) parts.push(plural(bills, 'bill', 'bills'));
  if (other) parts.push(plural(other, 'other change', 'other changes'));
  const failedNote = summary.failed
    ? ` ${plural(summary.failed, 'of them has', 'of them have')} already been refused by the server; see Sync Diagnostics.`
    : '';
  return {
    kind: 'typed',
    message: `${parts.join(' and ')} on this computer ${summary.total === 1 ? 'has' : 'have'} not been sent yet. `
      + `Clearing deletes ${summary.total === 1 ? 'it' : 'them'} for good.${failedNote} `
      + `Connect and press Sync Now first, or use Export JSON in Sync Diagnostics. `
      + `To clear anyway, type ${CLEAR_CONFIRM_WORD}.`,
  };
}

export const typedConfirmationOk = (input) => String(input || '').trim() === CLEAR_CONFIRM_WORD;

/**
 * Run the clear, re-checking the outbox at the moment of clearing.
 *
 * @param {object} deps
 * @param {() => Promise<object>} deps.readSummary   outboxSummary (throws when unreadable)
 * @param {(msg: string) => boolean} deps.confirmEmpty  confirm() for the empty case
 * @param {string} [deps.typed]   what the person typed, for the non-empty case
 * @param {() => Promise<void>} deps.clear   clearOps + clearAll
 * @returns {Promise<{ cleared: boolean, plan: object }>}
 */
export async function guardedClearLocalData({ readSummary, confirmEmpty, typed, clear }) {
  let summary = null;
  try {
    summary = await readSummary();
  } catch (err) {
    console.error('[clearGuard] could not read the outbox; refusing to clear:', err);
  }
  const plan = clearLocalDataPlan(summary);
  if (plan.kind === 'refuse') return { cleared: false, plan };
  if (plan.kind === 'confirm' && !confirmEmpty(plan.message)) return { cleared: false, plan };
  if (plan.kind === 'typed' && !typedConfirmationOk(typed)) return { cleared: false, plan };
  await clear();
  return { cleared: true, plan };
}
