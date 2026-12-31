/**
 * A bill's discount on the invoice raised from it (print and display only).
 * ==========================================================================
 *
 * What the invoices row holds for a bill (checked 14 Dec 2026):
 *   - the automatic invoice ('INV-' || sale id) is written by process_sale /
 *     edit_sale (20270120, 20270176) with grand_total = the bill's rounded
 *     total, items = the bill's lines, sale_id = the bill, and NO tax or
 *     discount column (taxable_amount, tax_total, cgst/sgst/igst_amount and
 *     discount_total keep their default 0). The trigger of 20270178
 *     (invoice follows bill) copies only the paid amount and the status;
 *   - convert_sale_to_invoice stores taxable_amount = sales.subtotal,
 *     tax_total = sales.tax and grand_total = the bill's total, and no
 *     discount either.
 * So no invoice row says how much was taken off, or by which rule. The bill
 * does (sales.discount, sales.gst_after_discount, sales.delivery_method), and
 * every invoice of a bill carries its sale_id, so the screens that print an
 * invoice copy those three facts from the bill (withSaleDiscount) and print
 * the rows by the very rule a saved sale's receipt uses (receiptTotals.js,
 * PR 358): Subtotal, Discount, CGST/SGST (or IGST), and whatever the stored
 * total holds besides, adding up to the stored total.
 *
 * Nothing here is saved: the copied fields live on the in-memory row only
 * (sale_discount, sale_gst_after_discount, sale_is_delivery are not columns
 * of invoices, and updateInvoice whitelists what it writes).
 */
import { receiptDiscountRows } from '../components/invoice/receiptTotals';
import { roundPaisa } from './orderDiscount';
import { splitGst } from '../pages/sales/lib/posTotals';

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const paise = (n) => Math.round(roundPaisa(n) * 100);

/**
 * Whole paise for each raw figure (given in paise, unrounded) that add up to
 * `target` exactly: each figure is rounded down, then the paise still owed go
 * one each to the figures with the largest remainders (the first one on a
 * tie). When plain rounding already adds up to the target this IS plain
 * rounding; otherwise no figure moves by more than a paisa from its own.
 */
export function apportion(raw, target) {
  const vals = (Array.isArray(raw) ? raw : []).map((v) => num(v));
  if (!vals.length) return [];
  // The nudge keeps 12.5 paise stored as 12.4999... on the right side.
  const floors = vals.map((v) => Math.floor(v + 1e-6));
  let owed = Math.round(num(target)) - floors.reduce((a, b) => a + b, 0);
  const order = vals.map((v, i) => [v - floors[i], i]).sort((a, b) => (b[0] - a[0]) || (a[1] - b[1]));
  const out = floors.slice();
  const step = owed >= 0 ? 1 : -1;
  // From the largest remainder when paise are owed, from the smallest when
  // there are too many (never expected: the targets are the rounded sums).
  const seq = owed >= 0 ? order : order.slice().reverse();
  for (let k = 0; owed !== 0 && seq.length; k = (k + 1) % seq.length) {
    out[seq[k][1]] += step;
    owed -= step;
  }
  return out;
}
const storedLine = (i) => ['taxable', 'cgst', 'sgst', 'igst'].some((k) => i?.[k] !== undefined && i?.[k] !== null && i?.[k] !== '');

/** The invoice with its bill's discount facts on it (unchanged when the bill gave no discount). */
export function withSaleDiscount(invoice, sale) {
  if (!invoice || !sale || !invoice.sale_id || invoice.sale_id !== sale.id) return invoice;
  const d = Math.max(0, num(sale.discount));
  if (!(d > 0)) return invoice;
  return {
    ...invoice,
    sale_discount: d,
    sale_gst_after_discount: sale.gst_after_discount === true || sale.gstAfterDiscount === true,
    sale_is_delivery: String(sale.delivery_method || sale.fulfillmentType || '').toUpperCase() === 'DELIVERY',
  };
}

/**
 * The bill discount this invoice prints, or null to print as before: an
 * invoice not raised from a bill, a bill with no discount, an invoice that
 * keeps a discount of its own (discount_total), or one whose lines carry
 * their own stored tax figures.
 * @returns {{discount:number, gstAfterDiscount:boolean, delivery:boolean}|null}
 */
export function invoiceBillDiscount(invoice) {
  if (!invoice?.sale_id) return null;
  const d = num(invoice.sale_discount);
  if (!(d > 0)) return null;
  if (num(invoice.discount_total) !== 0) return null;
  if ((Array.isArray(invoice.items) ? invoice.items : []).some(storedLine)) return null;
  return { discount: d, gstAfterDiscount: invoice.sale_gst_after_discount === true, delivery: invoice.sale_is_delivery === true };
}

