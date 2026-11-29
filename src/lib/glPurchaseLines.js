/**
 * The General Ledger report's journal for one purchase line, written to agree
 * with the server's gl_post_purchase_row (20261023_gl_posts_each_event_once):
 *
 *   Dr 1200 Inventory           total_amount
 *   Cr 1000 Cash & Bank         total_amount   paid now (CASH, BANK, UPI, ...)
 *   Cr 2000 Accounts Payable    total_amount   on credit
 *
 * "On credit" is the server's gl_is_credit_purchase: payment_type CREDIT,
 * UDHAAR or POST-CAPITAL, and a missing (null) payment_type counts as credit
 * too. An empty string does not (upper('') is not in the list), as on the server.
 * The report used to decide from payment_status / paid, which its read does
 * not load, so every purchase read as credit.
 *
 * Money later paid against a credit bill is a supplier payment with its own
 * journal (Dr 2000 / Cr 1000); the bill's journal does not change.
 */

const GL_CREDIT_TYPES = new Set(['CREDIT', 'UDHAAR', 'POST-CAPITAL']);

/** gl_is_credit_purchase: upper(COALESCE(p_type, 'CREDIT')) IN (...). */
export const isGlCreditPurchase = (paymentType) =>
  GL_CREDIT_TYPES.has(String(paymentType ?? 'CREDIT').toUpperCase());

/**
 * @param p purchase row: total_amount (or amount), payment_type
 * @returns [{ account, accountCode, debit, credit, description }] — empty for a zero line
 */
export function purchaseGlLines(p) {
  const total = Number(p?.total_amount ?? p?.amount) || 0;
  if (total === 0) return [];
  const credit = isGlCreditPurchase(p?.payment_type);
  return [
    { account: 'Inventory', accountCode: '1200', debit: total, credit: 0, description: 'Inventory purchase' },
    credit
      ? { account: 'Accounts Payable', accountCode: '2000', debit: 0, credit: total, description: 'Credit purchase' }
      : { account: 'Cash & Bank', accountCode: '1000', debit: 0, credit: total, description: 'Paid purchase' },
  ];
}
