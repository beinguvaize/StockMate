/**
 * The bills of one day, and the changes to its bills, that are still in this
 * browser's queue when the day is being closed. The queue is only read, in the
 * order it is sent, and only this shop's part of it: what the header counts.
 * The day's figures are the server's, so a closing made now would be without
 * these bills, and with the old amount of a changed one.
 */
import { getActiveOwner, opBelongsTo, readAllOpsStrict } from './offline/outbox';
import { outboxEnabled } from './offline/mode';
import { ALL_STORES } from './dayBookView';
import { addUp } from './dayBook';

/** Both kinds of `bills`: how many, their totals, and what was taken on them. */
const part = (bills) => ({ count: bills.length, total: addUp(...bills.map((b) => b.total)), taken: addUp(...bills.map((b) => b.taken)) });
const day = (v) => String(v || '').slice(0, 10);
const method = (m) => String(m || 'CASH').toUpperCase();
const taken = (total, paid) => Math.min(total, Math.max(0, Number(paid) || 0));

/** What a bill not on the server adds to the drawer's figure when it arrives:
 *  counter money on a credit bill is posted as cash for a client, not at all
 *  without one (process_sale). */
const cashOfNew = (p, paid) => (method(p.p_payment_method) === 'CASH' || (method(p.p_payment_method) === 'CREDIT' && p.p_shop_id) ? paid : 0);

/** What a change adds to it, against the bill `row` the page has read. A bill
 *  that comes from or goes to another day is not worked out: 0. */
const cashOfChange = (p, row, date) => {
  if (!row || day(p.p_date) !== date) return 0;
  const was = method(row.paymentMethod);
  const paidBefore = taken(Number(row.totalAmount) || 0, row.paidAmount ?? row.totalAmount);
  const total = Number(p.p_total_amount) || 0;
  const now = method(p.p_payment_method) === 'CASH' ? taken(total, p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? total : paidBefore)) : 0;
  const before = was === 'CASH' || (was === 'CREDIT' && method(p.p_payment_method) === 'CASH') ? paidBefore : 0;
  return addUp(now, -before);
};

/**
 *   bills    the bills, then the changes, each the oldest first; ids: theirs
 *            [{ id, refused, total, taken, cash }]
 *   waiting  { count, total, taken }  bills that will be sent by themselves
 *   refused  { count, total, taken }  bills the server refused for good (FAILED)
 *   changes  { waiting, refused }     how many bills already there have one
 *   cash     { waiting, refused, of } cash in the drawer that is not in the
 *            day's figures; null when there is none
 *
 * A bill counts when it is of the day and may be of the store (one that names
 * no store may be), and `onServer` (the day's bills the page has read) does not
 * have it: one whose answer was lost can be in both places. What was taken
 * follows process_sale. Throws when the queue cannot be read: that is not "none".
 */
export async function billsNotSent(tenantId, { date, store = ALL_STORES, onServer = [] }) {
  const rows = new Map(onServer.map((s) => [s.id, s]));
  const owner = getActiveOwner();
  const ops = !tenantId || !outboxEnabled() ? []
    : (await readAllOpsStrict()).filter((op) => opBelongsTo(op, owner) && op.payload?.p_tenant_id === tenantId && op.payload.p_id);
  const elsewhere = (place) => store !== ALL_STORES && place && place !== store;
  const edits = new Map();
  for (const op of ops) if (op.table === 'edit_sale') edits.set(op.payload.p_id, [...(edits.get(op.payload.p_id) || []), op]);
  // Changed before it was sent: what is sent last counts.
  const lastSent = (id) => (edits.get(id) || []).filter((o) => o.status !== 'FAILED').at(-1);

  const bills = [];
  for (const op of ops) {
    if (op.table !== 'process_sale' || rows.has(op.payload.p_id)) continue;
    const p = lastSent(op.payload.p_id)?.payload || op.payload;
    edits.delete(op.payload.p_id);
    if (day(p.p_date) !== date || elsewhere(op.payload.p_location_id)) continue;
    const total = Number(p.p_total_amount) || 0;
    const paid = taken(total, p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? total : 0));
    bills.push({ id: p.p_id, refused: op.status === 'FAILED', total, taken: paid, cash: cashOfNew(p, paid) });
  }
  const changes = [];
  for (const [id, list] of edits) {
    const op = lastSent(id) || list.at(-1);
    const row = rows.get(id);
    if ((!row && day(op.payload.p_date) !== date) || elsewhere(row?.location_id)) continue;
    changes.push({ id: `change ${id}`, refused: op.status === 'FAILED', total: Number(op.payload.p_total_amount) || 0, cash: cashOfChange(op.payload, row, date) });
  }

  const all = [...bills, ...changes];
  const waitingCash = Math.max(0, addUp(...all.filter((b) => !b.refused).map((b) => b.cash)));
  // A refused change that would take cash off never does.
  const refusedCash = addUp(...all.filter((b) => b.refused).map((b) => Math.max(0, b.cash)));
  const of = `${bills.length ? 'bill' : 'change'}${(bills.length || changes.length) === 1 ? '' : 's'}`;
  return {
    bills: all, ids: all.map((b) => b.id),
    waiting: part(bills.filter((b) => !b.refused)), refused: part(bills.filter((b) => b.refused)),
    changes: { waiting: changes.filter((b) => !b.refused).length, refused: changes.filter((b) => b.refused).length },
    cash: waitingCash + refusedCash > 0 ? { waiting: waitingCash, refused: refusedCash, of } : null,
  };
}