/**
 * An A4 invoice's totals for a discounted bill, or null to print as before.
 * @param invoice  the invoices row (withSaleDiscount applied)
 * @param o.items       [{qty, rate, taxRate}] as the page prints them
 * @param o.taxMode     'EXCLUSIVE' | 'INCLUSIVE' | 'NONE'
 * @param o.interstate  an other-state bill (IGST)
 * @param o.showTax     the document prints GST rows (false: a bill of supply)
 * @returns {{rows, discount, taxable, gst, cgst, sgst, igst, rateSummary, lines}|null}
 *   rows: as receiptDiscountRows (Subtotal first, sign '+', '-' or 'info'),
 *   adding up to the stored total. taxable / gst and rateSummary are the
 *   values after the discount under the bill's rule, for the totals and the
 *   tax-by-rate table.
 *   lines: GST after the discount only (else null: the lines print as
 *   before), one per item in order: { discount (the line's share), taxable,
 *   gst, cgst, sgst, igst, amount }, to the paisa. Each column adds up to the
 *   totals exactly (taxable, gst, cgst, sgst, igst), and so does the tax by
 *   rate. The unit rate is not here: it stays the list price.
 */
export function invoiceDiscountTotals(invoice, { items, taxMode = 'EXCLUSIVE', interstate = false, showTax = true } = {}) {
  const bd = invoiceBillDiscount(invoice);
  if (!bd) return null;
  const mode = String(taxMode || 'EXCLUSIVE').toUpperCase();
  const lines = Array.isArray(items) ? items : [];
  const t = receiptDiscountRows({
    items: lines, taxMode: mode, discount: bd.discount, gstAfterDiscount: bd.gstAfterDiscount,
    grandTotal: num(invoice.grand_total ?? invoice.grandTotal), delivery: bd.delivery, interstate,
    showTaxBreakdown: showTax,
  });
  const net = roundPaisa(t.nets.reduce((a, b) => a + b, 0));
  const taxable = mode === 'INCLUSIVE' ? roundPaisa(net - t.gst) : net;

  const gstP = paise(t.gst);
  const cgstP = interstate ? 0 : paise(t.cgst);
  const rateOf = (l) => (mode === 'NONE' ? 0 : num(l.taxRate));

  // Tax by rate: each rate's taxable value and GST, rounded once (as the core
  // does), then trued up so the table adds up to the totals to the paisa.
  const byRate = new Map();
  lines.forEach((l, i) => {
    const rate = rateOf(l);
    if (!byRate.has(rate)) byRate.set(rate, { rate, taxable: 0, gst: 0 });
    const g = byRate.get(rate);
    g.taxable += mode === 'INCLUSIVE' ? t.nets[i] - t.lineGst[i] : t.nets[i];
    g.gst += t.lineGst[i];
  });
  const groups = [...byRate.values()].sort((a, b) => a.rate - b.rate);
  let rateSummary;
  if (t.after) {
    const gTaxable = apportion(groups.map((g) => g.taxable * 100), paise(taxable));
    const gGst = apportion(groups.map((g) => g.gst * 100), gstP);
    const gCgst = interstate ? gGst.map(() => 0) : apportion(gGst.map((p) => p / 2), cgstP);
    rateSummary = groups.map((g, k) => ({
      rate: g.rate, taxable: gTaxable[k] / 100,
      cgst: gCgst[k] / 100, sgst: interstate ? 0 : (gGst[k] - gCgst[k]) / 100, igst: interstate ? gGst[k] / 100 : 0,
    }));
  } else {
    // The old rule: as printed since PR 364, unchanged.
    rateSummary = groups.map((g) => {
      const gst = roundPaisa(g.gst);
      const halves = splitGst(gst);
      return {
        rate: g.rate, taxable: roundPaisa(g.taxable),
        cgst: interstate ? 0 : halves.cgst, sgst: interstate ? 0 : halves.sgst, igst: interstate ? gst : 0,
      };
    });
  }

  // Per line, GST after the discount only: each line's taxable value and GST
  // on what is left after its share of the discount (the same figures the
  // totals are built from), rounded so every column adds up to the totals.
  // Under the old rule (GST before the discount) the lines print as before:
  // their GST is the GST the totals print.
  let perLine = null;
  if (t.after) {
    const netP = apportion(t.nets.map((v) => v * 100), paise(net));
    const lgP = apportion(t.lineGst.map((v) => v * 100), gstP);
    const lcP = interstate ? lgP.map(() => 0) : apportion(lgP.map((p) => p / 2), cgstP);
    const values = lines.map((l) => num(l.qty) * num(l.rate));
    const shareP = lines.map((_, i) => paise(values[i] - t.nets[i]));
    perLine = lines.map((_, i) => {
      const taxableP = mode === 'INCLUSIVE' ? netP[i] - lgP[i] : netP[i];
      return {
        discount: shareP[i] / 100,
        taxable: taxableP / 100,
        gst: lgP[i] / 100,
        cgst: lcP[i] / 100,
        sgst: interstate ? 0 : (lgP[i] - lcP[i]) / 100,
        igst: interstate ? lgP[i] / 100 : 0,
        amount: (mode === 'INCLUSIVE' ? netP[i] : netP[i] + lgP[i]) / 100,
      };
    });
  }
  return { rows: t.rows, discount: t.discount, taxable, gst: t.gst, cgst: t.cgst, sgst: t.sgst, igst: t.igst, rateSummary, lines: perLine };
}
