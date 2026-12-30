/**
 * The supplier payments that wait in this computer's queue (the desktop app sends them later).
 *
 * The lists show what the server has, so a payment made offline was nowhere: the supplier still read "You owe
 * Rs 350", was paid again, and both payments went out. This says which ones wait, what they take off each bill and
 * supplier, and which ones the server refused. It only reads: what is sent, and what a payment settles in the
 * books, stays with lib/offline and the server.
 *
 * One payment: { id, opId, whole, supplierId, purchaseId, amount, state, reason }
 *   whole    to the supplier (settle_supplier_payment); else on one bill line (settle_purchase_payment)
 *   state    'waiting'  not tried yet
 *            'unsure'   tried, no clear answer: it may be recorded already. Still held back from being paid again
 *            'sent'     it left the queue, and the lists have not both been read since: `inBills` / `inPayments` say
 *                       which one has (hooks/useWaitingSupplierPayments)
 *            'refused'  the server said no: the amount is due again. `reason` has the server's words.
 *                       It stays in the queue, and is tried again at each sync
 */
import { isCreditType, dueOf, paymentRoot } from './bills';
import { formatCurrency } from './utils';
import { outboxEnabled } from './offline/mode';
import { readAllOpsStrict } from './offline/outbox';

const r2 = (n) => Math.round(n * 100) / 100;

/** The server's own refusal (lib/errorCodes), as lib/refusedPayments reads it; not busy, signed out or silent. */
const SAID_NO = /^(DB|VAL|PLAN)-|^SRV-03$/;
/** "Already saved" (a repeated id): the payment may well be recorded. */
const ALREADY_THERE = 'DB-01';
/** The last try had no answer. The queue then still has the code of the try before it. */
const NO_ANSWER = /network|fetch|load failed|offline|connection|time(d )?[- ]?out|abort|gateway|session has expired/i;

function stateOf(op) {
  if (!op.lastError) return 'waiting';
  const no = SAID_NO.test(op.lastCode || '') && op.lastCode !== ALREADY_THERE && !NO_ANSWER.test(op.lastError);
  return no ? 'refused' : 'unsure';
}

/** The queued entries that pay a supplier, in the order they are sent; one for each payment id. */
export function supplierPaymentsIn(ops = []) {
  const by = new Map();
  for (const op of ops) {
    const p = op?.payload || {};
    const whole = op?.table === 'settle_supplier_payment';
    if (op?.type !== 'rpc' || !p.p_id || !(whole || op.table === 'settle_purchase_payment')) continue;
    const state = stateOf(op);
    // The same id twice is one payment (entered again after a refusal): it waits while one of the two does.
    if (by.has(p.p_id) && state === 'refused') continue;
    by.set(p.p_id, {
      id: p.p_id, opId: op.opId, whole, supplierId: p.p_supplier_id, purchaseId: whole ? null : p.p_purchase_id,
      amount: Number(p.p_amount) || 0, state, reason: state === 'refused' ? op.lastError : null,
    });
  }
  return [...by.values()];
}

/** This shop's. Throws when the queue cannot be read: that is not "nothing waits". */
export async function queuedSupplierPayments(tenantId) {
  if (!tenantId || !outboxEnabled()) return [];
  return supplierPaymentsIn((await readAllOpsStrict()).filter((op) => (op.payload?.p_tenant_id || op.tenantId) === tenantId));
}

/** Without the ones the list of payments shows: those are in its figures already. */
export function notOnList(waiting = [], supplierPayments = []) {
  if (!waiting.length) return waiting;
  const there = new Set((supplierPayments || []).flatMap((p) => [String(p.id), paymentRoot(p.id)]));
  return waiting.map((w) => (w.state === 'sent' && there.has(w.id) ? { ...w, inPayments: true } : w))
    .filter((w) => (w.state === 'sent' ? !(w.inBills && w.inPayments) : !there.has(w.id)));
}

/** Taken off what is due: everything but a refusal. */
export const holdsMoney = (w) => w.state !== 'refused';

/** What waits for one supplier, on all their bills together. */
export const waitingForSupplier = (waiting = [], supplierId) => r2(waiting
  .filter((w) => holdsMoney(w) && !w.inPayments && w.supplierId === supplierId).reduce((t, w) => t + w.amount, 0));

