/**
 * A client payment whose answer was lost: did it save?
 *
 * The one place every payment screen (Collect Payments, the client's page, the
 * Clients list, the till's older-dues prompt, New document) asks. Two locks
 * against taking the money twice:
 *
 *   1. The payment keeps its id until its fate is known, so sending it again
 *      is recognised by settle_client_payment (duplicate: true, no second
 *      receipt).
 *   2. The screen takes no second payment until the server has been ASKED. A
 *      list read is not that: in an offline-first shop it answers at once from
 *      the device's copy and only logs a failed read.
 */
import { withTimeLimit } from './writeOutcome';
import { money } from './clientView';
import { pendingPayment, lastSeenPayment, keepPending, clearPending, mayStillArrive, unsurePayment } from './unsurePayments';

export { pendingPayment, keepPending, clearPending, unsurePayment };

/**
 * Ask the server, and wait for its answer: the payment by its id, then the
 * client's row (in that order, so a payment found is in the balance read).
 *
 *   { state: 'found',   amount, balance, row }   it saved: nothing left to do
 *   { state: 'deleted', amount, balance, row }   it saved, and was deleted since
 *   { state: 'missing', balance, row }           not there: may be tried again,
 *                                                with the same id
 *   { state: 'failed',  error }                  not known: the block stays
 */
export async function checkPayment(client, tenantId, clientId, again = null) {
  const pending = again || pendingPayment(tenantId, clientId) || lastSeenPayment(tenantId, clientId);
  try {
    const read = async (table, columns, id) => {
      const { data, error } = await client.from(table).select(columns).eq('tenant_id', tenantId).in('id', [id]);
      if (error) throw error;
      if (!Array.isArray(data)) throw new Error('The server did not answer.');
      return data[0] || null;
    };
    const [paid, row] = await withTimeLimit((async () => [
      pending && await read('client_payments', 'id, amount, deleted_at', pending.id),
      await read('clients', '*', clientId),
    ])());
    const balance = row ? Number(row.outstanding_balance) || 0 : null;
    if (paid) {
      clearPending(tenantId, clientId, paid.id);
      return { state: paid.deleted_at ? 'deleted' : 'found', amount: Number(paid.amount), balance, row };
    }
    if (pending) {
      const now = pendingPayment(tenantId, clientId);
      // Its own tab had the answer while this one was asking: look once more.
      if (!now && !again) return checkPayment(client, tenantId, clientId, pending);
      if (mayStillArrive(now)) throw new Error('It may still be on its way. Check again in a moment.');
      if (now?.id === pending.id) keepPending(tenantId, clientId, { ...now, sending: false, checked: true });
    }
    return { state: 'missing', balance, row };
  } catch (error) {
    console.error('[payments] could not check whether the payment saved:', error);
    return { state: 'failed', error };
  }
}

/** What the check found, in words. */
export function checkedText(result, cur = '₹') {
  const now = result.balance == null ? '' : ` Balance now ${money(result.balance, cur)}.`;
  if (result.state === 'found') return `Payment found: ${money(result.amount, cur)} was saved.${now}`;
  if (result.state === 'deleted') return `The payment of ${money(result.amount, cur)} was saved and has been deleted since.${now}`;
  return `No payment found, so it was not saved.${now} You can try again.`;
}
