/**
 * Discards a bill, a payment or a new expense that the server refused, out of this computer's queue.
 *
 * Never one that is saved, or may still be on its way:
 *   · under the queue's own lock, so that no tab is sending it meanwhile
 *   · only an entry of this shop, and only while it still is refused
 *   · only after the server, asked just now, does not have it (lib/askServerHas). Any doubt: nothing is discarded
 *   · the bill first, then its own payments and changes. What is out is what the queue, read again, does not have
 *
 * When the server has it, nothing is discarded: the entry leaves the queue as the sync lets a sent one go, and what
 * waits behind it is sent.
 *
 * { kind: 'discarded', payments, changes, shared, whole, noted } whole: false when some of its own could not be taken out
 * { kind: 'saved', row, payments, changes }
 * { kind: 'kept', why }   nothing was changed
 */
import { getActiveOwner, opBelongsTo, readAllOpsStrict, removeOp } from './offline/outbox';
import { getSyncing, withSyncLock } from './offline/syncEngine';
import { getRecords, putRecords } from './offline/cache';
import { removeCachedRows } from './offline/hookAdapter';
import { discardNotes, keepDiscardNote } from './discardNotes';
import { invoiceIdForSale } from './waitingInvoice';
import { withTimeLimit } from './writeOutcome';

/** The server's own no (lib/errorCodes); not busy, signed out or silent. */
const SAID_NO = /^(DB|VAL|PLAN)-|^SRV-03$/;
export const saidNo = (op) => SAID_NO.test(op?.lastCode || '');
/** Refused for good: tried until the queue gave up, and the last answer was a no. */
export const isRefused = (op) => op?.status === 'FAILED' && saidNo(op);

const PAYMENTS = ['settle_client_payment', 'settle_sale_payment'];
const isPayment = (op) => op.type === 'rpc' && PAYMENTS.includes(op.table);
const isNewExpense = (op) => op.table === 'expenses' && op.type === 'insert' && !!op.payload?.id;
export const kindOf = (op) => (op.type === 'rpc' && op.table === 'process_sale' ? 'bill' : isPayment(op) ? 'payment' : isNewExpense(op) ? 'expense' : 'change');
const idOf = (op) => String((kindOf(op) === 'expense' ? op.payload.id : op.payload?.p_id) || '');
/** A walk-in bill's payment leaves no row of its own on the server: it cannot be asked for it. */
export const canBeAsked = (op) => ['bill', 'expense'].includes(kindOf(op)) || op.table === 'settle_client_payment';
export const amountOf = (op) => Number(op.payload?.p_total_amount ?? op.payload?.p_amount ?? (kindOf(op) === 'expense' ? op.payload.amount : 0)) || 0;

/** The bills an entry is for, as it names them: a sale's id, SALE:id, or the id of its invoice. */
function billsOf({ table, type, payload: p = {} }) {
  if (PAYMENTS.includes(table)) return [p.p_sale_id, ...(p.p_bills || [])].filter(Boolean).map((b) => String(b).replace(/^SALE:/, ''));
  if (table === 'sales' && type !== 'rpc') return [p.id].filter(Boolean).map(String);
  return /_sale$/.test(table) && table !== 'process_sale' ? [p.p_id || p.p_sale_id].filter(Boolean).map(String) : [];
}

const isFor = (name, billId) => name === billId || name === invoiceIdForSale(billId);

/** What waits behind a bill: its own, and payments that are for other bills too (`shared`). */
function behind(ops, billId) {
  const named = ops.filter((op) => billsOf(op).some((b) => isFor(b, billId)));
  const own = named.filter((op) => billsOf(op).every((b) => isFor(b, billId)));
  const paid = new Set(own.filter(isPayment).map((op) => op.payload.p_id).filter(Boolean));
  const undone = ops.filter((op) => op.table === 'delete_client_payment' && paid.has(op.payload?.p_payment_id));
  return { payments: own.filter(isPayment), changes: [...own.filter((op) => !isPayment(op)), ...undone], shared: named.filter((op) => !own.includes(op)) };
}

