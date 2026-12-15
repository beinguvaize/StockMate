/**
 * Dispatch and return on a Delivery bill (Sales history). Pure, except
 * runDispatch, which calls what it is given.
 *
 * The server decides (dispatch_sale 20270192, process_sales_return 20270193):
 *   - a voided bill is refused by dispatch_sale (HINT BILL_IS_VOIDED);
 *   - a bill still PENDING_DISPATCH is refused by process_sales_return
 *     (HINT RETURN_BEFORE_DISPATCH): nothing left the shelf, so there is
 *     nothing to take back. The bill is edited instead, or dispatched first.
 * These rules only keep the screen from offering what the server refuses.
 *
 * A bill still in this device's outbox is never PENDING_DISPATCH here: the
 * server sets fulfillment_status, the local copy never has it, so Dispatch
 * cannot be pressed for it and needs no waiting (lib/returnWaitsForBill).
 */
import { classifyWriteFailure } from '../../../lib/writeOutcome';

const VOID_STATUSES = new Set(['VOIDED', 'FAILED', 'CANCELLED']);

/** Voided (or deleted): the same test dispatch_sale makes, plus the list's status words. */
export function isBillVoided(sale) {
  if (!sale) return false;
  if (sale.voided_at || sale.deleted_at) return true;
  return VOID_STATUSES.has(String(sale.paymentStatus ?? sale.status ?? '').toUpperCase());
}

export const isPendingDispatch = (sale) => sale?.fulfillment_status === 'PENDING_DISPATCH';

/** "Mark as dispatched" is offered: waiting for dispatch, and not voided. */
export const canDispatch = (sale) => isPendingDispatch(sale) && !isBillVoided(sale);

export const RETURN_BEFORE_DISPATCH_WHY = 'Not dispatched yet. Dispatch it first, then a return can be made.';

/**
 * Why Return items is not offered on this bill, or '' when nothing holds it.
 * Only the not-yet-dispatched case: a voided bill cannot be dispatched
 * either, so this line would point at a step that does not exist.
 */
export const returnHeldReason = (sale) =>
  (isPendingDispatch(sale) && !isBillVoided(sale) ? RETURN_BEFORE_DISPATCH_WHY : '');

export const DISPATCH_UNCONFIRMED =
  "Couldn't confirm this dispatch. The connection dropped before the server answered, so it may have gone through. "
  + 'Sales history is being read again: check the bill before pressing Mark as dispatched again.';

/**
 * The words for a failed dispatch. A refusal is the server's own sentence; a
 * dropped connection never says "Not dispatched" (it may have committed).
 */
export function dispatchFailureMessage(error) {
  const f = classifyWriteFailure(error, { noun: 'dispatch' });
  if (f.maySaved) return `${DISPATCH_UNCONFIRMED} (${f.detail})`;
  return `Not dispatched. ${f.detail}`;
}

/**
 * Press "Mark as dispatched": send it, and on failure log the real error,
 * say why, and after a dropped connection read the list again so the screen
 * shows what the server holds.
 *   deps: { dispatchSale, notify(message, type, ms), reread() }
 * Returns the dispatch result ({ success } or { error }).
 */
export async function runDispatch(saleId, { dispatchSale, notify, reread }) {
  let res;
  try { res = await dispatchSale(saleId); } catch (e) { res = { error: e }; }
  if (!res?.error) return res;
  console.error('[sales] dispatch_sale failed', res.error);
  notify(dispatchFailureMessage(res.error), 'error', 10000);
  if (classifyWriteFailure(res.error).maySaved && reread) {
    try { await reread(); } catch (e) { console.error('[sales] re-read after dispatch failed', e); }
  }
  return res;
}
