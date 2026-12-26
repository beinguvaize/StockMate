/**
 * A supplier payment that failed: is it on the server all the same?
 *
 * A refusal is not taken on its word. Our own payment may be what stands in the
 * way: sent before without an answer, or by one request that reached the server
 * twice. The server then says that the id is taken, or that the bill owes less.
 * So the payment is looked up by its id, on its own bill.
 *
 *   got    the money found; 0 when nothing is known to be recorded
 *   error  what the screen says when got is 0
 *   used   the id stands for another payment, or for a deleted one: another try needs a new id
 *
 * again: this id was sent before. A first try without an answer is not looked up:
 * it may still be on its way, and stays "may have been recorded". Nor is one that
 * never left this computer (signed out): nothing was saved.
 */
import { mayHaveCommitted } from './serverReach';
import { isOwnKeyDuplicate } from './sameIdResend';
import { withTimeLimit } from './writeOutcome';

// "timed out" makes it unconfirmed for the screen (serverReach): it may have been recorded.
const PAYMENT_NOT_READ = 'looking the payment up timed out';
const PAYMENT_DELETED = 'it was recorded once and has been deleted since. Open the bill and record it there.';
const PAYMENT_ID_TAKEN = 'the server has another payment under the same number. Open the bill and record it there.';

// lib/supabase stops a request without a sign-in before it leaves: no status, no code, these words.
// A 401 or a "too busy" from the server is not this: it may answer the second arrival of a payment
// whose first arrival was recorded, so it is looked up like any refusal.
const notSent = (error) => error?.status == null && !error?.code && /^Your session has expired\b/.test(error?.message || '');

export async function lookUpFailedPayment(error, { client, id, purchaseId, again = false }) {
  if (!again && (mayHaveCommitted(error) || notSent(error))) return { got: 0, error, used: false };
  let row;
  try {
    const res = await withTimeLimit(client.from('supplier_payments').select('id, amount, purchase_id, deleted_at').eq('id', id).maybeSingle());
    if (res.error) throw res.error;
    row = res.data;
  } catch (readError) {
    console.error('[supplier payment] could not be looked up:', readError);
    // not read: a refusal proves nothing then, whatever its words are
    return { got: 0, error: mayHaveCommitted(error) ? error : new Error(PAYMENT_NOT_READ), used: false };
  }
  const ours = !!row && row.purchase_id === purchaseId;
  const got = (ours && !row.deleted_at && Number(row.amount)) || 0;
  if (got) return { got, error: null, used: false };
  const taken = isOwnKeyDuplicate(error, 'supplier_payments');
  const words = ours && row.deleted_at ? PAYMENT_DELETED : PAYMENT_ID_TAKEN;
  return { got: 0, error: taken ? new Error(words) : error, used: taken || !!row };
}
