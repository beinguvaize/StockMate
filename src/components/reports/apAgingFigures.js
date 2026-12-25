import { supplierOf, sharedNames } from '../../lib/supplierMatch';
import { parseLocalDate } from '../../lib/utils';
import { daysBetween, getAgingBucket, AGING_BUCKETS, round2 } from '../../utils/financialCalculations';

/**
 * What AP ageing ages on one bill line: what is still unpaid on it, not the
 * whole bill. A credit bill part-paid at the counter or settled later by a
 * supplier payment carries that in paid_amount (settle_purchase_payment keeps
 * it in step), so the unpaid part is total less paid. A fully paid line ages
 * nothing and drops out of the report.
 *
 * It used to age total_amount, so a credit bill paid off last week still sat
 * in "61-90 days" at its full value.
 */
export const billOutstanding = (p) =>
  Math.max(0, (Number(p?.total_amount) || 0) - (Number(p?.paid_amount) || 0));

/** Below this a line is settled (rounding paise). */
export const SETTLED = 0.01;

// Default supplier payment terms (days). Matches industry-standard net-30.
// If the project later adds a per-supplier `payment_terms_days` column, swap
// this constant for `supplier.payment_terms_days ?? DEFAULT_PAYMENT_TERMS_DAYS`.
export const DEFAULT_PAYMENT_TERMS_DAYS = 30;

// Which `payment_type` values indicate an unpaid (credit) purchase.
// Case-insensitive check below handles `Credit`, `CREDIT`, `credit`, etc.
const CREDIT_VALUES = new Set(['credit', 'on_credit', 'unpaid', 'due']);

const isCreditPurchase = (p) => {
  const t = (p.payment_type || '').toString().trim().toLowerCase();
  if (!t) return false;
  return CREDIT_VALUES.has(t);
};

/** The name a bill is listed under, and the key its supplier's row is added up by. */
export function supplierLabel(p, supplier, shared) {
  const name = supplier?.name || p.supplier_name || 'Unknown Supplier';
  if (supplier || p.supplier_id) return { supplier_name: name, supplier_key: supplier?.id || p.supplier_id };
  return { supplier_name: shared.has(name) ? `${name} (bill does not say which one)` : name, supplier_key: `name:${name}` };
}

/** Every credit bill that still owes something, aged from its implied due date. `supplier_key` tells suppliers with one name apart. */
export function ageCreditBills(purchases, suppliers, now = new Date()) {
  if (!purchases || !purchases.length) return { rows: [], bucketTotals: {}, total: 0 };

  const shared = sharedNames(suppliers);
  const rows = purchases
    .filter(isCreditPurchase)
    // Only what is still unpaid is aged; a settled bill drops out.
    .filter((p) => billOutstanding(p) > SETTLED)
    .map((p) => {
      const supplier = supplierOf(p, suppliers, shared);
      const purchaseDate = p.date;
      const parsed = purchaseDate ? parseLocalDate(purchaseDate) : null;
      const impliedDue = parsed && !isNaN(parsed.getTime())
        ? new Date(parsed.getTime() + DEFAULT_PAYMENT_TERMS_DAYS * 86400000)
        : null;
      const daysOverdue = impliedDue ? daysBetween(impliedDue, now) : null;
      const bucket = getAgingBucket(daysOverdue);
      const amount = billOutstanding(p);

      return {
        id: p.id,
        bill_ref: (p.id || '').slice(0, 8).toUpperCase(),
        ...supplierLabel(p, supplier, shared),
        phone: supplier?.phone || '',
        date: purchaseDate,
        due_date: impliedDue ? impliedDue.toISOString().split('T')[0] : null,
        days_overdue: daysOverdue && daysOverdue > 0 ? daysOverdue : 0,
        bucket,
        amount: round2(amount),
        product_hint: p.notes || p.supplier_name || '',
      };
    });

  const bucketTotals = AGING_BUCKETS.reduce((acc, b) => ({ ...acc, [b]: 0 }), {});
  let total = 0;
  rows.forEach((r) => {
    bucketTotals[r.bucket] = (bucketTotals[r.bucket] || 0) + r.amount;
    total += r.amount;
  });

  return { rows, bucketTotals, total };
}

/** Those bills added up by supplier, one named row each, biggest first. */
export function bySupplierName(rows) {
  const bySupplier = {};
  rows.forEach((r) => {
    const key = r.supplier_key;
    if (!bySupplier[key]) {
      bySupplier[key] = {
        supplier_key: key,
        supplier_name: r.supplier_name,
        phone: r.phone,
        total: 0,
        CURRENT: 0, '1-30': 0, '31-60': 0, '61-90': 0, '91-120': 0, '120+': 0,
      };
    }
    bySupplier[key][r.bucket] += r.amount;
    bySupplier[key].total += r.amount;
  });
  return Object.values(bySupplier).sort((a, b) => b.total - a.total);
}
