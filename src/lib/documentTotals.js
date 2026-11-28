/**
 * The document builder's totals (pages/documents/CreateDocument and the
 * TotalsPanel in components/documents/DocParts).
 * ==========================================================================
 *
 * MOVED, NOT REWRITTEN. Each function below is the expression the builder
 * computed inline before the redesign, lifted out word for word so the page
 * and its tests share one copy. One deliberate change since (28 Nov 2026):
 * a document without GST now takes line discounts off its total, as a GST
 * document always did (estimateGrandTotal, panelTotal). documentTotals.test.js pins the figures for a
 * few fixed carts; if one of those changes, the money on a saved document
 * changed with it.
 */
import { calculateGST } from './gstEngine';

/** Live GST totals for the builder's lines (calculateGST, as the page called it). */
export const documentGst = (lines, gstOn, businessState, partyState, taxMode) => calculateGST(
  lines.map((l) => ({
    qty: l.qty, rate: l.rate, discountPercent: l.disc,
    taxRate: gstOn ? l.taxRate : 0, hsn_code: l.hsn,
  })),
  businessState, partyState || '',
  { taxMode: gstOn ? taxMode : 'NONE' },
);

/** Final payable = line totals + extra charges − bill discount. */
export const documentFinalTotal = (gst, charges, billDiscount) =>
  Math.max(0, (Number(gst.grandTotal) || 0) + (Number(charges) || 0) - (Number(billDiscount) || 0));

/** What a sales invoice says was paid now. */
export const documentPaidNow = (markPaid, finalTotal, received) => (markPaid ? finalTotal : (Number(received) || 0));

/**
 * grand_total of a quotation, proforma or delivery challan (estimates row).
 * Without GST the base is gst.taxable: line totals AFTER line discounts, the
 * same per-line figure a GST document is built on (documentGst runs tax mode
 * NONE, so no tax is added). It used to be gst.subtotal, the figure BEFORE
 * line discounts, so a line discount never came off. With no line discount
 * taxable equals subtotal, so those documents do not move. GST path unchanged.
 */
export const estimateGrandTotal = (gstOn, gst, finalTotal, charges, billDiscount) =>
  (gstOn ? finalTotal : (Number(gst.taxable) + (Number(charges) || 0) - (Number(billDiscount) || 0)));

/** The Total the totals panel shows (same base as estimateGrandTotal without GST). */
export const panelTotal = (gst, gstOn, charges, billDiscount) => {
  const base = gstOn ? Number(gst.grandTotal) || 0 : Number(gst.taxable) || 0;
  return Math.max(0, base + (Number(charges) || 0) - (Number(billDiscount) || 0));
};

/** The Balance under Amount received on a sales invoice. */
export const panelBalance = (total, received) => Math.max(0, total - (Number(received) || 0));

/** One line's Amount cell (display only). */
export const lineAmount = (l) => (Number(l.qty) || 0) * (Number(l.rate) || 0) * (1 - (Number(l.disc) || 0) / 100);
