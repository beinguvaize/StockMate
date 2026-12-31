/**
 * The bills of one day that are still in this browser's queue when the day is
 * being closed. The queue is only read, in the order it is sent, and only this
 * shop's part of it: what the header counts. The day's figures are the server's, so a closing made
 * now would be without these bills.
 */
import { getActiveOwner, opBelongsTo, readAllOpsStrict } from './offline/outbox';
import { outboxEnabled } from './offline/mode';
import { ALL_STORES } from './dayBookView';
import { addUp } from './dayBook';

/** Both kinds of `bills`: how many, their totals, and what was taken on them. */
const part = (bills) => ({ count: bills.length, total: addUp(...bills.map((b) => b.total)), taken: addUp(...bills.map((b) => b.taken)) });

/**
 *   bills    [{ id, refused, total, taken }], the oldest first; ids: theirs
 *   waiting  { count, total, taken }  will be sent by themselves
 *   refused  { count, total, taken }  the server refused them for good (FAILED)
 *
 * A bill counts when it is of the day and may be of the store (one that names
 * no store may be), and `onServer` (the ids the page has read) does not have
 * it: one whose answer was lost can be in both places. What was taken follows
 * process_sale. Throws when the queue cannot be read: that is not "none".
 */
export async function billsNotSent(tenantId, { date, store = ALL_STORES, onServer = [] }) {
  if (!tenantId || !outboxEnabled()) return { bills: [], ids: [], waiting: part([]), refused: part([]) };
  const has = new Set(onServer);
  const owner = getActiveOwner();
  const ops = (await readAllOpsStrict()).filter((op) => opBelongsTo(op, owner) && op.payload?.p_tenant_id === tenantId && op.payload.p_id && !has.has(op.payload.p_id));
  const bills = [];
  for (const op of ops.filter((o) => o.table === 'process_sale')) {
    // Changed before it was sent: what is sent last counts.
    const p = ops.filter((o) => o.table === 'edit_sale' && o.payload.p_id === op.payload.p_id && o.status !== 'FAILED').at(-1)?.payload || op.payload;
    const place = op.payload.p_location_id;
    if (String(p.p_date || '').slice(0, 10) !== date || (store !== ALL_STORES && place && place !== store)) continue;
    const total = Number(p.p_total_amount) || 0;
    const paid = p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? total : 0);
    bills.push({ id: p.p_id, refused: op.status === 'FAILED', total, taken: Math.min(total, Math.max(0, Number(paid) || 0)) });
  }
  return { bills, ids: bills.map((b) => b.id), waiting: part(bills.filter((b) => !b.refused)), refused: part(bills.filter((b) => b.refused)) };
}
