/**
 * Reverse a wrong later collection on a bill (server: reverse_sale_collection,
 * migration 20270230). Nothing here decides a money rule: the server checks
 * everything again. This file reads the bill's cash rows into the figures the
 * screen shows, makes the plain sentences, and makes the one call.
 */
import { restRpc } from './supabase';
import { withTimeLimit } from './writeOutcome';
import { formatCurrency } from './utils';
import { dayMonth } from './clientView';

const num = (v) => Number(v) || 0;
const r2 = (n) => Math.round(num(n) * 100) / 100;
const up = (v) => String(v || '').toUpperCase();

export const COLLECTION_NOTE = 'Collection on sale';
export const REVERSAL_NOTE = 'Collection reversed';

/** The shop's money format, without a pointless ".00" ("₹540", "₹1,000.50"). */
export const rupees = (n, cur = '₹') => formatCurrency(r2(n), cur).replace(/\.00$/, '');

/**
 * One bill's cash rows, sorted into: the till row(s), each later collection
 * (with what was reversed and what is left), and the reversal rows.
 * `rows` are account_transactions for ref_type SALE and this bill.
 */
export function billMoney(rows = [], saleId, receipts = []) {
  const mine = (rows || []).filter((t) => String(t.ref_id) === String(saleId) && up(t.ref_type || 'SALE') === 'SALE');
  const when = (t) => String(t.created_at || t.date || '');
  const byTime = (a, b) => when(a).localeCompare(when(b));
  const reversalsOf = (id) => mine.filter((t) => t.note === REVERSAL_NOTE && String(t.reverses_id) === String(id)).sort(byTime);
  const collections = mine
    .filter((t) => t.note === COLLECTION_NOTE && up(t.direction) === 'IN')
    .sort(byTime)
    .map((row) => {
      const reversals = reversalsOf(row.id);
      const reversed = r2(reversals.reduce((s, t) => s + num(t.amount), 0));
      return { row, amount: r2(row.amount), reversals, reversed, left: Math.max(0, r2(num(row.amount) - reversed)) };
    });
  const till = mine.filter((t) => t.note !== COLLECTION_NOTE && t.note !== REVERSAL_NOTE);
  const tillTotal = r2(till.reduce((s, t) => s + (up(t.direction) === 'OUT' ? -num(t.amount) : num(t.amount)), 0));
  const open = collections.filter((c) => c.left > 0);
  const netLater = r2(collections.reduce((s, c) => s + c.amount - c.reversed, 0));
  return {
    till, tillTotal, collections, open, netLater, anyReversal: collections.some((c) => c.reversals.length > 0),
    receipts: receiptLines(receipts, saleId),
  };
}

/**
 * Client receipts that put money on this bill: client_payments rows whose
 * allocated_to names the bill. Shown as lines that cannot be reversed here.
 * -> [{ id, date, method, amount }] (amount = the part on THIS bill)
 */
export function receiptLines(receipts = [], saleId) {
  return (receipts || []).map((p) => {
    const alloc = (Array.isArray(p.allocated_to) ? p.allocated_to : [])
      .filter((a) => String(a?.sale_id) === String(saleId))
      .reduce((s, a) => s + num(a.amount), 0);
    return { id: p.id, date: p.date, method: p.payment_method || p.mode, amount: r2(alloc) };
  }).filter((r) => r.amount > 0);
}

/** What the bill will read after reversing `amount`: paid, due (both display only). */
export function afterReversal({ total, paid, amount }) {
  const newPaid = Math.max(0, r2(num(paid) - num(amount)));
  return { paid: newPaid, due: Math.max(0, r2(num(total) - newPaid)) };
}

const MORE_THAN_LEFT = /₹\s*([\d,]+(?:\.\d+)?)/;

/**
 * The plain sentence for a server refusal, built from numbers in the shop's
 * money format. An unknown code keeps the server's own text. `left` is the
 * amount left on the collection the person chose.
 */
export function reverseRefusal(err, { cur = '₹', left = null } = {}) {
  const hint = String(err?.hint || '').toUpperCase();
  const text = String(err?.message ?? (typeof err === 'string' ? err : '')).trim();
  switch (hint) {
    case 'REVERSE_REASON_REQUIRED': return 'Say why this collection is being reversed.';
    case 'COLLECTION_REVERSE_NOT_ALLOWED': return 'Only the shop owner or a login with Sales edit rights can reverse a collection.';
    case 'BILL_NOT_LIVE': return 'This bill is voided or deleted, so there is no collection to reverse on it.';
    case 'NOT_A_COLLECTION': return 'That is not money collected later on this bill. A client receipt is changed on the receipt, not here.';
    case 'NOTHING_TO_REVERSE': return 'This bill has no collection left to reverse.';
    case 'COLLECTION_REQUIRED': return 'This bill has more than one collection. Choose which one to reverse.';
    case 'REVERSE_AMOUNT': return 'The amount to reverse must be more than zero.';
    case 'REVERSE_MORE_THAN_LEFT': {
      const m = MORE_THAN_LEFT.exec(text);
      const n = m ? Number(m[1].replace(/,/g, '')) : left;
      return n != null && Number.isFinite(Number(n))
        ? `Only ${rupees(n, cur)} of this collection is left to reverse.`
        : 'Only part of this collection is left to reverse.';
    }
    case 'OP_ID_REUSED': return 'This reversal could not be matched to the one already sent. Close this window and start it again.';
    // An unknown code keeps the server's words, minus a leading "CODE: " tag.
    default: return text.replace(/^[A-Z][A-Z0-9_]{2,}:\s*/, '') || 'The server refused it and gave no reason.';
  }
}

