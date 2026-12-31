/**
 * What the Suppliers page shows, worked out in one place (web redesign,
 * approved mockups suppliers-01 … 14).
 *
 * Nothing here is a new money rule:
 *   · what a supplier is owed is lib/supplierOwed.js: the supplier ledger's
 *     closing balance, the same function the Dashboard and the ledger read;
 *   · when a bill falls due is the Purchases register's rule (decorateBills in
 *     pages/purchases/lib/register.js: a credit bill falls due after its terms,
 *     else the supplier's credit days, else 30; a cash bill on the bill date);
 *   · the tiles are the figures the page showed before the redesign, moved
 *     here so they are tested.
 *
 * Every figure keeps the source it had. The list's "You owe" and the due-date
 * bar can differ (the bar adds up unpaid BILLS, the ledger also takes off
 * advances, on-account money and debit notes); when they do the screen says
 * so rather than pick one.
 *
 * Pure functions, no React. `today` is 'YYYY-MM-DD' in the shop's time zone.
 */
import { owedBySupplier, purchaseTotal, purchasePaid } from './supplierOwed';
import { supplierOf, sharedNames } from './supplierMatch';
import { groupPurchasesIntoBills } from './bills';
import { waitingByLine, withWaiting } from './waitingSupplierPayments';
import { decorateBills, daysBetween, fmtDate } from '../pages/purchases/lib/register';

const DAY = 86400000;
const daysSince = (d, now = Date.now()) => (d ? Math.floor((now - new Date(d).getTime()) / DAY) : null);

/**
 * Every bill (one per physical bill, as the ledger and Purchases group them)
 * with the register's due date and state, and the supplier it belongs to.
 */
export function decoratedSupplierBills({ suppliers = [], purchases = [], payments = [], waitingPayments = [], today }) {
  const bills = withWaiting(decorateBills(groupPurchasesIntoBills(purchases || []), {
    suppliers: suppliers || [], payments: payments || [], today,
  }), waitingByLine(purchases || [], waitingPayments, payments), waitingPayments);
  const shared = sharedNames(suppliers);
  return bills.map((b) => {
    const sup = supplierOf(b, suppliers, shared);
    return { ...b, supplierKey: sup?.id || null };
  });
}

/** An unpaid bill: owing something and not cancelled. */
export const isOpenBill = (b) => b.state !== 'paid' && b.state !== 'cancelled';

/** How many of a supplier's bills are unpaid, and how much is unpaid on them. An advance does not hide them. */
export const unpaidBillsOf = (row) => {
  const open = row?._due?.open || [];
  return { count: open.length, unpaid: Math.round(open.reduce((s, b) => s + b.due, 0) * 100) / 100 };
};

/**
 * Unpaid bills whose supplier is not on the list (removed, or never on it): [{ name, count, unpaid }].
 * No supplier's figures hold them, a supplier added again under the same name
 * included, so the pages say so. Bills that only carry a name two suppliers
 * share are unplacedRows (lib/supplierMatch).
 */
export function goneSupplierBills(decorated = [], suppliers = []) {
  const shared = sharedNames(suppliers);
  const by = new Map();
  for (const b of decorated) {
    if (b.supplierKey || !isOpenBill(b) || !(b.supplier_id || (b.supplier_name && !shared.has(b.supplier_name)))) continue;
    const name = b.supplier_name || 'an unnamed supplier';
    const o = by.get(name) || { name, count: 0, unpaid: 0 };
    o.count += 1;
    o.unpaid = Math.round((o.unpaid + b.due) * 100) / 100;
    by.set(name, o);
  }
  return [...by.values()].sort((a, b) => b.unpaid - a.unpaid);
}

/**
 * The status pill a bill carries, in the Purchases register's words:
 * Overdue 9d (red), Part paid (amber), Due in 6d (grey), Paid (green).
 */
