/**
 * Cash paid to suppliers, for the Cash Flow report: read from the cash/bank
 * ledger itself (account_transactions), so it is the same money the Accounts
 * ledger and the Day Book show.
 *
 * Two kinds of row are money handed to a supplier, both posted by the server:
 *   PURCHASE          a bill paid at the counter (cash, bank or UPI), posted
 *                     by trg_purchases_post_ledger; a credit bill posts none
 *   SUPPLIER_PAYMENT  a later payment against bills or on account, posted by
 *                     trg_supplier_payments_post_ledger
 * Only OUT rows count; a reversal is a deletion of the row, not an IN.
 *
 * It used to sum purchases whose payment_status was PAID or paid was true --
 * columns the report never selected (and purchases has no payment_status), so
 * the line read 0 for every shop.
 */
export const SUPPLIER_REF_TYPES = ['PURCHASE', 'SUPPLIER_PAYMENT'];

const isSupplierOut = (t) =>
  t && String(t.direction || '').toUpperCase() === 'OUT'
  && SUPPLIER_REF_TYPES.includes(String(t.ref_type || '').toUpperCase());

/** Σ amount of the supplier OUT rows. */
export const supplierCashOut = (txns = []) =>
  (txns || []).filter(isSupplierOut).reduce((s, t) => s + (Number(t.amount) || 0), 0);

/** The same rows, summed into `monthly[keyOf(date)].Outflow` where that key exists. */
export function addSupplierOutByMonth(monthly, txns = [], keyOf) {
  (txns || []).filter(isSupplierOut).forEach((t) => {
    const k = keyOf(t.date);
    if (k && monthly[k]) monthly[k].Outflow += Number(t.amount) || 0;
  });
  return monthly;
}
