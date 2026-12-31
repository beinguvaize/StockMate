import { isTransportFailure } from '../../lib/writeOutcome';
import { classifyWrite } from '../../lib/serverReach';
import { METHOD_LABEL } from '../../lib/clientStatement';
import { fetchAllPages } from '../../lib/fetchAllPages';

/**
 * Plain helpers behind the client ledger's payment actions (approved mockups
 * clients-19, 20, 21): the row menu, Edit payment and Delete this payment?.
 * Nothing here writes. Edit and delete stay usePeople's single RPC calls.
 */

/** The method values the record-payment flow sends, plus Card, in the mockup's order. */
export const EDIT_METHODS = [['CASH', 'Cash'], ['UPI', 'UPI'], ['BANK', 'Bank'], ['CARD', 'Card'], ['CHEQUE', 'Cheque']];

/** How a method reads inside a sentence: "the ₹3,000 cash payment". */
const METHOD_IN_SENTENCE = { CASH: 'cash', UPI: 'UPI', BANK: 'bank', CARD: 'card', CHEQUE: 'cheque' };
export const methodWord = (code) => METHOD_IN_SENTENCE[String(code || '').toUpperCase()] || '';
export const methodLabel = (code) => {
  const c = String(code || '').toUpperCase();
  return METHOD_LABEL[c] || code || '';
};

/**
 * The thing a ledger row's payment actions work on, or null when the row
 * gets no ⋮. Same gate as the old pencil: a payment recorded against this
 * client (it is in paymentHistory) and the clients/edit permission.
 */
export function paymentTargetFor(row, paymentHistory, canEdit) {
  if (!canEdit || !row || row.type !== 'PAYMENT') return null;
  const h = (paymentHistory || []).find(x => x.id === row.id);
  if (!h) return null;
  const method = String(h.payment_method || 'CASH').toUpperCase();
  return {
    id: row.id,
    amount: row.credit,
    date: String(h.date || row.date || '').slice(0, 10),
    method,
    methodLabel: methodLabel(method),
    notes: h.notes || '',
  };
}

/** The client's balance, only when the page actually has it. */
export function knownBalance(client) {
  const v = client?.outstanding_balance;
  if (v === null || v === undefined || v === '') return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

/** What the client owes once a payment changes from `oldAmount` to `newAmount`. Display only. */
export function owesAfter(balance, oldAmount, newAmount) {
  if (balance === null || balance === undefined) return null;
  return Number(balance) + (Number(oldAmount) || 0) - (Number(newAmount) || 0);
}

/** Plain messages for a form that cannot be saved yet, or '' when it can. */
export function editProblem(form) {
  if (!(Number(form.amount) > 0)) return 'Enter an amount above zero.';
  if (!String(form.date || '').trim()) return 'Pick a date.';
  return '';
}

/**
 * What to send to editClientPayment. The hook always sends the amount (it is
 * required); method, date and notes go only when changed, so an untouched
 * field is sent as null, exactly what the old amount-only dialog sent.
 */
export function editPatch(target, form) {
  const patch = { amount: Number(form.amount) };
  if (form.method !== target.method) patch.method = form.method;
  if (form.date !== target.date) patch.date = form.date;
  if ((form.notes ?? '') !== (target.notes ?? '')) patch.notes = form.notes ?? '';
  return patch;
}

/**
 * Run one payment write. A `{ success: false }` answer and a thrown error are
 * both handed to `onFail` with the real reason (never swallowed); `onDone`
 * runs only on success. `guard` is a ref that keeps a double click to one call.
 */
export async function runPaymentWrite(fn, { guard, onStart, onFail, onDone, onSettle, noun = 'change' } = {}) {
  if (guard?.current) return false;
  if (guard) guard.current = true;
  onStart?.();
  try {
    const res = await fn();
    if (res?.success === false || res?.error) { onFail?.(res.error || 'The server gave no reason.'); return false; }
    onDone?.(res);
    return true;
  } catch (err) {
    console.error(`[clients] payment ${noun} failed:`, err);
    onFail?.(err);
    return false;
  } finally {
    if (guard) guard.current = false;
    onSettle?.();
  }
}

/** True when a failure may have gone through, so further writes stay disabled. */
export const mayHaveSaved = (failure) => !!failure && classifyWrite(failure).maySaved;

/**
 * Every receipt recorded against this client, newest first, with the
 * collector's name. It used to read the newest 50 only: older receipts left
 * the statement and every running balance before them was off by their sum.
 *
 * Returns { rows, error }. On any failure (or a read cut short at the
 * fetchAllPages ceiling) `rows` is null and `error` says why: the page then
 * says the payments could not be loaded rather than drawing a statement with
 * receipts missing that looks complete.
 */
export async function readClientReceipts(client, { tenantId, clientId }) {
  try {
    const res = await fetchAllPages(() => client
      .from('client_payments')
      .select('*')
      .eq('client_id', clientId)
      .eq('tenant_id', tenantId)
      .is('deleted_at', null)
      .order('created_at', { ascending: false })
      .order('id', { ascending: false }), { label: 'client_payments' });
    if (res.error) return { rows: null, error: res.error.message || String(res.error) };
    if (!res.complete) return { rows: null, error: 'Too many payments to read at once.' };
    const data = res.data || [];
    const userIds = [...new Set(data.map(p => p.recorded_by).filter(Boolean))];
    const nameMap = {};
    if (userIds.length > 0) {
      // Names are a nicety: a failure here leaves the collector blank, not the receipts.
      const { data: profiles } = await client.from('profiles').select('id, name').in('id', userIds);
      if (profiles) profiles.forEach(p => { nameMap[p.id] = p.name; });
    }
    return { rows: data.map(p => ({ ...p, collector: p.recorded_by ? { name: nameMap[p.recorded_by] || null } : null })), error: null };
  } catch (err) {
    return { rows: null, error: err?.message || String(err) || 'The server did not answer.' };
  }
}

/**
 * Desktop: the receipt deletes waiting in the outbox for this shop, by payment
 * id. A queued delete is not a deleted receipt -- the server has not seen it
 * -- so the page shows such a receipt as "Deleting…" with no ⋮, and its
 * balance as before.
 *
 *   pending  queued, or last tried and the connection failed: still on its way
 *   refused  the server answered no (lastError that is not a transport
 *            failure, or FAILED after the sync's attempts). The page brings the
 *            row back and shows the server's reason. `final` = FAILED: the sync
 *            will not try it again by itself (Sync Diagnostics).
 */
export function queuedPaymentDeletes(ops, tenantId) {
  const pending = new Map();
  const refused = new Map();
  for (const op of ops || []) {
    if (op?.type !== 'rpc' || op.table !== 'delete_client_payment') continue;
    const p = op.payload || {};
    if (tenantId && String(p.p_tenant_id) !== String(tenantId)) continue;
    const id = p.p_payment_id;
    if (!id) continue;
    const final = op.status === 'FAILED';
    if (final || (op.lastError && !isTransportFailure({ message: op.lastError }))) {
      refused.set(id, { opId: op.opId, reason: op.lastError || 'The server refused it and gave no reason.', final });
    } else {
      pending.set(id, { opId: op.opId });
    }
  }
  return { pending, refused };
}

/**
 * Receipts that were waiting and no longer are in the outbox at all: the
 * sync sent them (or someone discarded the op). The page re-reads the
 * receipts and says "deleted" only for ids the server no longer returns.
 */
export function leftTheQueue(watched, { pending, refused }) {
  return [...watched].filter(id => !pending.has(id) && !refused.has(id));
}