export function billPill(b) {
  if (!b) return null;
  if (b.state === 'cancelled') return { tone: 'neutral', text: 'Cancelled' };
  if (b.state === 'paid') return { tone: 'good', text: 'Paid' };
  if (b.state === 'waiting') return { tone: 'warn', text: 'Waiting to send' };
  if (b.state === 'over') return { tone: 'bad', text: `Overdue ${-b.dleft}d` };
  if (b.state === 'part') return { tone: 'warn', text: 'Part paid' };
  if (b.dleft === 0) return { tone: 'neutral', text: 'Due today' };
  return { tone: 'neutral', text: `Due in ${b.dleft}d` };
}

/**
 * The due-date bar over the list: unpaid bills banded the way the Purchases
 * register bands them -- Overdue, Due in 7 days, Due later. Only bills of
 * suppliers on the list count.
 */
export function dueBands(bills = []) {
  const out = {
    over: { amount: 0, count: 0 },
    week: { amount: 0, count: 0 },
    later: { amount: 0, count: 0 },
    total: 0,
  };
  for (const b of bills) {
    if (!b.supplierKey || !isOpenBill(b)) continue;
    const band = b.state === 'over' ? out.over : b.dleft <= 7 ? out.week : out.later;
    band.amount += b.due;
    band.count += 1;
    out.total += b.due;
  }
  for (const k of ['over', 'week', 'later']) out[k].amount = Math.round(out[k].amount * 100) / 100;
  out.total = Math.round(out.total * 100) / 100;
  return out;
}

/**
 * One supplier's due picture: the oldest unpaid bill and its pill, how many
 * bills are unpaid, and whether any is overdue.
 */
export function supplierDue(bills = []) {
  const open = bills.filter(isOpenBill).sort((a, b) => String(a.date).localeCompare(String(b.date)));
  const oldest = open[0] || null;
  const overdue = open.filter((b) => b.state === 'over');
  const worst = overdue.reduce((w, b) => (!w || b.dleft < w.dleft ? b : w), null);
  return {
    open,
    oldest,
    unpaidCount: open.length,
    overdue: overdue.length > 0,
    // The header pill names the most overdue bill; otherwise the oldest one.
    pill: billPill(worst || oldest),
  };
}

/**
 * The list rows. The figures are the ones the page showed before the
 * redesign, from the same rows and the same rule:
 *   _payable   what the list says is owed: the ledger closing balance above 0
 *              (lib/supplierOwed.js)
 *   _advance   the closing balance below 0: money sitting with the supplier
 *   billCount  purchase ROWS (one per product), as before -- see the report
 *   lastBill / oldestUnpaid  dates over purchase rows, as before
 * plus, read-only, the register's due state (`due`) for the new column.
 */
export function supplierRows({ suppliers = [], purchases = [], supplierPayments = [], purchaseReturns = [], decorated = [], waitingPayments = [] }) {
  const by = {};
  const byLine = waitingByLine(purchases || [], waitingPayments, supplierPayments);
  (suppliers || []).forEach((s) => {
    by[s.id] = { bills: [], payments: [], payable: 0, advance: 0, billCount: 0, lastBill: null, lastBillNo: null, oldestUnpaid: null, purchased: 0, decorated: [] };
  });

  const shared = sharedNames(suppliers);
  (purchases || []).forEach((p) => {
    const sup = supplierOf(p, suppliers, shared);
    if (!sup) return;
    const f = by[sup.id];
    const total = purchaseTotal(p);
    const due = Math.max(0, total - purchasePaid(p) - (byLine.get(p.id) || 0));
    f.bills.push({ ...p, _total: total, _due: due });
    f.billCount += 1;
    f.purchased += total;
    if (!f.lastBill || String(p.date) > String(f.lastBill)) { f.lastBill = p.date; f.lastBillNo = p.bill_no || null; }
    if (due > 0.01 && (!f.oldestUnpaid || String(p.date) < String(f.oldestUnpaid))) f.oldestUnpaid = p.date;
  });

  (supplierPayments || []).forEach((pay) => {
    const f = by[pay.supplier_id];
    if (f) f.payments.push(pay);
  });

  (decorated || []).forEach((b) => { if (b.supplierKey && by[b.supplierKey]) by[b.supplierKey].decorated.push(b); });

  const owed = owedBySupplier(suppliers, { purchases, purchaseReturns, supplierPayments, waitingPayments });
  owed.forEach((o, id) => { if (by[id]) { by[id].payable = o.owed; by[id].advance = o.advance; by[id].waiting = o.waiting; } });

  Object.values(by).forEach((f) => {
    f.bills.sort((a, b) => String(b.date).localeCompare(String(a.date)));
    f.payments.sort((a, b) => String(b.date ?? b.created_at).localeCompare(String(a.date ?? a.created_at)));
  });

  return (suppliers || []).map((s) => {
    const f = by[s.id];
    return {
      ...s,
      _f: f,
      _advance: f.advance || 0,
      _payable: f.payable || 0,
      _waiting: f.waiting || 0,   // payments to them that wait to be sent: off _payable already
      _due: supplierDue(f.decorated),
    };
  });
}

