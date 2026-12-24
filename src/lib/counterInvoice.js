/**
 * The GST invoice the counter raises for a credit or delivery bill.
 * ==========================================================================
 *
 * A bill is a sales row AND an invoices row, and nothing syncs them, so the
 * invoice has to carry the very taxable value and GST the sale was saved
 * with. GSTR-3B reads such an invoice before the sale's own lines.
 *
 *   Bill made by the GST-after-discount rule (gstAfterDiscount, both tax
 *   modes): each line's share of the order discount comes off it first
 *   (lib/orderDiscount, the server's split), then GST is added on top
 *   (EXCLUSIVE) or taken out of what is left (INCLUSIVE). The invoice total
 *   is that figure to the paisa, with no rupee rounding, so it equals the
 *   sale's goods value.
 *
 *   A shop that does not file GST (tax mode NONE): the same, with no GST,
 *   whatever rate a product carries. Until 24 Dec 2026 such a bill took the
 *   branch below: its discount was lost and GST was shown.
 *
 *   Any other bill: exactly as before (the price is read as GST-inclusive
 *   and the GST is backed out, rounded to the rupee).
 */
import { calculateGST } from './gstEngine';
import { orderDiscountShares, roundPaisa } from './orderDiscount';

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);

const baseLine = (i) => ({
  name:     i.name,
  qty:      i.quantity,
  taxRate:  i.taxRate || 0,
  cess:     Number(i.cess ?? i.cess_rate ?? 0),
  sku:      i.sku || '',
  hsn_code: i.hsn_code || '',
  unit:     i.unit || 'PCS',
});

/**
 * @param saleData  the POS payload: items [{price, quantity, taxRate, ...}],
 *                  discount, gstAfterDiscount
 * @param o         businessState, clientState, taxMode
 * @returns calculateGST's result (items, taxable, totalTax, cgst, sgst, igst,
 *          roundOff, grandTotal, ...)
 */
export function counterInvoiceGst(saleData, { businessState = '', clientState = '', taxMode = 'EXCLUSIVE' } = {}) {
  const items = Array.isArray(saleData?.items) ? saleData.items : [];
  const mode = String(taxMode || 'EXCLUSIVE').toUpperCase();

  if (saleData?.gstAfterDiscount === true || mode === 'NONE') {
    const values = items.map((i) => num(i.price) * num(i.quantity));
    const { discount, shares } = orderDiscountShares(values, saleData.discount);
    // The whole bill given away: the discount is held to the goods rounded to the
    // paisa, which can be half a paisa more than the goods. Then each line's
    // discount is its own value, so nothing is left, not minus one paisa.
    const goods = values.reduce((a, b) => a + b, 0);
    const givenAway = discount > 0 && discount >= goods;
    const draft = items.map((i, k) => ({
      ...baseLine(i),
      rate: num(i.price),
      discountAbs: givenAway ? values[k] : shares[k],
    }));
    const gst = calculateGST(draft, businessState, clientState, { taxMode: mode });
    const grandTotal = roundPaisa(gst.taxable + gst.totalTax);
    return { ...gst, grandTotal, roundOff: 0 };
  }

  // Unchanged: POS prices read as GST-inclusive, the same convention
  // process_sale and the ITC back-out use. computeLineTax treats rate as
  // exclusive and adds tax on top, which is how the duplicate invoices came
  // out at exactly 1.18x the sale. Hand it the exclusive rate so the invoice
  // total matches the sale.
  const draft = items.map((i) => ({
    ...baseLine(i),
    rate: (Number(i.price) || 0) / (1 + ((Number(i.taxRate) || 0) / 100)),
  }));
  return calculateGST(draft, businessState, clientState);
}
