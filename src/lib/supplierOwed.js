/**
 * What the shop owes each supplier: ONE figure for the whole web app.
 *
 * The single truth is the supplier ledger's closing balance (owner approved):
 * every bill, less what was paid at the bill and every later payment, less
 * debit notes (purchase returns), less money paid on account. The Supplier
 * ledger page, the Suppliers list, the supplier panel and the Dashboard's
 * "You owe" / "You owe most" all read it from here, so no two screens can
 * disagree. Display only; nothing here writes.
 *
 * The ledger is built exactly as the ledger page always built it
 * (supplierLedgerFor below, buildSupplierLedger in lib/bills):
 *   · purchases and returns belong to a supplier by supplier_id, or, on older
 *     rows with no id, by a name no other supplier has (lib/supplierMatch);
 *   · payments the same, leaving out soft-deleted (spent) advances;
 *   · a payment with no purchase_id is money on account.
 *
 * A closing balance above 0 is owed; below 0 is an advance with the supplier.
 */
import { groupPurchasesIntoBills, buildSupplierLedger } from './bills';
import { belongsTo, sharedNames } from './supplierMatch';
import { waitingForSupplier } from './waitingSupplierPayments';

export const purchaseTotal = (p) => Number(p?.total_amount ?? p?.total_cost ?? 0);
export const purchasePaid = (p) => Number(p?.paid_amount ?? 0);

const newestFirst = (a, b) => (b.date > a.date ? 1 : b.date < a.date ? -1 : 0);

/**
 * One supplier's ledger, as the Supplier ledger page shows it.
 * Returns the rows behind it and `closing`, the balance across all history.
 * `shared` is sharedNames of the whole supplier list (lib/supplierMatch).
 */
export function supplierLedgerFor(supplier, { purchases = [], purchaseReturns = [], supplierPayments = [] } = {}, shared = new Set()) {
  if (!supplier) {
    return { supplierPurchases: [], supplierReturns: [], payments: [], onAccountPayments: [], bills: [], rows: [], closing: 0 };
  }
  const supplierPurchases = (purchases || []).filter((p) => belongsTo(supplier, p, shared)).sort(newestFirst);
  const supplierReturns = (purchaseReturns || []).filter((r) => belongsTo(supplier, r, shared)).sort(newestFirst);
  // Spent advances are soft-deleted and replaced by allocation rows; the
  // offline cache can still hold one, and counting both would credit the
  // same money twice.
  const payments = (supplierPayments || [])
    .filter((p) => !p.deleted_at)
    .filter((p) => belongsTo(supplier, p, shared))
    .sort(newestFirst);
  const onAccountPayments = payments.filter((p) => !p.purchase_id);
  const bills = groupPurchasesIntoBills(supplierPurchases);
  const rows = buildSupplierLedger({ bills, payments, returns: supplierReturns, onAccountPayments });
  const closing = rows.length ? rows[rows.length - 1].balance : 0;
  return { supplierPurchases, supplierReturns, payments, onAccountPayments, bills, rows, closing };
}

/** The ledger closing balance split into owed (> 0) and advance (< 0). */
export const owedFromClosing = (closing) => {
  const c = Number(closing) || 0;
  return { closing: c, owed: Math.max(0, c), advance: Math.max(0, -c) };
};

/** Owed without the payments that wait to be sent from this computer. An advance is the server's figure. */
export const owedWithoutWaiting = (closing, waits = 0) => {
  const f = owedFromClosing(closing);
  return waits > 0 ? { ...f, owed: Math.round(Math.max(0, f.owed - waits) * 100) / 100, waiting: waits } : f;
};

/** Map of supplier id -> { closing, owed, advance }, and { waiting } when a payment waits, for every supplier given. */
export function owedBySupplier(suppliers = [], data = {}) {
  const by = new Map();
  const shared = sharedNames(suppliers);
  (suppliers || []).forEach((s) => by.set(s.id, owedWithoutWaiting(supplierLedgerFor(s, data, shared).closing, waitingForSupplier(data.waitingPayments, s.id))));
  return by;
}

/**
 * The "You owe" total and the suppliers owed, largest first.
 * A supplier counts as owed above 0.01, as on the Suppliers list.
 */
export function supplierOwedSummary(suppliers = [], data = {}) {
  const by = owedBySupplier(suppliers, data);
  let total = 0, advance = 0, waiting = 0;
  const owing = [];
  (suppliers || []).forEach((s) => {
    const f = by.get(s.id);
    total += f.owed;
    advance += f.advance;
    waiting += f.waiting || 0;
    if (f.owed > 0.01) owing.push({ id: s.id, name: s.name, owed: f.owed });
  });
  owing.sort((a, b) => b.owed - a.owed);
  return { total, advance, ...(waiting ? { waiting } : {}), count: owing.length, owing };
}
