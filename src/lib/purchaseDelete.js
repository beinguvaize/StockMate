/**
 * Delete a purchase bill, or one line of it: what it does and whether it can
 * go now. Pure: nothing here reads or writes.
 *
 * The server decides (delete_purchase, 20270105_d). These rules only keep the
 * screens from offering what it will refuse, in the same words. The figures
 * are display only.
 *
 * A bill's own money is the money it recorded itself: a paid-now line's cash
 * OUT, and a credit line's <line>-PAY ("Paid with the bill") or <line>-REST
 * rows. Every other supplier payment or credit-note offset against a line is
 * the shopkeeper's own record: it has to be deleted first.
 */

const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
const isCredit = (t) => ['CREDIT', 'UDHAAR', 'POST-CAPITAL'].includes(String(t || '').toUpperCase());
const owedOf = (l) => num(l?.amount_owed ?? l?.total_amount ?? l?.total_cost);

/** A bill's own payment row for a line (written with it, withdrawn with it). */
export const isOwnPayment = (p) => {
  const pid = String(p?.purchase_id || '');
  const id = String(p?.id || '');
  return !!pid && (id === `${pid}-PAY` || id.startsWith(`${pid}-REST`));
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
  const total = lines.reduce((s, l) => s + owedOf(l), 0);
  const products = new Set(lines.map((l) => l.linked_product_id).filter(Boolean)).size;
  const pieces = lines.reduce((s, l) => s + (l.linked_product_id ? num(l.quantity) : 0), 0);
  const credit = lines.every((l) => isCredit(l.payment_type));
  // What the credit lines still add to the supplier's balance.
  const owedDrop = lines.filter((l) => isCredit(l.payment_type))
    .reduce((s, l) => s + Math.max(0, owedOf(l) - num(l.paid_amount)), 0);
  // Money the bill moved itself, taken back out of the cash book / bank.
  const cashBack = lines.reduce((s, l) => s + (isCredit(l.payment_type) ? Math.min(num(l.paid_amount), owedOf(l)) : owedOf(l)), 0);

  const others = (payments || []).filter((p) => !p.deleted_at && ids.has(p.purchase_id) && !isOwnPayment(p));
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
