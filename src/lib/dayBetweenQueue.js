/**
 * What this browser's queue still holds of the days between the last close and
 * the day on screen: days nobody closed. The queue is only read, as in
 * dayCloseQueue. Two questions:
 *   waiting   what an opening carried over those days would be without
 *   refused   what the server refused of them, which no later close would name
 */
import { getActiveOwner, opBelongsTo, readAllOpsStrict } from './offline/outbox';
import { outboxEnabled } from './offline/mode';
import { ALL_STORES, dayLabel, shiftDay } from './dayBookView';
import { addUp } from './dayBook';
import { asSent, billsOf, cashOfNew, day, method, taken } from './dayCloseQueue';

/** Move no money of a day. Anything else counts as money, also a kind added later. */
const NO_MONEY = new Set(['products', 'suppliers', 'clients', 'users', 'estimates', 'accounts', 'adjust_inventory_atomic', 'purchases', 'sales']);
const NAMES = {
  process_sale: ['bill', 'bills'],
  settle_client_payment: ['collection', 'collections'], settle_sale_payment: ['collection', 'collections'],
  process_purchase: ['purchase', 'purchases'],
  settle_purchase_payment: ['supplier payment', 'supplier payments'], settle_supplier_payment: ['supplier payment', 'supplier payments'],
  expenses: ['expense', 'expenses'],
  edit_sale: ['bill change', 'bill changes'], delete_client_payment: ['collection change', 'collection changes'],
  account_transactions: ['cash or bank entry', 'cash or bank entries'],
};
const nameOf = (table) => NAMES[table] || ['entry', 'entries'];
const listed = (parts) => (parts.length < 2 ? parts[0] || null : `${parts.slice(0, -1).join(', ')} and ${parts.at(-1)}`);

/** What a refused entry was worth, and the cash it put in the drawer (below 0:
 *  took out), as the server would have posted it. Null: not one of these. */
function worth({ table, type, payload: p }, billMethod) {
  const paid = Number(p.p_amount) || 0;
  const cash = (v) => (method(p.p_method) === 'CASH' ? v : 0);
  const total = Number(p.p_total_amount) || 0;
  switch (table) {
    case 'process_sale': return [total, cashOfNew(p, taken(total, p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? total : 0)))];
    case 'settle_client_payment': return [paid, cash(paid)];
    case 'settle_sale_payment': return [paid, billMethod === 'CREDIT' ? 0 : cash(paid)];
    case 'settle_purchase_payment': case 'settle_supplier_payment': return [paid, -cash(paid)];
    case 'process_purchase': {
      const how = method(p.p_payment_type);
      const now = taken(total, p.p_paid_amount ?? (how === 'CREDIT' ? 0 : total));
      return [total, how === 'CASH' || how === 'CREDIT' ? -now : 0];
    }
    case 'expenses': return type === 'insert' ? [Number(p.amount) || 0, method(p.payment_method) === 'CASH' ? -(Number(p.amount) || 0) : 0] : null;
    default: return null;
  }
}

/**
 *   after, before  the last closed day and the day on screen, both left out;
 *                  no `after`: no day was closed yet
 *   sales          the bills of those days the page has read
 * { waiting: words or null, refused: [{ name, date, total, cash }], oldest first }
 * Throws when the queue cannot be read: that is not "none".
 */
