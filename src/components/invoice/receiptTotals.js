/**
 * The rows between Subtotal and TOTAL on a saved sale's receipt, when the
 * bill has a bill discount.
 * ==========================================================================
 *
 * POSReceipt used to work taxable value and GST out from the lines alone and
 * print the stored total under them, and the discount never reached it. On a
 * discounted bill the slip read, for example, Subtotal 1440.00, CGST 41.52,
 * SGST 41.52, TOTAL 941.33: nothing in between explained the 550 that was
 * taken off, and the GST was the GST on the full lines.
 *
 * The rule each bill was saved under is on the row: sales.gst_after_discount.
 *   true   GST worked out after the discount (migration 20270170, posTotals):
 *          the discount is shared over the lines by value, the last line takes
 *          the rounding (lib/orderDiscount, the server's own split), and GST
 *          is added on what is left (EXCLUSIVE) or taken out of what is left
 *          (INCLUSIVE). The discount prints first, as on the cash-bill slip.
 *   false  the old rule (every bill made before it, and any client that does
 *          not send the flag): GST on the full lines, the discount taken off
 *          after GST. The GST figures are the ones the receipt always printed;
 *          the discount now prints after them.
 * A NONE shop has no GST: Subtotal, Discount, TOTAL.
 *
 * TOTAL is the stored bill total, always. Every row here is rounded to the
 * paisa and CGST + SGST add back to the GST (posTotals splitGst), so the rows
 * add up to it; whatever the row cannot account for (a delivery fee or a
 * service charge, which the sale row does not keep, or a paisa of rounding)
 * prints as its own row instead of being hidden.
 *
 * Display only. Bills with no discount never come here. An invoice raised
 * from a discounted bill prints by this same rule (lib/invoiceBillDiscount,
 * which copies the bill's discount on to the invoice: the row keeps none),
 * on the receipt and on every A4 layout (interstate: one IGST row).
 */
import { orderDiscountShares, roundPaisa } from '../../lib/orderDiscount';
import { splitGst } from '../../pages/sales/lib/posTotals';

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const paise = (n) => Math.round(num(n) * 100);

/**
 * What a bill's total holds beyond its lines, as rows. `charges` are the ones
 * the caller knows by name (the slip printed right after a sale: delivery,
 * service charge); a saved sales row keeps neither, so a reprint names the
 * whole of it by what kind of bill it was (`deliveryLabel`: a delivery's one
 * row may hold a service charge too, and only the sum is saved).
 */
export function chargeRows(rest, { delivery = false, charges = [], deliveryLabel = 'Delivery fee' } = {}) {
  const known = (charges || []).filter((c) => paise(c.amount) !== 0);
  const rows = known.map((c, i) => ({ key: `charge${i}`, label: c.label, amount: paise(c.amount) / 100, sign: '+' }));
  const leftP = paise(rest) - known.reduce((acc, c) => acc + paise(c.amount), 0);
  if (leftP !== 0) {
    const left = leftP / 100;
    const label = delivery && !known.length ? deliveryLabel : Math.abs(left) < 1 ? 'Round Off' : 'Other charges';
    rows.push({ key: 'other', label, amount: left, sign: '+' });
  }
  return rows;
}

/**
 * @param o.items              [{qty, rate, taxRate}] as the receipt prints them
 * @param o.taxMode            'EXCLUSIVE' | 'INCLUSIVE' | 'NONE'
 * @param o.discount           the sale's bill discount (sales.discount)
 * @param o.gstAfterDiscount   sales.gst_after_discount
 * @param o.grandTotal         the stored bill total (sales.totalAmount)
 * @param o.delivery           the sale was a delivery (its fee is in the total)
 * @param o.charges            [{label, amount}] the charges in that total, when known
 * @param o.showDiscount       bill setting: print the Discount row
 * @param o.showTaxBreakdown   bill setting: print CGST / SGST
 * @param o.interstate         an other-state bill (A4 invoices): one IGST row
 *                             in place of CGST + SGST
 * @returns {{ rows: Array<{key, label, amount, sign, means?}>, discount, gst, cgst, sgst }}
 *   sign '+' adds, '-' takes off, 'info' is shown and not added (GST inside
 *   an INCLUSIVE price). The Subtotal row is first and is the base. Its
 *   `means` says what it holds: 'items' (the lines as printed), 'taxable'
 *   (the lines less the GST inside them), 'gross' (the lines with GST added),
 *   or any of those '-less-discount' when the Discount row is switched off.
 */