/** What goes with an entry: a bill's payments and changes, a payment's own removal, the later changes of a new expense. */
function withIt(op, ops) {
  const id = idOf(op);
  if (kindOf(op) === 'bill') return behind(ops, id);
  const changes = kindOf(op) === 'expense' ? ops.filter((o) => o.table === 'expenses' && kindOf(o) === 'change' && o.payload?.id === id)
    : ops.filter((o) => o.table === 'delete_client_payment' && o.payload?.p_payment_id === id);
  return { payments: [], changes, shared: [] };
}

/** This shop's entries as the page shows them: a bill or a new expense with what goes with it, the others alone. Refused ones first. */
export function queueCards(ops, owner) {
  const mine = ops.filter((op) => opBelongsTo(op, owner));
  const bills = mine.filter((op) => ['bill', 'expense'].includes(kindOf(op))).map((op) => ({ op, kind: kindOf(op), ...withIt(op, mine) }));
  const shown = new Set(bills.flatMap((b) => [b.op, ...b.payments, ...b.changes]));
  const alone = mine.filter((op) => !shown.has(op)).map((op) => ({ op, kind: kindOf(op), payments: [], changes: [], shared: [] }));
  const all = [...bills, ...alone];
  const failed = (c) => c.op.status === 'FAILED';
  return [...all.filter(failed), ...all.filter((c) => !failed(c))];
}

const kept = (why) => ({ kind: 'kept', why });
export const SENDING_NOW = 'this computer is sending now, or asking the server. Try again in a moment';
const told = ({ payments, changes, shared }) => ({
  payments: payments.map((op) => ({ amount: amountOf(op) })), changes: changes.length, shared: shared.map((op) => ({ amount: amountOf(op) })),
});

/** The server's own figures again for what the entry had moved on this computer: the balance, the stock, what was paid. */
async function readBack(client, tenantId, { clients = [], products = [], sales = [], invoices = [] }) {
  const lists = [['clients', clients, '*'], ['products', products, '*'],
    ['sales', sales, 'id, tenant_id, "paidAmount", "paymentStatus"'], ['invoices', invoices, 'id, tenant_id, paid_amount, payment_status']];
  await Promise.all(lists.map(async ([table, ids, columns]) => {
    const want = [...new Set(ids.filter(Boolean))];
    if (!want.length) return;
    try {
      const { data, error } = await withTimeLimit(client.from(table).select(columns).eq('tenant_id', tenantId).in('id', want));
      if (error) throw error;
      await putRecords(table, data || []);
    } catch (err) {
      console.error(`[discard] ${table} could not be read again; the next full read puts them right:`, err);
    }
  }));
}

async function clearCopy(client, tenantId, op) {
  const p = op.payload;
  if (kindOf(op) === 'bill') {
    await removeCachedRows('sales', [p.p_id]);
    await removeCachedRows('invoices', [invoiceIdForSale(p.p_id)]);
    await readBack(client, tenantId, { clients: [p.p_shop_id], products: (p.p_items || []).map((i) => i.id) });
  } else if (kindOf(op) === 'expense') {
    await removeCachedRows('expenses', [p.id]);
  } else {
    const named = billsOf(op);
    const invoices = (await getRecords('invoices')).filter((i) => named.includes(String(i.sale_id)) || named.includes(i.id));
    await readBack(client, tenantId, { clients: [p.p_client_id], sales: [...named, ...invoices.map((i) => i.sale_id)], invoices: invoices.map((i) => i.id) });
  }
}