export async function queuedBetween(tenantId, { after = null, before, store = ALL_STORES, sales = [] }) {
  if (!tenantId || !outboxEnabled() || (after && shiftDay(after, 1) >= before)) return { waiting: null, refused: [] };
  const owner = getActiveOwner();
  const first = (p) => (Array.isArray(p) ? p[0] : p) || {}; // a transfer is two rows
  const ops = (await readAllOpsStrict()).map((op) => ({ ...op, payload: first(op.payload) }))
    .filter(({ table, payload: p, ...op }) => !NO_MONEY.has(table) && opBelongsTo({ ...op, payload: p }, owner)
      && (p.p_tenant_id || p.tenant_id || tenantId) === tenantId);
  const read = new Map(sales.map((s) => [s.id, s]));
  const bills = new Map(ops.filter((op) => op.table === 'process_sale').map((op) => [op.payload.p_id, op]));
  const billRefused = (id) => bills.get(id)?.status === 'FAILED' && !read.has(id);
  const on = (d) => d < before && (!after || d > after);
  const place = (p) => p.p_location_id || p.location_id;

  const names = new Map();
  const refused = [];
  for (const op of ops) {
    const { table } = op;
    let p = op.payload;
    if (store !== ALL_STORES && place(p) && place(p) !== store) continue;
    if (table === 'process_sale' && read.has(p.p_id)) continue; // its answer was lost
    const collection = table === 'settle_client_payment' || table === 'settle_sale_payment';
    if (table === 'edit_sale' && billRefused(p.p_id)) continue; // goes nowhere without its bill
    if (table === 'process_sale' && billRefused(p.p_id)) p = asSent(op, ops.filter((o) => o.table === 'edit_sale' && o.payload.p_id === p.p_id));
    const date = day(p.p_date || p.date);
    if (op.status === 'FAILED' || (collection && billsOf(p).some(billRefused))) {
      const bill = bills.get(p.p_sale_id)?.payload;
      const is = date && on(date) && worth({ ...op, payload: p }, method(bill ? bill.p_payment_method : read.get(p.p_sale_id)?.paymentMethod));
      if (is) refused.push({ name: nameOf(table), date, total: is[0], cash: is[1] });
      continue;
    }
    // One that says no date can be of any of those days; a change can take a bill out of them.
    if (date && !on(date) && !(table === 'edit_sale' && read.has(p.p_id))) continue;
    const [one, more] = nameOf(table);
    names.set(one, { n: (names.get(one)?.n || 0) + 1, more });
  }
  refused.sort((a, b) => (a.date < b.date ? -1 : a.date > b.date ? 1 : 0));
  return { waiting: listed([...names].map(([one, { n, more }]) => `${n} ${n === 1 ? one : more}`)), refused };
}

/**
 * The words where the cash is counted, for `refused` of queuedBetween; null for
 * none. The entry goes to its own day when it is sent again, by hand or by any
 * later sync, and the opening of the day being closed does not follow.
 *   kept     the server adds it to the next open day itself (20270316). So neither
 *            the opening nor the count may have its cash. False, an older server:
 *            the opening has to have it, and then the drawer is counted as it is.
 *            Null, not known: only the entries are named.
 *   opening  the day's own
 *   carried  the cash carried into it, which cannot have the refused; null: none
 */
export function refusedBetweenWords(refused, { opening, carried, kept, money }) {
  if (!refused?.length) return null;
  const groups = new Map();
  for (const e of refused) {
    const key = `${e.date}|${e.name[0]}`;
    groups.set(key, [...(groups.get(key) || []), e]);
  }
  const list = listed([...groups.values()].map((g) =>
    `${g.length} ${g.length === 1 ? g[0].name[0] : g[0].name[1]} of ${money(addUp(...g.map((e) => e.total)))}${g.length > 1 ? ' in all' : ''} (${dayLabel(g[0].date, { year: false })})`));
  const start = `The server refused ${list}, of ${new Set(refused.map((e) => e.date)).size > 1 ? 'days' : 'a day'} nobody closed.`;
  const net = addUp(...refused.map((e) => e.cash));
  if (net === 0 || kept == null) return start;
  const [its, it, goes] = refused.length > 1 ? ['Their', 'They', 'go to their own days'] : ['Its', 'It', 'goes to its own day'];
  const has = carried === null ? null : addUp(carried, net) === addUp(opening) ? true : addUp(carried) === addUp(opening) ? false : null;
  if (kept) {
    const off = `press Cancel, ${net > 0 ? `take ${money(net)} off` : `add ${money(-net)} to`} the opening and save it, then close.`;
    const first = has ? `${its} cash is in this day's opening already: ${off}`
      : has === false ? `${its} cash is not in this day's opening.` : `If this day's opening was counted with ${its.toLowerCase()} cash, ${off}`;
    return `${start} ${first} ${net > 0 ? `Do not count the ${money(net)} cash` : `Count the ${money(-net)} paid out as if it were still there`}: `
      + `once sent again, it is ${net > 0 ? 'added to' : 'taken off'} the next day by itself.`;
  }
  const put = net > 0 ? `add ${money(net)} to` : `take ${money(-net)} off`;
  const later = `${it} ${goes} when sent again.`;
  if (has) return `${start} ${its} cash is in this day's opening already: count the drawer as it is. ${later}`;
  if (has === false) return `${start} ${its} cash is not in this day's opening. Press Cancel, ${put} the opening and save it, then close. ${later}`;
  return `${start} If this day's opening was counted in the drawer, count it now as it is. If not, press Cancel, ${put} the opening and save it, then close. ${later}`;
}
