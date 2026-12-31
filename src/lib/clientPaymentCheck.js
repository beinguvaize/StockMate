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
 *
 * And a way out: when the server cannot be asked, the person may go on after a
 * question (goOn). Lock 1 stays: the next payment goes under the same id.
 */
import { withTimeLimit } from './writeOutcome';
import { money } from './clientView';
import { isElectron } from './offline/mode';
import { wayText } from './paidWay';
import { pendingPayment, lastSeenPayment, keepPending, clearPending, mayStillArrive, unsurePayment, amountsTried } from './unsurePayments';

export { pendingPayment, keepPending, clearPending, unsurePayment, amountsTried };

/** After the server only repeated an earlier payment: what to do when this was another one. */
export const RECORD_AGAIN = 'If this was a second payment, record it again now.';
/** What the server has of that earlier payment (lib/paidWay), said last; '' when it is not known. */
export const bookedText = (way) => (way?.method ? ` The earlier one was booked by ${wayText(way)}.` : '');
/** was: its amount, or { amount, method, date }. */
export const repeatText = (was, cur = '₹') => `The earlier payment of ${money(was?.amount ?? was, cur)} had already been saved, so nothing more was recorded. ${RECORD_AGAIN}${bookedText(was)}`;

/**
 * Ask the server, and wait for its answer: the payment by its id, then the
 * client's row (in that order, so a payment found is in the balance read).
 *
 *   { state: 'found',   amount, balance, row }   it saved: nothing left to do
 *   { state: 'deleted', amount, balance, row }   it saved, and was deleted since
 *   { state: 'missing', balance, row }           not there: may be tried again,
 *                                                with the same id
 *   { state: 'failed',  error, goOn }            not known: the block stays, unless
 *                                                the person goes on. goOn(ask) asks and
 *                                                gives back a 'missing' that was not
 *                                                looked up (notAsked), or null for no.
 *                                                Not there while it is still on its way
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
    const now = pendingPayment(tenantId, clientId);
    return { state: 'failed', error, goOn: mayStillArrive(now) ? null : (ask) => goOn(tenantId, clientId, ask) };
  }
}

function goOn(tenantId, clientId, ask) {
  const now = pendingPayment(tenantId, clientId);
  // A desktop queues the next one and reads no answer to it: only the same payment keeps the id (usePeople).
  const next = isElectron()
    ? 'The same payment again (amount, day and way of paying) takes its place, and only one of the two is recorded; any other one is recorded as well.'
    : 'The next one takes its place: if the earlier one is saved, the next one is not recorded as well.';
  if (!ask(now
    ? `An earlier payment of ${money(now.amount)} may already be saved, and the server cannot be asked about it now. ${next} Go on?`
    : 'The balance could not be read again after the last payment, so it may be old. Go on?')) return null;
  if (now) keepPending(tenantId, clientId, { ...now, sending: false, checked: true });
  return { state: 'missing', notAsked: true, balance: null, row: null };
}

/** What the check found, in words. */
export function checkedText(result, cur = '₹') {
  if (result.notAsked) return 'The earlier payment was not looked up. Look at the balance once the server answers.';
  const now = result.balance == null ? '' : ` Balance now ${money(result.balance, cur)}.`;
  if (result.state === 'found') return `Payment found: ${money(result.amount, cur)} was saved.${now}`;
  if (result.state === 'deleted') return `The payment of ${money(result.amount, cur)} was saved and has been deleted since.${now}`;
  return `No payment found, so it was not saved.${now} You can try again.`;
}
