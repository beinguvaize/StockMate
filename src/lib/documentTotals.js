/**
 * The document builder's totals (pages/documents/CreateDocument and the
 * TotalsPanel in components/documents/DocParts).
 * ==========================================================================
 *
 * MOVED, NOT REWRITTEN. Each function below is the expression the builder
 * computed inline before the redesign, lifted out word for word so the page
 * and its tests share one copy. One deliberate change since (28 Nov 2026):
 * a document without GST now takes line discounts off its total and rounds it
 * to the rupee, as a GST document always did (estimateGrandTotal, panelTotal). documentTotals.test.js pins the figures for a
 * few fixed carts; if one of those changes, the money on a saved document
 * changed with it.
 */
import { calculateGST } from './gstEngine';

/**
 * Live GST totals for the builder's lines (calculateGST, as the page called it).
 *
 * gst.items is what Invoice only, Quotation, Proforma and Delivery challan
 * SAVE as their lines, so each line carries its name and product id through.
 * Until Dec 2026 they were dropped here (since the Manual bill, June 2026),
 * and every saved line printed as "Unnamed Product". No figure changes.
 */
export const documentGst = (lines, gstOn, businessState, partyState, taxMode) => calculateGST(
  lines.map((l) => ({
    name: l.name || '', productId: l.productId ?? null,
    qty: l.qty, rate: l.rate, discountPercent: l.disc,
    taxRate: gstOn ? l.taxRate : 0, hsn_code: l.hsn,
  })),
  businessState, partyState || '',
  { taxMode: gstOn ? taxMode : 'NONE' },
);

/**
 * A blank manual line (the "Add a line" row). Its GST rate starts at 0 and is
 * typed in the line's rate box -- no rate is assumed (owner, Dec 2026; it
 * started at 18% on a GST document).
 */
export const blankDocLine = (n) => ({
  uid: `MB-${Date.now()}-${n}`, productId: null, name: '',
  hsn: '', qty: 1, rate: 0, disc: 0, taxRate: 0,
});

/** Final payable = line totals + extra charges − bill discount. */
export const documentFinalTotal = (gst, charges, billDiscount) =>
  Math.max(0, (Number(gst.grandTotal) || 0) + (Number(charges) || 0) - (Number(billDiscount) || 0));

/** discount_total of an estimates row: the lines' discounts and the bill's. */
export const documentDiscountTotal = (gst, billDiscount) =>
  Math.round(((Number(gst.discount) || 0) + (Number(billDiscount) || 0)) * 100) / 100;

/** What a sales invoice says was paid now. */
export const documentPaidNow = (markPaid, finalTotal, received) => (markPaid ? finalTotal : (Number(received) || 0));

/**
 * grand_total of a quotation, proforma or delivery challan (estimates row).
 * Without GST (the delivery challan) the base is gst.grandTotal: the lines
 * after line discounts (documentGst runs tax mode NONE, so no tax is added),
 * rounded to the nearest rupee, with gst.roundOff the difference, exactly as
 * an invoice is rounded. That is documentFinalTotal, the same figure a GST
 * document saves. Before 28 Nov 2026 (later) a challan showed a Round off row
 * but saved the unrounded gst.taxable; GST path unchanged.
 */
export const estimateGrandTotal = (gstOn, gst, finalTotal, charges, billDiscount) =>
  (gstOn ? finalTotal : documentFinalTotal(gst, charges, billDiscount));

/** The Total the totals panel shows: the rounded line total, with or without GST. */
export const panelTotal = (gst, gstOn, charges, billDiscount) => documentFinalTotal(gst, charges, billDiscount);

/** The Balance under Amount received on a sales invoice. */
export const panelBalance = (total, received) => Math.max(0, total - (Number(received) || 0));

/** One line's Amount cell (display only). */
export const lineAmount = (l) => (Number(l.qty) || 0) * (Number(l.rate) || 0) * (1 - (Number(l.disc) || 0) / 100);

/** A price after its line discount, to 4 decimals (what the bill line stores). */
const priceAfterLineDiscount = (l) => {
  const rate = Number(l.rate) || 0;
  const pct = Number(l.disc) || 0;
  return pct ? Math.round(rate * (1 - pct / 100) * 10000) / 10000 : rate;
};

/**
 * What a SALES INVOICE sends to process_sale besides its total. The total
 * itself is documentFinalTotal, unchanged.
 *
 *   - items: each price is after the line's discount. The server keeps
 *     quantity x price only, so a price before the discount made its GST, and
 *     the refund of a return, too big.
 *   - gstAfterDiscount: the till's mark (migrations 20270170 and 20270171).
 *     With it a return gives back what was paid for the goods, GST included;
 *     without it, quantity x price with no GST. The mark also says a bill
 *     discount came off BEFORE GST. This page takes it off after GST, so an
 *     invoice with a bill discount is not marked and stays as it was. A shop
 *     with no GST is not marked, as on the till.
 */
export const documentSale = (lines, taxMode, billDiscount) => {
  const discount = Number(billDiscount) || 0;
  const items = lines.map((l) => {
    const price = priceAfterLineDiscount(l);
    const qty = Number(l.qty) || 0;
    return {
      productId: l.productId, id: l.productId, name: l.name, quantity: qty, qty,
      price, rate: price, taxRate: Number(l.taxRate) || 0, cess_rate: Number(l.cess) || 0, hsn_code: l.hsn,
    };
  });
  return { items, discount, gstAfterDiscount: discount === 0 && String(taxMode || 'EXCLUSIVE').toUpperCase() !== 'NONE' };
};
