/**
 * The General Ledger report's journal for one purchase line, written to agree
 * with the server's gl_post_purchase_row (20261023_gl_posts_each_event_once):
 *
 *   Dr 1200 Inventory           total_amount - claimable GST
 *   Dr 1250 Input GST Receivable  claimable GST (20270165)
 *   Cr 1000 Cash & Bank         total_amount   paid now (CASH, BANK, UPI, ...)
 *   Cr 2000 Accounts Payable    total_amount   on credit
 *
 * "On credit" is the server's gl_is_credit_purchase: payment_type CREDIT,
 * UDHAAR or POST-CAPITAL, and a missing (null) payment_type counts as credit
 * too. An empty string does not (upper('') is not in the list), as on the server.
 * The report used to decide from payment_status / paid, which its read does
 * not load, so every purchase read as credit.
 *
 * Claimable GST (purchase_line_input_gst, 20270163; split in 20270165): a
 * line saved with a GST basis (prices_include_gst not null, i.e. its total
 * holds the GST) whose saved verdict itc_eligible is true, total above zero.
 * The amount is round(cgst + sgst + igst, 2), never more than the total.
 * Every other line debits the whole total to Inventory, as before.
 *
 * ONE rule (owner, 7 Dec 2026): the same amount is what the stock cost
 * leaves out (purchaseLineStockAmount), so Dr 1200 = quantity x unit cost +
 * round-off on every line.
 *
 * Money later paid against a credit bill is a supplier payment with its own
 * journal (Dr 2000 / Cr 1000); the bill's journal does not change.
 */

const GL_CREDIT_TYPES = new Set(['CREDIT', 'UDHAAR', 'POST-CAPITAL']);

/** gl_is_credit_purchase: upper(COALESCE(p_type, 'CREDIT')) IN (...). */
export const isGlCreditPurchase = (paymentType) =>
  GL_CREDIT_TYPES.has(String(paymentType ?? 'CREDIT').toUpperCase());

/** purchase_line_input_gst: the claimable GST on one line (0 when none). */
export function purchaseClaimableGst(p) {
  const total = Number(p?.total_amount ?? p?.amount) || 0;
  if (!(total > 0) || p?.itc_eligible !== true || p?.prices_include_gst == null) return 0;
  const tax = Math.round(((Number(p.cgst_amount) || 0) + (Number(p.sgst_amount) || 0) + (Number(p.igst_amount) || 0)) * 100) / 100;
  return Math.min(total, Math.max(0, tax));
}

/**
 * purchase_line_stock_amount: what a line's stock is costed on (divide by the
 * quantity for the unit cost). What was paid, less the round-off, less the
 * claimable GST: before GST exactly when the GST goes to 1250.
 */
export function purchaseLineStockAmount(p) {
  const total = Number(p?.total_amount ?? p?.amount) || 0;
  return Math.round((total - (Number(p?.round_off) || 0) - purchaseClaimableGst(p)) * 100) / 100;
}

/**
 * @param p purchase row: total_amount (or amount), payment_type, and for the
 *          GST split itc_eligible, prices_include_gst, cgst/sgst/igst_amount
 * @returns [{ account, accountCode, debit, credit, description }] — empty for a zero line
 */
export function purchaseGlLines(p) {
  const total = Number(p?.total_amount ?? p?.amount) || 0;
  if (total === 0) return [];
  const credit = isGlCreditPurchase(p?.payment_type);
  const gst = purchaseClaimableGst(p);
  return [
    { account: 'Inventory', accountCode: '1200', debit: Math.round((total - gst) * 100) / 100, credit: 0, description: 'Inventory purchase' },
    ...(gst > 0
      ? [{ account: 'Input GST Receivable', accountCode: '1250', debit: gst, credit: 0, description: 'GST to claim' }]
      : []),
    credit
      ? { account: 'Accounts Payable', accountCode: '2000', debit: 0, credit: total, description: 'Credit purchase' }
      : { account: 'Cash & Bank', accountCode: '1000', debit: 0, credit: total, description: 'Paid purchase' },
  ];
}
