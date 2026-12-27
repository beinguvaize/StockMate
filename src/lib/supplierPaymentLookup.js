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
import { isServerUnreachable, mayHaveCommitted, messageOf } from './serverReach';
import { isOwnKeyDuplicate } from './sameIdResend';
import { withTimeLimit } from './writeOutcome';
import { paymentRoot } from './bills';

/** The look-up failed, and in what way. The status makes it unconfirmed for the screen (serverReach): the payment may be recorded. */
export const notLookedUp = (why) => {
  const words = messageOf(why);
  const how = /timed? ?out/i.test(words) ? 'looking the payment up took too long'
    : isServerUnreachable(why) ? 'the server could not be reached to look the payment up'
      : `the payment could not be looked up${words ? `: ${words}` : ''}`;
  return Object.assign(new Error(how), { status: 503 });
};
const PAYMENT_DELETED = 'it was recorded once and has been deleted since. Open the bill and record it there.';
const PAYMENT_ID_TAKEN = 'the server has another payment under the same number. Open the bill and record it there.';

// lib/supabase stops a request without a sign-in before it leaves: no status, no code, these words.
// A 401 or a "too busy" from the server is not this: it may answer the second arrival of a payment
// whose first arrival was recorded, so it is looked up like any refusal.
export const notSent = (error) => error?.status == null && !error?.code && /^Your session has expired\b/.test(error?.message || '');

export async function lookUpFailedPayment(error, { client, id, purchaseId, again = false }) {
  if (!again && (mayHaveCommitted(error) || notSent(error))) return { got: 0, error, used: false };
  let why;
  const there = await paymentThere(client, id, purchaseId, (readError) => { why = readError; });
  // not read: a refusal proves nothing then, whatever its words are
  if (!there) return { got: 0, error: mayHaveCommitted(error) ? error : notLookedUp(why), used: false };
  if (there.amount) return { got: there.amount, error: null, used: false };
  const taken = isOwnKeyDuplicate(error, 'supplier_payments');
  return { got: 0, error: taken ? new Error(there.deleted ? PAYMENT_DELETED : PAYMENT_ID_TAKEN) : error, used: taken || there.used };
}

/**
 * This payment on the server, looked up by its id. null: it could not be read, and onFail is told why.
 *   amount   its money; 0 when it is not there, was deleted, or is a payment of another bill
 *   deleted  it was on this bill and has been deleted since
 *   used     the id stands for a payment that does not count here
 */
export async function paymentThere(client, id, purchaseId, onFail) {
  try {
    const { data, error } = await withTimeLimit(client.from('supplier_payments').select('id, amount, purchase_id, deleted_at').eq('id', id).maybeSingle());
    if (error) throw error;
    const ours = !!data && data.purchase_id === purchaseId;
    const amount = (ours && !data.deleted_at && Number(data.amount)) || 0;
    return { amount, deleted: ours && !!data.deleted_at, used: !!data && !amount };
  } catch (readError) {
    console.error('[supplier payment] could not be looked up:', readError);
    onFail?.(readError);
    return null;
  }
}

/**
 * A payment to the whole supplier, looked up by its id. The server spreads it over the bills
 * as <id>, <id>-1, ..., and a used advance lives on as <id>-APP1. null: it could not be read.
 * Else 'there', 'deleted' (all of it, or changed since: an edit books it under a new id) or 'missing'.
 */
export async function wholePaymentThere(client, id, onFail) {
  try {
    const { data, error } = await withTimeLimit(client.from('supplier_payments').select('id, deleted_at').like('id', `${id}%`));
    if (error) throw error;
    const rows = (data || []).filter((r) => paymentRoot(r.id) === id);
    if (!rows.length) return 'missing';
    return rows.some((r) => !r.deleted_at) ? 'there' : 'deleted';
  } catch (readError) {
    console.error('[supplier payment] could not be looked up:', readError);
    onFail?.(readError);
    return null;
  }
}