/** Hints after which the same operation id must not be sent again. */
export const NEEDS_NEW_OP = new Set(['OP_ID_REUSED']);

/** The function is not on this database yet (web deployed first). */
export const isMissingFunction = (err) => {
  const code = String(err?.code || '').toUpperCase();
  return code === 'PGRST202' || (Number(err?.status) === 404 && /reverse_sale_collection/i.test(String(err?.message || '')));
};

/**
 * The one write. `opId` is made once per dialog opening and reused on every
 * resend, so a retry after a dropped connection writes once. Returns
 * { data } or { error } (the server's error, HINT on err.hint, untouched).
 */
export async function reverseSaleCollection({ saleId, collectionId, amount, reason, opId }, rpc = restRpc) {
  if (!opId) return { error: new Error('The reversal has no id. Close the window and try again.') };
  try {
    const res = await withTimeLimit(rpc('reverse_sale_collection', {
      p_sale_id: saleId, p_collection_id: collectionId, p_amount: amount,
      p_reason: String(reason || '').trim(), p_op_id: opId,
    }));
    if (res?.error) { console.error('[reverse] refused or failed:', res.error); return { error: res.error }; }
    return { data: res?.data ?? null, error: null };
  } catch (err) {
    console.error('[reverse] failed:', err);
    return { error: err };
  }
}

/** The missing-function probe runs only for a login that may reverse (a cashier makes no call). */
export const shouldProbe = (canRefund) => canRefund === true;

/**
 * Client receipts that put money on a bill, read from client_payments. The
 * jsonb "contains" test is sent as an explicit `cs` filter with a JSON
 * literal; supabase-js's .contains() would send a Postgres array literal,
 * which a jsonb column refuses (22P02).
 */
export const receiptContainsFilter = (saleId) => ['allocated_to', 'cs', JSON.stringify([{ sale_id: saleId }])];
export function readBillReceipts(client, tenantId, saleId) {
  return client.from('client_payments').select('id, date, amount, payment_method, allocated_to')
    .eq('tenant_id', tenantId).is('deleted_at', null)
    .filter(...receiptContainsFilter(saleId));
}

/** Sending the same reversal again is offered only after a dropped connection, never after the server's own answer. */
export const canSendAgain = (kind) => kind === 'unconfirmed';

let probed = null;
/**
 * Is the server function there? One call, once, with no sale id: the function
 * refuses that before it reads or writes anything, so this writes nothing.
 * false only when the server says it does not know the function; unknown
 * (offline, an error) stays true so a missing connection never hides it.
 */
export function probeReverseAvailable(rpc = restRpc) {
  if (!probed) {
    probed = (async () => {
      try {
        const res = await rpc('reverse_sale_collection', { p_sale_id: '', p_collection_id: null, p_amount: null, p_reason: '', p_op_id: '' });
        return !(res?.error && isMissingFunction(res.error));
      } catch { return true; }
    })();
  }
  return probed;
}
export const __resetReverseProbe = () => { probed = null; };

/** After the server's "Money already collected" refusal on an edit: its numbers. */
export function collectedRefusal(raw) {
  const text = String(raw?.message || raw || '');
  if (!text.includes('PAID_BELOW_COLLECTED')) return null;
  const money = (s) => Number(String(s).replace(/,/g, ''));
  const a = /₹\s*([\d,]+(?:\.\d+)?)\s+was collected/.exec(text);
  const t = /new total\s*₹\s*([\d,]+(?:\.\d+)?)/.exec(text);
  const z = /Reverse\s*₹\s*([\d,]+(?:\.\d+)?)/.exec(text);
  if (!a || !t || !z) return { collected: null, total: null, reverse: null };
  return { collected: money(a[1]), total: money(t[1]), reverse: money(z[1]) };
}

/** The card's own sentence (shop money format), for an owner or for a cashier. */
export function collectedSentence(c, { cur = '₹', canReverse = false } = {}) {
  if (!c || c.reverse == null) return null;
  const head = `${rupees(c.collected, cur)} was collected on this bill later, more than the new total ${rupees(c.total, cur)}.`;
  return canReverse
    ? `${head} Reverse ${rupees(c.reverse, cur)} of that collection first, then edit.`
    : `${head} Ask the owner to reverse ${rupees(c.reverse, cur)} of that collection, then edit.`;
}

export const METHOD_WORDS = { CASH: 'Cash', UPI: 'UPI', BANK: 'Bank', CARD: 'Card' };
export const methodWords = (m) => METHOD_WORDS[String(m || 'CASH').toUpperCase()] || m || 'Cash';

/** "15 Dec · Cash" for a cash row. */
export const collectionWhen = (row) => `${dayMonth(String(row.date || '').slice(0, 10)) || row.date || ''} · ${methodWords(row.mode)}`;