/**
 * What waits on each bill line: Map line id -> amount, never more than the line owes. In the order they are sent. A
 * payment to the supplier goes to the oldest credit bills first, after the money they already hold for us
 * (`supplierPayments` with no bill), as settle_supplier_payment does it: so the lines can be covered for more than the
 * payment itself. For showing and holding only, the server decides again when it arrives.
 */
export function waitingByLine(purchases = [], waiting = [], supplierPayments = []) {
  const by = new Map();
  const held = waiting.filter((w) => holdsMoney(w) && !w.inBills);
  if (!held.length) return by;
  const left = (p) => r2(dueOf(p) - (by.get(p.id) || 0));
  const take = (p, amount) => {
    const now = Math.min(left(p), amount);
    if (now > 0) by.set(p.id, r2((by.get(p.id) || 0) + now));
    return r2(amount - Math.max(0, now));
  };
  const oldestFirst = [...purchases].filter((p) => !p.deleted_at)
    .sort((a, b) => String(a.date || '').localeCompare(String(b.date || '')) || String(a.created_at || '').localeCompare(String(b.created_at || '')));
  const used = new Set();   // suppliers whose money on account is used up by an earlier one
  const onAccount = (id) => (supplierPayments || [])
    .filter((p) => p.supplier_id === id && !p.purchase_id && !p.deleted_at && Number(p.amount) > 0.005).reduce((t, p) => t + Number(p.amount), 0);
  for (const w of held) {
    let rest = w.amount;
    if (w.whole && !used.has(w.supplierId)) { used.add(w.supplierId); rest = r2(rest + onAccount(w.supplierId)); }
    const lines = w.whole ? oldestFirst.filter((p) => p.supplier_id === w.supplierId && isCreditType(p.payment_type)) : oldestFirst.filter((p) => p.id === w.purchaseId);
    for (const p of lines) {
      if (rest <= 0.005) break;
      rest = take(p, rest);
    }
  }
  return by;
}

/** The lines with what waits on them counted as paid: for working out what can still be paid, never for what is sent. */
export const asIfSent = (lines = [], byLine = new Map()) => lines
  .map((l) => (byLine.get(l.id) ? { ...l, paid_amount: r2((Number(l.paid_amount) || 0) + byLine.get(l.id)) } : l));

/** A bill's due without what waits on its lines. A bill of which nothing is left to pay is 'waiting', not 'paid'. */
export function withWaiting(bills = [], byLine = new Map(), waiting = []) {
  const refused = waiting.filter((w) => w.state === 'refused' && w.purchaseId);
  if (!byLine.size && !refused.length) return bills;
  return bills.map((b) => {
    const sum = r2(b.lines.reduce((t, l) => t + (byLine.get(l.id) || 0), 0));
    const no = refused.filter((w) => b.lines.some((l) => l.id === w.purchaseId));
    if (!sum && !no.length) return b;
    const due = r2(Math.max(0, b.due - sum));
    const state = sum && due < 0.5 && b.state && !['cancelled', 'paid'].includes(b.state) ? 'waiting' : b.state;
    return { ...b, due, state, ...(b.overdue === undefined ? {} : { overdue: state === 'over' ? due : 0 }), waitingPay: sum, refusedPay: no };
  });
}

/** Why a payment of `amount` is not sent, or null. `due`: what is due without what waits. */
export function moreThanLeft({ amount, due, waits, to }) {
  if (!(waits > 0.005)) return null;
  const left = r2(Math.max(0, due - waits));
  if (amount <= left + 0.005) return null;
  return `${formatCurrency(waits)} to ${to} is already covered by a payment waiting to be sent from this computer, so ${left > 0.005 ? `only ${formatCurrency(left)} is` : 'nothing is'} still due here`;
}

/** The words for one payment, on every page. */
export function waitingWords(w, name) {
  const what = `payment of ${formatCurrency(w.amount)} to ${name}`;
  if (w.state === 'refused') return `The server did not record the ${what}: ${w.reason} It is due again. The payment stays in this computer's queue and is tried again at each sync; see Sync Diagnostics.`.replace(/([^.!?]) It is due/, '$1. It is due');
  if (w.state === 'unsure') return `The ${what} is waiting to send. The last try had no clear answer, so it may be recorded already. It is taken off what is due here: do not pay it again.`;
  if (w.state === 'sent') return `The ${what} has left this computer's queue. The list is being read again; until then it is taken off what is due here.`;
  return `The ${what} is waiting to send from this computer. It is taken off what is due here.`;
}
