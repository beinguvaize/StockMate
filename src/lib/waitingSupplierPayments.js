/**
 * The supplier payments this computer made and the server is not yet seen to have (the desktop app sends them later).
 *
 * The lists show what the server has, so a payment made offline was nowhere: the supplier still read "You owe
 * Rs 350", was paid again, and both payments went out. What is still due is the server's rows without the payments
 * below. They come from the queue (lib/offline) and from this device's notes (lib/supplierPaymentJournal), which keep
 * a payment after it was sent. This only reads: what is sent, and what a payment settles in the books, stays with
 * lib/offline and the server.
 *
 * One payment: { id, opId, whole, supplierId, purchaseId, amount, method, date, state, reason, check, tried }
 *   whole    to the supplier (settle_supplier_payment); else on one bill line (settle_purchase_payment)
 *   state    'waiting'  not tried yet
 *            'unsure'   tried, no clear answer: it may be recorded already. Also a refusal until the server was asked
 *                       for the payment: it may answer the second arrival of one that was recorded
 *            'sent'     it left the queue, and the lists do not have it yet
 *            'missing'  it left the queue, and the server says that it does not have it
 *            'refused'  the server said no and does not have it: the amount is due. `reason` has the server's words.
 *                       It stays in the queue, and is tried again at each sync
 *            Every one but 'refused' is held back from being paid again.
 *   reason   the server's words of the last refusal, also while 'unsure'
 *   check    the server has to be asked for it before more can be said. tried: which try that is about;
 *            before: what it said the last time
 *   and, against the lists (againstLists):
 *   listed   the list of payments has it. stale: the bill lines that do not have it yet, [{ id, amount }]
 *   settled  refused, and its bill line owes nothing now. It is still in the queue, and would be recorded if the line
 *            became due again: so it is said, but it is not in the way of another payment
 *   inBills  the bills were read after it was sent; the list of payments was not
 */
import { isCreditType, dueOf, paidOf, paymentRoot } from './bills';
import { formatCurrency, formatDate } from './utils';
import { isElectron } from './offline/mode';
import { readAllOpsStrict } from './offline/outbox';
import { noteOf, readNotes } from './supplierPaymentJournal';

const r2 = (n) => Math.round(n * 100) / 100;

/** The server's own refusal (lib/errorCodes), as lib/refusedPayments reads it; not busy, signed out or silent. */
const SAID_NO = /^(DB|VAL|PLAN)-|^SRV-03$/;
/** The last try had no answer. The queue then still has the code of the try before it. */
const NO_ANSWER = /network|fetch|load failed|offline|connection|time(d )?[- ]?out|abort|gateway|session has expired/i;

/** A note whose payment is only now going into the queue: not sent yet, and nothing to ask about. */
const BEING_QUEUED_MS = 60_000;
const beingQueued = (n) => !n.queued && Date.now() - n.at < BEING_QUEUED_MS;

const TABLES = ['settle_supplier_payment', 'settle_purchase_payment'];
export const isSupplierPaymentOp = (op) => op?.type === 'rpc' && TABLES.includes(op.table) && !!op.payload?.p_id;
const saidNo = (op) => !!op.lastError && SAID_NO.test(op.lastCode || '') && !NO_ANSWER.test(op.lastError);
const tryOf = (op) => op.lastAttemptAt || `try ${op.attempts || 0}`;

function ofOp(op, note) {
  const row = { ...noteOf(op.table, op.payload), opId: op.opId, state: 'waiting', reason: null };
  if (!op.lastError) return row;
  const tried = tryOf(op);
  if (!saidNo(op)) return { ...row, state: 'unsure', tried };
  // A refusal is not taken on its word: a try before it may have been recorded without an answer.
  const asked = note?.checked?.of === tried;   // each try anew: one that was there may have been deleted since
  return { ...row, state: asked && note.checked.is === 'absent' ? 'refused' : 'unsure', reason: op.lastError, tried, check: !asked, before: note?.checked?.is };
}

/**
 * The payments of these queue entries and notes, in the order they are sent, those that left the queue first; one for
 * each payment id. The same id twice in the queue is one payment: it waits while one of the two does.
 */
export function supplierPaymentsIn(ops = [], notes = []) {
  const noted = new Map(notes.map((n) => [n.id, n]));
  const by = new Map();
  for (const op of ops) {
    if (!isSupplierPaymentOp(op)) continue;
    const id = op.payload.p_id;
    if (noted.get(id)?.checked?.is === 'deleted') continue;   // it was recorded, and taken back since
    const w = ofOp(op, noted.get(id));
    if (!by.has(id) || w.state !== 'refused') by.set(id, w);
  }
  const inQueue = new Set(ops.filter(isSupplierPaymentOp).map((op) => op.payload.p_id));
  const gone = notes.filter((n) => !inQueue.has(n.id) && !n.dropped && n.checked?.is !== 'deleted')
    .map((n) => ({ ...n, reason: null, state: beingQueued(n) ? 'waiting' : n.checked?.is === 'absent' && n.checked.of === 'left' ? 'missing' : 'sent' }));
  return [...gone, ...by.values()];
}

/** This shop's entries and notes. Only the desktop app queues a supplier payment. Throws when one of them cannot be read: that is not "nothing waits". */
export async function readOwnPayments(tenantId) {
  if (!tenantId || !isElectron()) return { ops: [], notes: [] };
  // The notes first: one that leaves the queue in between is then still in one of the two.
  const notes = await readNotes(tenantId);
  const ops = (await readAllOpsStrict()).filter((op) => isSupplierPaymentOp(op) && (op.payload.p_tenant_id || op.tenantId) === tenantId);
  return { ops, notes };
}