export const FILTERS = [
  { key: 'OWING', label: 'Owing' },
  { key: 'OVERDUE', label: 'Overdue' },
  { key: 'ALL', label: 'All' },
];

const inFilter = (r, filter) => {
  if (filter === 'OWING') return r._payable > 0.01 || r._waiting > 0.01;
  if (filter === 'OVERDUE') return r._due.overdue;
  return true;
};

/** Counts for the filter pills (before search). */
export const filterCounts = (rows = []) => Object.fromEntries(FILTERS.map((f) => [f.key, rows.filter((r) => inFilter(r, f.key)).length]));

/** Filter, search (name, contact, phone, GSTIN) and the fixed order: most owed first. */
export function visibleRows(rows = [], { filter = 'OWING', q = '' } = {}) {
  const term = String(q || '').trim().toLowerCase();
  return rows
    .filter((r) => inFilter(r, filter))
    .filter((r) => !term || [r.name, r.contact_person, r.phone, r.gstin].some((v) => String(v || '').toLowerCase().includes(term)))
    .sort((a, b) => b._payable - a._payable);
}

/** The four tiles, exactly as the page worked them out before. */
export function supplierKpis({ rows = [], suppliers = [], purchases = [], supplierPayments = [], now = new Date() }) {
  let payable = 0, owing = 0, advance = 0;
  rows.forEach((r) => {
    payable += r._payable;
    advance += r._advance || 0;
    if (r._payable > 0.01) owing += 1;
  });

  const monthStart = new Date(now); monthStart.setDate(1); monthStart.setHours(0, 0, 0, 0);
  const paidThisMonth = (supplierPayments || [])
    .filter((p) => new Date(p.date ?? p.created_at) >= monthStart)
    .reduce((s, p) => s + (Number(p.amount) || 0), 0);
  const purchasedThisMonth = (purchases || [])
    .filter((p) => new Date(p.date) >= monthStart)
    .reduce((s, p) => s + purchaseTotal(p), 0);
  const billsThisMonth = (purchases || []).filter((p) => new Date(p.date) >= monthStart).length;

  let oldest = null, oldestName = '', oldestDate = null;
  rows.forEach((r) => {
    const age = daysSince(r._f?.oldestUnpaid, now.getTime());
    if (age != null && (oldest == null || age > oldest)) { oldest = age; oldestName = r.name; oldestDate = r._f.oldestUnpaid; }
  });

  return {
    payable, owing, advance, supplierCount: (suppliers || []).length,
    paidThisMonth, paymentsRecorded: (supplierPayments || []).length,
    purchasedThisMonth, billsThisMonth, oldest, oldestName, oldestDate,
  };
}

/** "18 Nov" -- the register's short date. */
export const shortDay = (d) => (d ? fmtDate(d, { year: false }) : '—');

/** Days from `today` to a 'YYYY-MM-DD' date; negative when past. */
export const daysUntil = (d, today) => daysBetween(d, today);

/** Two initials for an avatar ("Demo Kirana Store" -> "DK"). */
export function initialsOf(name) {
  const w = String(name || '').trim().split(/\s+/).filter(Boolean);
  if (!w.length) return '–';
  return (w[0][0] + (w[1]?.[0] || '')).toUpperCase();
}

/** A GSTIN is 15 characters, as the bulk import checks. Empty is allowed. */
export const gstinError = (v) => {
  const s = String(v || '').trim();
  return !s || s.length === 15 ? null : 'Must be 15 characters';
};
