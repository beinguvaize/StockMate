/**
 * The bills of one day, the changes to its bills and the money collected that
 * day that are still in this browser's queue when the day is being closed. The
 * queue is only read, in the order it is sent, and only this shop's part of it:
 * what the header counts. The day's figures are the server's, so a closing made
 * now would be without these, and with the old amount of a changed bill.
 */
import { getActiveOwner, opBelongsTo, readAllOpsStrict } from './offline/outbox';
import { getRecords } from './offline/cache';
import { outboxEnabled } from './offline/mode';
import { ALL_STORES } from './dayBookView';
import { addUp } from './dayBook';

/** Both kinds of `bills`: how many, their totals, and what was taken on them. */
const part = (bills) => ({ count: bills.length, total: addUp(...bills.map((b) => b.total)), taken: addUp(...bills.map((b) => b.taken)) });
export const day = (v) => String(v || '').slice(0, 10);
export const method = (m) => String(m || 'CASH').toUpperCase();
export const taken = (total, paid) => Math.min(total, Math.max(0, Number(paid) || 0));

/** What a bill not on the server adds to the drawer's figure when it arrives:
 *  counter money on a credit bill is posted as cash for a client, not at all
 *  without one (process_sale). */
export const cashOfNew = (p, paid) => (method(p.p_payment_method) === 'CASH' || (method(p.p_payment_method) === 'CREDIT' && p.p_shop_id) ? paid : 0);

/** What a change adds to it, against the bill `row` the page has read; null when
 *  that is not one amount to leave uncounted: cash bill that comes from or goes
 *  to another day, or less cash than before. */
const cashOfChange = (p, row, date) => {
  if (!row) return method(p.p_payment_method) === 'CASH' ? null : 0;
  const was = method(row.paymentMethod);
  const paidBefore = taken(Number(row.totalAmount) || 0, row.paidAmount ?? row.totalAmount);
  const total = Number(p.p_total_amount) || 0;
  const now = method(p.p_payment_method) === 'CASH' ? taken(total, p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? total : paidBefore)) : 0;
  const before = was === 'CASH' || (was === 'CREDIT' && method(p.p_payment_method) === 'CASH') ? paidBefore : 0;
  if (day(p.p_date) !== date) return before > 0 ? null : 0;
  return now < before ? null : addUp(now, -before);
};

/** A bill not on the server as it will be once sent: changed before that, the last
 *  change counts. A refused one counts only when its bill is refused too: it was
 *  refused for want of the bill, and goes after it when both are sent again. */
export const asSent = (bill, changes = []) => changes.filter((c) => bill.status === 'FAILED' || c.status !== 'FAILED').at(-1)?.payload || bill.payload;

const COLLECT = new Set(['settle_client_payment', 'settle_sale_payment']);
/** The bills a queued collection names (an invoice list can write SALE:id). */
export const billsOf = (p) => [p.p_sale_id, ...(p.p_bills || [])].filter(Boolean).map((b) => String(b).replace(/^SALE:/, ''));

/**
 *   bills    the bills, the changes, then the collections, each the oldest
 *            first; ids: theirs   [{ id, refused, total, taken, cash }]
 *   waiting  { count, total, taken }  bills that will be sent by themselves
 *   refused  { count, total, taken }  bills the server refused for good (FAILED)
 *   changes  { waiting, refused }     how many bills already there have one
 *   collections { waiting, refused }  each { count, total }
 *   cash     { waiting, refused, changed, of } cash in the drawer that is
 *            not in the day's figures: of what waits, of the refused bills and
 *            collections, of the refused changes; null when there is
 *            none; { unclear: true } when something that waits moves cash in a
 *            way no one amount says
 *
 * A bill counts when it is of the day and may be of the store (one that names
 * no store may be), and `onServer` (the day's bills the page has read) does not
 * have it: one whose answer was lost can be in both places. What was taken
 * follows process_sale. So does a collection, by `payments` (client payments of
 * the day the page has read). Throws when the queue cannot be read: that is not "none".
 */
