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
 * Kept for the browser session, so leaving the page or reloading the tab does
 * not forget it. Holds ids, the amount and the error's words; no names.
 */
import { withTimeLimit } from './writeOutcome';
import { messageOf } from './serverReach';
import { money } from './clientView';

const memory = new Map();
const keyOf = (tenantId, clientId) => `sm:unsure-payment:${tenantId}:${clientId}`;

/** { id, amount, method, date, error, checked } of the payment still in doubt, or null. */
export function pendingPayment(tenantId, clientId) {
  const key = keyOf(tenantId, clientId);
  if (memory.has(key)) return memory.get(key);
  try {
    const raw = window.sessionStorage.getItem(key);
    const kept = raw ? JSON.parse(raw) : null;
    if (kept) memory.set(key, kept);
    return kept;
  } catch { return null; }   // storage blocked: this page's memory still has it
}

export function keepPending(tenantId, clientId, payment) {
  const { error, ...rest } = payment;
  const kept = {
    ...rest,
    error: error && { name: error.name, message: messageOf(error), status: error.status, code: error.code },
  };
  memory.set(keyOf(tenantId, clientId), kept);
  try { window.sessionStorage.setItem(keyOf(tenantId, clientId), JSON.stringify(kept)); } catch { /* memory has it */ }
}

export function clearPending(tenantId, clientId) {
  memory.delete(keyOf(tenantId, clientId));
  try { window.sessionStorage.removeItem(keyOf(tenantId, clientId)); } catch { /* nothing kept there */ }
}

/** The error to show while a payment to this client is in doubt and not yet checked; else null. */
export function unsurePayment(tenantId, clientId) {
  const p = clientId == null ? null : pendingPayment(tenantId, clientId);
  if (!p || p.checked) return null;
  return Object.assign(new Error(p.error?.message || 'The server did not answer.'), {
    name: p.error?.name || 'Error', status: p.error?.status, code: p.error?.code,
  });
}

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
export async function checkPayment(client, tenantId, clientId) {
  const pending = pendingPayment(tenantId, clientId);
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
      clearPending(tenantId, clientId);
      return { state: paid.deleted_at ? 'deleted' : 'found', amount: Number(paid.amount), balance, row };
    }
    if (pending) keepPending(tenantId, clientId, { ...pending, checked: true });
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
