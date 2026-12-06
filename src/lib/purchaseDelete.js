/**
 * Delete a purchase bill, or one line of it: what it does and whether it can
 * go now. Pure: nothing here reads or writes.
 *
 * The server decides (delete_purchase, 20270136). These rules only keep the
 * screens from offering what it will refuse, in the same words. The figures
 * are display only.
 *
 * A bill's own money is what it paid at the counter (paid_amount, clamped to
 * the line total): that cash OUT is withdrawn with it. Every supplier payment
 * recorded against a line (supplier_payments.purchase_id) is a separate record
 * and has to be deleted first.
 */

const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
const isCredit = (t) => ['CREDIT', 'UDHAAR', 'POST-CAPITAL'].includes(String(t || '').toUpperCase());
const totalOf = (l) => num(l?.total_amount ?? l?.total_cost);
// What the line paid when it was bought: process_purchase's rule on the
// stored values (paid_amount clamped to the total; none stored: 0 on credit,
// the total otherwise).
const paidOf = (l) => {
  const t = totalOf(l);
  if (l?.paid_amount !== null && l?.paid_amount !== undefined && l?.paid_amount !== '') {
    return Math.max(0, Math.min(num(l.paid_amount), t));
  }
  return isCredit(l?.payment_type) ? 0 : t;
};

export const PURCHASE_REASONS = {
  returned: 'Goods from this bill were returned to the supplier, so it cannot be deleted. A purchase return cannot be undone yet.',
  payments: (n, sum) => `${n} ${n === 1 ? 'payment' : 'payments'} of ${sum} to the supplier ${n === 1 ? 'is' : 'are'} recorded against this bill. Delete ${n === 1 ? 'it' : 'them'} first (Supplier, Payments), then delete the bill.`,
  noRights: 'Needs the Purchases edit permission. Ask the shop owner.',
  offline: 'Deleting a purchase needs the internet. Connect, then try again.',
};

/**
 *   bill      { id, lines: [purchases rows], supplier_name, date, bill_no }
 *   line      one purchases row to delete alone, or null for the whole bill
 *   payments  supplier_payments rows, returns: purchase_returns rows
 *   owed      what the shop owes the supplier now, when known (display only)
 *   fmt       money formatter for the payments reason
 */
export function purchaseDeleteFacts({ bill, line = null, payments = [], returns = [], owed = null,
  canEdit = true, hold = null, offline = false, fmt = (n) => String(n) } = {}) {
  const lines = line ? [line] : (bill?.lines || []);
  const ids = new Set(lines.map((l) => l.id));
  const total = lines.reduce((s, l) => s + totalOf(l), 0);
  const products = new Set(lines.map((l) => l.linked_product_id).filter(Boolean)).size;
  const pieces = lines.reduce((s, l) => s + (l.linked_product_id ? num(l.quantity) : 0), 0);
  const credit = lines.every((l) => isCredit(l.payment_type));
  // What the lines still add to the supplier's balance (any payment type).
  const owedDrop = lines.reduce((s, l) => s + Math.max(0, totalOf(l) - paidOf(l)), 0);
  // Money the bill paid at the counter, taken back out of the cash book / bank.
  const cashBack = lines.reduce((s, l) => s + paidOf(l), 0);

  const others = (payments || []).filter((p) => !p.deleted_at && ids.has(p.purchase_id));
  const hasReturn = (returns || []).some((r) => !r.deleted_at && ids.has(r.purchase_id));
  const reason = hasReturn ? PURCHASE_REASONS.returned
    : others.length ? PURCHASE_REASONS.payments(others.length, fmt(others.reduce((s, p) => s + num(p.amount), 0)))
      : !canEdit ? PURCHASE_REASONS.noRights
        : hold?.held ? hold.reason
          : offline ? PURCHASE_REASONS.offline : '';

  const known = owed !== null && owed !== undefined && Number.isFinite(Number(owed));
  return {
    lines, total, products, pieces, credit, owedDrop, cashBack, reason,
    wholeBill: !line || (bill?.lines || []).length <= 1,
    before: known ? Number(owed) : null,
    after: known ? Math.round((Number(owed) - owedDrop) * 100) / 100 : null,
  };
}