export async function billsNotSent(tenantId, { date, store = ALL_STORES, onServer = [], payments = [], receipts = [] }) {
  const rows = new Map(onServer.map((s) => [s.id, s]));
  const owner = getActiveOwner();
  const mine = !tenantId || !outboxEnabled() ? []
    : (await readAllOpsStrict()).filter((op) => opBelongsTo(op, owner) && op.payload?.p_tenant_id === tenantId);
  const ops = mine.filter((op) => op.payload.p_id);
  const elsewhere = (place) => store !== ALL_STORES && place && place !== store;
  const edits = new Map();
  for (const op of ops) if (op.table === 'edit_sale') edits.set(op.payload.p_id, [...(edits.get(op.payload.p_id) || []), op]);

  // Bills with a change that moves cash: a collection on one can be in it already.
  const changedCash = new Set();
  const bills = [];
  for (const op of ops) {
    if (op.table !== 'process_sale' || rows.has(op.payload.p_id)) continue;
    const p = asSent(op, edits.get(op.payload.p_id));
    edits.delete(op.payload.p_id);
    if (day(p.p_date) !== date || elsewhere(op.payload.p_location_id)) continue;
    const total = Number(p.p_total_amount) || 0;
    const paid = taken(total, p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? total : 0));
    const cash = cashOfNew(p, paid);
    if (p !== op.payload && cash) changedCash.add(p.p_id);
    bills.push({ id: p.p_id, refused: op.status === 'FAILED', total, taken: paid, cash });
  }
  const changes = [];
  for (const [id, list] of edits) {
    const op = list.filter((o) => o.status !== 'FAILED').at(-1) || list.at(-1);
    const row = rows.get(id);
    if ((!row && day(op.payload.p_date) !== date) || elsewhere(row?.location_id)) continue;
    const cash = cashOfChange(op.payload, row, date);
    if (cash) changedCash.add(id);
    changes.push({ id: `change ${id}`, change: true, refused: op.status === 'FAILED', total: Number(op.payload.p_total_amount) || 0, cash });
  }
  const collections = await collectionsNotSent(mine, { date, rows, payments, receipts, elsewhere, changedCash });

  const all = [...bills, ...changes, ...collections];
  const waits = all.filter((b) => !b.refused);
  const cashOf = (list) => addUp(...list.map((b) => b.cash || 0));
  const again = all.filter((b) => b.refused && !b.change && b.cash);
  const cash = { waiting: cashOf(waits), refused: cashOf(again), changed: cashOf(changes.filter((b) => b.refused)) };
  const one = (n, word) => `${word}${n === 1 ? '' : 's'}`;
  const of = collections.length
    ? (bills.length || changes.length ? 'of what is left out' : `of the ${one(collections.length, 'collection')} left out`)
    : bills.length ? `taken on the ${one(bills.length, 'bill')} left out` : `added by the ${one(changes.length, 'change')} left out`;
  const sum = (list) => ({ count: list.length, total: addUp(...list.map((b) => b.total)) });
  return {
    bills: all, ids: all.map((b) => b.id),
    waiting: part(bills.filter((b) => !b.refused)), refused: part(bills.filter((b) => b.refused)),
    changes: { waiting: changes.filter((b) => !b.refused).length, refused: changes.filter((b) => b.refused).length },
    collections: { waiting: sum(collections.filter((b) => !b.refused)), refused: sum(collections.filter((b) => b.refused)) },
    cash: waits.some((b) => b.cash === null) || (waits.length && all.some((b) => b.both)) ? { unclear: true }
      : cash.waiting + cash.refused + cash.changed > 0 ? { ...cash, of } : null,
  };
}

/**
 * The queued collections of the day: money on a client's account or bill
 * (settle_client_payment) and on a bill of no client (settle_sale_payment). A
 * client's belongs to no store, as the page shows it.
 *
 * The server posts no cash for a CREDIT bill of no client, so its bill is looked
 * up, in the queue, on the page, then in this browser's copy. The bill not found,
 * or a receipt of the same amount on it already there (an answer may have been
 * lost, and a receipt does not say which collection it is of): cash null. So is
 * one on a bill with a change that moves cash (`both`): the change's amount can
 * have the collection in it, and the server posts that money once.
 */
async function collectionsNotSent(ops, { date, rows, payments, receipts, elsewhere, changedCash }) {
  const there = new Set(payments.map((c) => c.id));
  // Taken back before it was sent: nothing is left of it.
  for (const op of ops) if (op.table === 'delete_client_payment' && op.status !== 'FAILED') there.add(op.payload.p_payment_id);
  const queued = ops.filter((op) => COLLECT.has(op.table) && day(op.payload.p_date) === date && !there.has(op.payload.p_id));
  if (!queued.length) return [];
  const billOps = new Map(ops.filter((op) => op.table === 'process_sale').map((op) => [op.payload.p_id, op]));
  const bill = (id, copy) => {
    const p = billOps.get(id)?.payload;
    if (p && !rows.has(id)) return { method: method(p.p_payment_method), place: p.p_location_id };
    const row = rows.get(id) || copy.find((s) => s.id === id);
    return row ? { method: method(row.paymentMethod), place: row.location_id } : null;
  };
  const lost = queued.some((op) => op.table === 'settle_sale_payment' && !bill(op.payload.p_sale_id, []));
  const copy = lost ? await getRecords('sales') : [];
  const out = [];
  for (const { table, status, payload: p } of queued) {
    const amount = Number(p.p_amount) || 0;
    let cash = method(p.p_method) === 'CASH' ? amount : 0;
    if (table === 'settle_sale_payment') {
      const b = bill(p.p_sale_id, copy);
      if (elsewhere(b?.place)) continue;
      const maybeThere = receipts.some((t) => t.ref_id === p.p_sale_id && t.note === 'Collection on sale' && Number(t.amount) === amount);
      if (cash && b?.method === 'CREDIT') cash = 0;
      else if (cash && (!b || maybeThere)) cash = null;
    }
    // The server refuses money on a bill it has refused.
    const refused = status === 'FAILED' || billsOf(p).some((id) => billOps.get(id)?.status === 'FAILED' && !rows.has(id));
    const both = !!cash && billsOf(p).some((id) => changedCash.has(id));
    out.push({ id: `collection ${p.p_id || p.p_op_id}`, refused, total: amount, cash: both ? null : cash, both });
  }
  return out;
}