/** The entry as the queue has it now: { op, same (queued more than once), all } or { why }. */
async function look(opId, tenantId) {
  const all = await readAllOpsStrict();
  const op = all.find((o) => o.opId === opId);
  if (!op) return { gone: discardNotes(tenantId).some((n) => n.opId === opId), why: 'it is not in the list any more. It may have been sent from another tab' };
  const owner = getActiveOwner();
  if (owner !== tenantId || !opBelongsTo(op, owner) || (op.payload?.p_tenant_id ?? op.payload?.tenant_id) !== tenantId) return { why: 'it belongs to another shop, or you are signed out' };
  const mine = all.filter((o) => opBelongsTo(o, owner));
  const same = mine.filter((o) => o.table === op.table && o.type === op.type && idOf(o) === idOf(op));
  if (!same.every(isRefused)) return { why: 'it is not refused any more, so it may still be sent' };
  return { op, same, mine };
}

/** Discarded already, by an earlier press or in another tab: that is what was asked for. */
const discardedBefore = { kind: 'discarded', payments: [], changes: 0, shared: [], whole: true, noted: true };
const running = new Map();

/** A second press on the same entry joins the first. */
export function discardRefused(opId, how) {
  if (!running.has(opId)) running.set(opId, discardOnce(opId, how).finally(() => running.delete(opId)));
  return running.get(opId);
}

async function discardOnce(opId, { tenantId, by = null, about = {}, client, ask }) {
  if (globalThis.navigator?.onLine === false) return kept('there is no internet');
  if (!globalThis.navigator?.locks?.request) return kept('this browser cannot make sure that no other tab is sending it. Update the browser');
  if (getSyncing()) return kept(SENDING_NOW);
  let out = false;
  try {
    const done = await withSyncLock(async () => {
      const first = await look(opId, tenantId);
      if (first.gone) return discardedBefore;
      if (first.why) return kept(first.why);
      const { op } = first;
      const kind = kindOf(op);
      if (!canBeAsked(op)) return kept('the server cannot be asked about it');
      const id = idOf(op);
      const group = (ops) => withIt(op, ops);

      const answer = await ask(kind, id);
      if (answer.is === 'absent') {
        for (const p of group(first.mine).payments) {
          if (canBeAsked(p) && (await ask('payment', String(p.payload.p_id))).is !== 'absent') return kept('the server has its payment already, but not the bill. Send the export to support');
        }
      } else if (answer.is !== 'there') return kept('the server did not answer');

      // Written since: a bill can get a payment, and the person can sign out, while the server is asked.
      const now = await look(opId, tenantId);
      if (now.why) return kept(now.why);
      for (const o of now.same) await removeOp(o.opId);
      const queue = async () => (await readAllOpsStrict()).filter((o) => opBelongsTo(o, tenantId));
      const gone = (ops) => !ops.some((o) => now.same.some((s) => s.opId === o.opId));
      out = true;
      let ops = await queue();
      if (!gone(ops)) { out = false; return kept('this computer could not take it out of the queue'); }
      if (answer.is === 'there') return { kind: 'saved', row: answer.row, ...told(group(ops)) };

      const taken = { payments: [], changes: [], shared: [] };
      for (let turn = 0; turn < 3; turn += 1) {
        const own = group(ops);
        taken.shared = own.shared;
        const go = [...own.payments, ...own.changes];
        if (!go.length) break;
        for (const o of go) await removeOp(o.opId);
        ops = await queue();
        const went = (o) => !ops.some((x) => x.opId === o.opId);
        taken.payments.push(...own.payments.filter(went)); taken.changes.push(...own.changes.filter(went));
      }
      const rest = group(ops);
      const noted = keepDiscardNote(tenantId, {
        opId, what: kind, id, amount: amountOf(op), number: about.number || null, customer: about.customer || null,
        code: op.lastCode, by, at: new Date().toISOString(),
      });
      await clearCopy(client, tenantId, op);
      return { kind: 'discarded', ...told(taken), whole: !rest.payments.length && !rest.changes.length, noted };
    });
    return done || kept(SENDING_NOW);
  } catch (err) {
    console.error('[discard] stopped:', err);
    if (out) return { kind: 'unsure', why: `this computer's queue could not be read again: ${err?.message || err}` };
    return kept(err?.message || String(err));
  }
}