const ms = (t) => Date.parse(t) || 0;
/** The bill line has this payment row in what is paid on it: the server stamps the two in one go. */
function hasRow(line, row, payments) {
  if (line.updated_at && row.created_at) return ms(line.updated_at) >= ms(row.created_at);
  return paidOf(line) >= r2(payments.filter((p) => p.purchase_id === line.id).reduce((t, p) => t + Number(p.amount || 0), 0)) - 0.005;
}

/**
 * What the lists have of this payment, by its id. null: the list of payments does not have it.
 * Else the lines that do not have it yet: also those that got older money on account when it was recorded.
 */
export function onLists(w, { purchases = [], supplierPayments = [] }) {
  const live = supplierPayments.filter((p) => !p.deleted_at);
  const own = live.filter((p) => String(p.id) === w.id || paymentRoot(p.id) === w.id);
  if (!own.length) return null;
  const times = new Set(own.map((p) => p.created_at).filter(Boolean));
  const together = live.filter((p) => own.includes(p) || (p.supplier_id === w.supplierId && times.has(p.created_at)));
  return together.filter((p) => p.purchase_id).flatMap((p) => {
    const line = purchases.find((x) => x.id === p.purchase_id);
    return line && !hasRow(line, p, live) ? [{ id: line.id, amount: Number(p.amount) || 0 }] : [];
  });
}

/**
 * The payments as they stand against the lists that are shown. Gone: only one the lists have in full. A
 * refused one stays for as long as it is in the queue. readAfter(id): which lists the server answered after the payment was sent.
 */
export function againstLists(payments = [], { purchases = [], supplierPayments = [] }, readAfter = () => ({})) {
  return payments.flatMap((w) => {
    const stale = onLists(w, { purchases, supplierPayments });
    if (stale) return stale.length ? [{ ...w, state: 'sent', reason: null, listed: true, stale }] : [];
    if (w.state === 'refused' && w.purchaseId) {
      const line = purchases.find((p) => p.id === w.purchaseId);
      if (line && dueOf(line) <= 0.005) return [{ ...w, settled: true }];
    }
    return [w.state === 'sent' && readAfter(w.id).purchases ? { ...w, inBills: true } : w];
  });
}

/** Taken off what is due: everything but a refusal. */
export const holdsMoney = (w) => w.state !== 'refused';

/** What waits for one supplier, on all their bills together. */
export const waitingForSupplier = (waiting = [], supplierId) => r2(waiting
  .filter((w) => holdsMoney(w) && !w.listed && !w.inBills && w.supplierId === supplierId).reduce((t, w) => t + w.amount, 0));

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
  for (const w of held.filter((x) => x.listed)) {
    for (const x of w.stale) { const line = purchases.find((p) => p.id === x.id); if (line) take(line, x.amount); }
  }
  for (const w of held.filter((x) => !x.listed)) {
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
  const refused = waiting.filter((w) => w.state === 'refused' && w.purchaseId && !w.settled);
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

/** A refused payment that is still in the queue and may go through later: nothing else is paid there until it is settled. */
export const refusedInTheWay = (waiting = [], { supplierId, purchaseIds = null }) => waiting
  .find((w) => w.state === 'refused' && !w.settled && w.supplierId === supplierId && (!purchaseIds || w.whole || purchaseIds.includes(w.purchaseId))) || null;
/** One that was sent, on a bill list read after that; the list of payments was not, so it is not proven yet. */
export const notReadBack = (waiting = [], { supplierId, purchaseId = null }) => waiting
  .find((w) => w.inBills && w.supplierId === supplierId && (!purchaseId || w.whole || w.purchaseId === purchaseId)) || null;

const stop = (reason) => `${String(reason || '').trim().replace(/[.!?]+$/, '')}.`;
const named = (w, name) => `payment of ${formatCurrency(w.amount)} to ${name}${w.method ? ` (${[w.method, w.date && formatDate(w.date)].filter(Boolean).join(', ')})` : ''}`;
export const inTheWayWords = (w, name) => `the ${named(w, name)} was refused by the server: ${stop(w.reason)} It is still in this computer's queue and is tried again at each sync, so another one could be paid twice. Take the refused payment out of the queue first`;

/** Why nothing can be paid there, for a form: a sentence, or null. */
export function refusedHold(waiting, where, name) {
  const w = refusedInTheWay(waiting, where);
  return w && `Paying waits: ${inTheWayWords(w, name)}.`;
}

/** The words for one payment, on every page. */
export function waitingWords(w, name) {
  const what = named(w, name);
  if (w.settled) return `This bill is settled, but a refused ${what} is still in this computer's queue (the server said: ${stop(w.reason).slice(0, -1)}). It is tried again at each sync, and would be recorded if the bill becomes due again. Take it out.`;
  if (w.state === 'refused') return `The server did not record the ${what}: ${stop(w.reason)} It is not taken off what is due. It stays in this computer's queue and is tried again at each sync, so nothing else can be paid ${w.whole ? `to ${name}` : 'on that bill'} until it goes through or is taken out.`;
  if (w.state === 'missing') return `The ${what} has left this computer's queue, and the server does not have it. It is still taken off what is due here. Look at the supplier's payments: if it is not there, make it due again.`;
  if (w.state === 'unsure') return `The ${what} is waiting to send. ${w.reason ? `The server refused the last try (${stop(w.reason).slice(0, -1)}), but it may already be recorded.` : 'The last try had no clear answer, so it may already be recorded.'} It is taken off what is due here: do not pay it again.`;
  if (w.state === 'sent') return `The ${what} was sent. This computer has not read it back from the server yet; until then it is taken off what is due here.`;
  return `The ${what} is waiting to send from this computer. It is taken off what is due here.`;
}