export function receiptDiscountRows({
  items, taxMode = 'EXCLUSIVE', discount = 0, gstAfterDiscount = false, grandTotal = 0,
  delivery = false, charges = [], showDiscount = true, showTaxBreakdown = true, interstate = false,
}) {
  const mode = String(taxMode || 'EXCLUSIVE').toUpperCase();
  const lines = Array.isArray(items) ? items : [];
  const values = lines.map((i) => num(i.qty) * num(i.rate));
  const itemsTotal = roundPaisa(values.reduce((a, b) => a + b, 0));
  const after = gstAfterDiscount === true && mode !== 'NONE';

  // The discount as given: the server's own split when GST came after it,
  // otherwise the stored figure to the paisa.
  const split = after ? orderDiscountShares(values, discount) : null;
  const d = after ? split.discount : roundPaisa(Math.max(0, num(discount)));

  // Each line's value after its share of the discount (the full value under
  // the old rule) and the GST on it, unrounded: an A4 invoice's tax-by-rate
  // table is built from these.
  const nets = values.map((v, i) => v - (after ? split.shares[i] : 0));
  const lineGst = lines.map((item, i) => {
    if (mode === 'NONE') return 0;
    const rate = num(item.taxRate) / 100;
    return mode === 'INCLUSIVE' ? nets[i] - nets[i] / (1 + rate) : nets[i] * rate;
  });
  const gst = mode === 'NONE' ? 0 : roundPaisa(lineGst.reduce((a, b) => a + b, 0));
  const { cgst, sgst } = splitGst(gst);
  const gstRowsOf = (prefix, sign) => (interstate
    ? [{ key: 'igst', label: `${prefix}IGST`, amount: gst, sign }]
    : [{ key: 'cgst', label: `${prefix}CGST`, amount: cgst, sign }, { key: 'sgst', label: `${prefix}SGST`, amount: sgst, sign }]);
  const showTax = showTaxBreakdown && gst > 0 && mode !== 'NONE';

  let subtotal;
  let means;
  const body = [];
  const discRow = { key: 'discount', label: 'Discount', amount: d, sign: '-' };
  if (mode === 'NONE' || !showTax) {
    // No GST rows: the subtotal is what the customer pays before the discount.
    subtotal = mode === 'EXCLUSIVE' ? roundPaisa(itemsTotal + gst) : itemsTotal;
    means = mode === 'EXCLUSIVE' ? 'gross' : 'items';
    body.push(discRow);
  } else if (mode === 'EXCLUSIVE') {
    subtotal = itemsTotal;
    means = 'items';
    const gstRows = gstRowsOf('', '+');
    if (after) body.push(discRow, ...gstRows);
    else body.push(...gstRows, discRow);
  } else if (after) {
    // INCLUSIVE, GST after the discount: the GST is inside what is left, so
    // it is shown and not added (as the slip shows "Incl. GST").
    subtotal = itemsTotal;
    means = 'items';
    body.push(discRow, ...gstRowsOf('Incl. ', 'info'));
  } else {
    // INCLUSIVE, old rule: as printed before (the lines less the GST inside
    // them, then CGST and SGST), with the discount after GST.
    subtotal = roundPaisa(itemsTotal - gst);
    means = 'taxable';
    body.push(...gstRowsOf('', '+'), discRow);
  }

  // The shop switched the Discount row off: the subtotal is printed after it,
  // so the rows still add up to TOTAL.
  let rows = body;
  if (!showDiscount) {
    rows = body.filter((r) => r.key !== 'discount');
    subtotal = roundPaisa(subtotal - d);
    means = `${means}-less-discount`;
  }
  rows = [{ key: 'subtotal', label: 'Subtotal', amount: subtotal, sign: '+', means }, ...rows];

  // Whatever the stored total holds that the rows do not.
  const sumP = rows.reduce((acc, r) => acc + (r.sign === '+' ? paise(r.amount) : r.sign === '-' ? -paise(r.amount) : 0), 0);
  rows.push(...chargeRows((paise(grandTotal) - sumP) / 100, { delivery, charges }));
  return {
    rows, discount: d, gst,
    cgst: interstate ? 0 : cgst, sgst: interstate ? 0 : sgst, igst: interstate ? gst : 0,
    nets, lineGst, after,
  };
}

export default receiptDiscountRows;
