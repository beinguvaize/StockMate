/**
 * What the POS builder is prefilled with when a saved bill is edited.
 */
export function editMetaOf(editingSale) {
  if (!editingSale) return null;
  return {
    clientId: editingSale.shopId || editingSale.clientId || editingSale.client_id || 'WALKIN',
    paymentMethod: editingSale.paymentMethod || editingSale.payment_method || 'CASH',
    // Preserve original sale date so editing doesn't silently move the sale
    // to today (the builder defaults to todayISOInAppTZ() when date is absent).
    date: editingSale.date || null,
    // Original amount actually paid — prefilled so the edit keeps the real
    // payment state. Lower it to turn a Paid sale into Pending/Partial.
    paidAmount: Number(editingSale.paidAmount ?? editingSale.paid_amount ?? 0),
    // The part of it paid with Collect payment for this bill; null when not loaded.
    receiptPaid: editingSale.receipt_paid == null ? null : Number(editingSale.receipt_paid),
    totalAmount: Number(editingSale.totalAmount ?? editingSale.total_amount ?? 0),
    // The bill's order discount, loaded into the builder. It used to start
    // blank, so saving an edit dropped the discount (and raised the total).
    discount: Math.max(0, Number(editingSale.discount ?? 0) || 0),
  };
}
