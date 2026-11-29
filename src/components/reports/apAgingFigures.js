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
