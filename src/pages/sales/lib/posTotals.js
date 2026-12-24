/**
 * The POS bill's money, worked out in ONE place.
 * ==========================================================================
 *
 * The totals panel and the save payload read the very same figures: the
 * panel shows `tax` / `taxable` / `total`, and handleCompleteSale sends them.
 * `totalsRows` only lays the figures out.
 *
 *   EXCLUSIVE  price is before GST, GST added on top. An order discount
 *              comes off the taxable value first and GST is worked out on
 *              what is left (gstAfterDiscount: true, sent to process_sale).
 *   INCLUSIVE  price already holds GST, GST taken out of it. An order
 *              discount comes off the lines first (same split) and GST is
 *              taken out of what is left (gstAfterDiscount: true).
 *   NONE       the shop does not charge GST: no tax, the price is final
 */

import { orderDiscountShares } from '../../../lib/orderDiscount';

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
  const lineValues = lines.map((item) => num(item.price) * num(item.quantity));
  const subtotal = lineValues.reduce((acc, v) => acc + v, 0);
  const deliveryFeeAmt = num(deliveryFee);
  // Restaurant service charge: % of subtotal (before discount).
  const serviceChargeAmt = subtotal * (num(serviceChargePct) / 100);

  if (!taxInclusive && !noGst) {
    // EXCLUSIVE: the order discount reduces the taxable value and GST is
    // worked out after it (lib/orderDiscount, the server's own rule,
    // migration 20270170). The discount is never more than the goods.
    const { discount: discountAmt, shares } = orderDiscountShares(lineValues, discount);
    const tax = lines.reduce((acc, item, i) => acc + (lineValues[i] - shares[i]) * (num(item.taxRate) / 100), 0);
    const taxableAmount = subtotal - discountAmt;
    const total = taxableAmount + tax + deliveryFeeAmt + serviceChargeAmt;
    // grossTotal: what the bill would be with no discount, for display only.
    const grossTotal = subtotal + lines.reduce((acc, item, i) => acc + lineValues[i] * (num(item.taxRate) / 100), 0)
      + deliveryFeeAmt + serviceChargeAmt;
    return { subtotal, tax, taxableAmount, deliveryFeeAmt, serviceChargeAmt, grossTotal, discountAmt, total, gstAfterDiscount: true };
  }

  if (taxInclusive) {
    // INCLUSIVE: price already contains GST. The order discount (which also
    // holds GST) comes off each line in the same split, and the GST is taken
    // out of what is left, so the bill drops by exactly the discount and the
    // taxable value and GST drop with it (migration 20270171).
    const { discount: discountAmt, shares } = orderDiscountShares(lineValues, discount);
    const tax = lines.reduce((acc, item, i) => {
      const net = lineValues[i] - shares[i];
      const rate = num(item.taxRate) / 100;
      return acc + (net - net / (1 + rate));
    }, 0);
    const taxableAmount = subtotal - discountAmt - tax;
    const grossTotal = subtotal + deliveryFeeAmt + serviceChargeAmt;
    const total = grossTotal - discountAmt;
    return { subtotal, tax, taxableAmount, deliveryFeeAmt, serviceChargeAmt, grossTotal, discountAmt, total, gstAfterDiscount: true };
  }

  // NONE: no tax; the discount comes off the final figure.
  const tax = 0;
  const taxableAmount = subtotal;
  const grossTotal = subtotal + deliveryFeeAmt + serviceChargeAmt;
  // Flat order discount, clamped to [0, grossTotal].
  const discountAmt = Math.min(Math.max(parseFloat(discount) || 0, 0), grossTotal);
  const total = grossTotal - discountAmt;
  return { subtotal, tax, taxableAmount, deliveryFeeAmt, serviceChargeAmt, grossTotal, discountAmt, total, gstAfterDiscount: false };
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
  // GST after the discount: the discount is taken off the items first, so it
  // is shown before the taxable value it produced (items - discount = taxable).
  const discountFirst = !!t.gstAfterDiscount && t.discountAmt > 0;
  if (discountFirst) {
    rows.push({ key: 'items', label: 'Items', amount: r2(t.subtotal) });
    rows.push({ key: 'discount', label: 'Discount', amount: r2(t.discountAmt), sign: '-' });
  }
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
  if (t.discountAmt > 0 && !discountFirst) rows.push({ key: 'discount', label: 'Discount', amount: r2(t.discountAmt), sign: '-' });
  return rows;
}

/** The one line under the total that says how the prices are meant. */
export function totalsNote(taxMode) {
  if (taxMode === 'NONE') return 'This shop does not charge GST, so prices are final.';
  if (taxMode === 'INCLUSIVE') return 'Prices include GST.';
  return 'GST is added to the prices.';
}
