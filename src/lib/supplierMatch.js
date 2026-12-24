/**
 * Which supplier a purchase, return or payment row belongs to: one rule for the
 * Suppliers list, the supplier ledger, "You owe" and supplier ageing.
 *
 *   · a row with a supplier_id belongs to that supplier and to nobody else;
 *   · an older row with no supplier_id goes by its name, but only when exactly
 *     one supplier has that name. When two share it nobody can tell whose it is,
 *     so it is put under neither and the pages say so (unplacedRows).
 *
 * The name used to count for every row, so two suppliers with the same name each
 * showed the other's bills, with a Pay button that recorded the money under the
 * wrong one.
 */

/** The names two or more suppliers share. */
export function sharedNames(suppliers = []) {
  const seen = new Set();
  const shared = new Set();
  (suppliers || []).forEach(({ name }) => { if (seen.has(name)) shared.add(name); seen.add(name); });
  return shared;
}

/** @param shared  sharedNames of the whole supplier list */
export const belongsTo = (supplier, row, shared) => (row.supplier_id
  ? row.supplier_id === supplier.id
  : !!row.supplier_name && row.supplier_name === supplier.name && !shared.has(supplier.name));

export const supplierOf = (row, suppliers, shared) => (suppliers || []).find((s) => belongsTo(s, row, shared)) || null;

/** Purchase rows that name a shared supplier name and no id: [{ name, count, unpaid }]. */
export function unplacedRows(purchases, suppliers) {
  const shared = sharedNames(suppliers);
  const by = new Map();
  (purchases || []).forEach((p) => {
    if (p.supplier_id || !shared.has(p.supplier_name)) return;
    const o = by.get(p.supplier_name) || { name: p.supplier_name, count: 0, unpaid: 0 };
    o.count += 1;
    o.unpaid += Math.max(0, Number(p.total_amount ?? p.total_cost ?? 0) - Number(p.paid_amount ?? 0));
    by.set(p.supplier_name, o);
  });
  return [...by.values()].map((o) => ({ ...o, unpaid: Math.round(o.unpaid * 100) / 100 }));
}
