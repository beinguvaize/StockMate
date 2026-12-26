/**
 * A supplier payment that failed: is it on the server all the same?
 *
 * A refusal is not taken on its word. Our own payment may be what stands in the
 * way: sent before without an answer, or by one request that reached the server
 * twice. The server then says that the id is taken, or that the bill owes less.
 * So the payment is looked up by its id.
 *
 *   got    the money found under this id; 0 when nothing is known to be recorded
 *   error  what the screen says when got is 0
 *   taken  the id is used up: another try needs a new one
 *
 * again: this id was sent before. A first try without an answer is not looked up:
 * it may still be on its way, and stays "may have been recorded".
 */
import { mayHaveCommitted } from './serverReach';
import { isOwnKeyDuplicate } from './sameIdResend';
import { withTimeLimit } from './writeOutcome';

// "timed out" makes it unconfirmed for the screen (serverReach): it may have been recorded.
const PAYMENT_NOT_READ = 'looking the payment up timed out';
const PAYMENT_ID_TAKEN = 'it was recorded once and has been deleted since. Open the bill and record it there.';

export async function lookUpFailedPayment(error, { client, id, again = false }) {
  if (!again && mayHaveCommitted(error)) return { got: 0, error, taken: false };
  const taken = isOwnKeyDuplicate(error, 'supplier_payments');
  const got = await paymentThere(client, id);
  if (got === null) {
    return { got: 0, error: (again || taken) && !mayHaveCommitted(error) ? new Error(PAYMENT_NOT_READ) : error, taken: false };
  }
  if (!got) return { got: 0, error: taken ? new Error(PAYMENT_ID_TAKEN) : error, taken };
  return { got, error: null, taken: false };
}

/** The money of this payment on the server: 0 when it is not there or was deleted, null when it could not be read. */
async function paymentThere(client, id) {
  try {
    const { data, error } = await withTimeLimit(client.from('supplier_payments').select('id, amount, deleted_at').eq('id', id).maybeSingle());
    return error ? null : (data && !data.deleted_at && Number(data.amount)) || 0;
  } catch { return null; }
}
