/**
 * The POS bill's money, worked out in ONE place.
 * ==========================================================================
 *
 * Moved out of InvoiceBuilder unchanged (same formulas, same order), so the
 * totals panel and the save payload read the very same figures: the panel
 * shows `tax` / `taxable` / `total`, and handleCompleteSale sends them.
 * Nothing here is new maths; `totalsRows` only lays the figures out.
 *
 *   EXCLUSIVE  price is before GST, GST added on top
 *   INCLUSIVE  price already holds GST, GST taken out of it
 *   NONE       the shop does not charge GST: no tax, the price is final
 */

const num = (v) => Number(v) || 0;

/**
 * @param {Array} cart lines {price, quantity, taxRate}
 * @param {object} o  taxMode, deliveryFee (only for DELIVERY), serviceChargePct
 *                    (restaurant), discount (raw field text)
 */
export function computePosTotals(cart, { taxMode = 'EXCLUSIVE', deliveryFee = 0, serviceChargePct = 0, discount = '' } = {}) {
  const taxInclusive = taxMode === 'INCLUSIVE';
  const noGst = taxMode === 'NONE';
  const lines = Array.isArray(cart) ? cart : [];
  const subtotal = lines.reduce((acc, item) => acc + (item.price * item.quantity), 0);
  // Tax inclusive: price already contains GST -> extract tax from subtotal
  // Tax exclusive: price is pre-tax -> add tax on top
  const tax = noGst ? 0 : lines.reduce((acc, item) => {
    const lineTotal = item.price * item.quantity;
    const rate = item.taxRate / 100;
    return acc + (taxInclusive
      ? lineTotal - lineTotal / (1 + rate)   // extract GST
      : lineTotal * rate);                    // add GST
  }, 0);
  const taxableAmount = taxInclusive ? subtotal - tax : subtotal;
  const deliveryFeeAmt = num(deliveryFee);
  // Restaurant service charge: % of subtotal (before discount).
  const serviceChargeAmt = subtotal * (num(serviceChargePct) / 100);
  // NONE / INCLUSIVE: price is final, tax not added on top. EXCLUSIVE: add tax.
  const grossTotal = ((taxInclusive || noGst) ? subtotal + deliveryFeeAmt : subtotal + tax + deliveryFeeAmt) + serviceChargeAmt;
  // Flat order discount, clamped to [0, grossTotal].
  const discountAmt = Math.min(Math.max(parseFloat(discount) || 0, 0), grossTotal);
  const total = grossTotal - discountAmt;
  return { subtotal, tax, taxableAmount, deliveryFeeAmt, serviceChargeAmt, grossTotal, discountAmt, total };
}

const r2 = (n) => Math.round(num(n) * 100) / 100;

/**
 * Split a GST figure into CGST + SGST that add back to it to the paisa
 * (46.06 + 46.05 = 92.11): CGST takes the odd paisa.
 */
export function splitGst(tax) {
  const t = r2(tax);
  const cgst = Math.ceil((t / 2) * 100 - 1e-6) / 100;
  return { cgst: r2(cgst), sgst: r2(t - cgst) };
}

/**
 * The rows under the bill, from computePosTotals' figures.
 *   GST shop:   Taxable value, CGST, SGST (or IGST for an other-state client)
 *   NONE shop:  no tax rows at all
 * Each row { key, label, amount, sign } ('-' for the discount).
 */
export function totalsRows(t, { taxMode = 'EXCLUSIVE', interstate = false } = {}) {
  const rows = [];
  const gst = taxMode !== 'NONE';
  if (gst) {
    rows.push({ key: 'taxable', label: 'Taxable value', amount: r2(t.taxableAmount) });
    if (interstate) rows.push({ key: 'igst', label: 'IGST', amount: r2(t.tax) });
    else {
      const { cgst, sgst } = splitGst(t.tax);
      rows.push({ key: 'cgst', label: 'CGST', amount: cgst }, { key: 'sgst', label: 'SGST', amount: sgst });
    }
  }
  if (t.deliveryFeeAmt > 0) rows.push({ key: 'delivery', label: 'Delivery fee', amount: r2(t.deliveryFeeAmt) });
  if (t.serviceChargeAmt > 0) rows.push({ key: 'service', label: 'Service charge', amount: r2(t.serviceChargeAmt) });
  if (t.discountAmt > 0) rows.push({ key: 'discount', label: 'Discount', amount: r2(t.discountAmt), sign: '-' });
  return rows;
}

/** The one line under the total that says how the prices are meant. */
export function totalsNote(taxMode) {
  if (taxMode === 'NONE') return 'This shop does not charge GST, so prices are final.';
  if (taxMode === 'INCLUSIVE') return 'Prices include GST.';
  return 'GST is added to the prices.';
}
