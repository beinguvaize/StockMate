/**
 * The Rust core's second opinion on SAVED bills, where the web prints them
 * (Rust web plan, stage 2: "a read-only use").
 * ==========================================================================
 *
 * There is no one shared place where a printed bill's figures are worked out:
 *   pos      CashBillPrint, the slip right after a POS sale: its rows come from
 *            slipRows(snapshot) (pages/sales/lib/slipSnapshot.js).
 *   receipt  POSReceipt, a saved sale's receipt (sales list print through
 *            SalePrintDispatcher, and the phone's print through /embed/receipt):
 *            taxable, GST and total are worked out inside POSReceipt itself.
 *   invoice  InvoiceTemplate: the classic layouts work their totals out inside
 *            InvoiceTemplate; the invoice models through buildInvoicePrintData
 *            (lib/invoicePrintData.js), which also gives the GST per rate.
 * So each place hands this file the figures it has ALREADY worked out for the
 * page (never recomputed here), and this file only turns them into paise and
 * the bill into the core's input. Nothing here is read back by a page.
 *
 * What the saved bill row cannot tell the core, and so is skipped with a reason:
 *   a delivery fee or a service charge (the server keeps neither, only the
 *   total that includes them), cess lines, invoices that are not a POS bill
 *   (manual invoices keep their own per-line figures), the slip's service
 *   charge (the slip keeps only the rounded amount, not the rate).
 */
import { shadowEnabled, shadowPrintedBill } from './shadow';
import { splitGst } from '../../pages/sales/lib/posTotals';

/** What toFixed(2) prints, in paise. */
export const printedPaise = (n) => Math.round(Number((Number(n) || 0).toFixed(2)) * 100) || 0;

// An unknown mode is passed on as it is; the mapping skips it ('tax-mode').
const mode = (m) => String(m || 'EXCLUSIVE').toUpperCase();
const hasCess = (items) => (Array.isArray(items) ? items : []).some((i) => (Number(i?.cess ?? i?.cess_rate) || 0) > 0);

// ── pos: the slip printed right after a POS sale ───────────────────────────

/**
 * @param sale  the slip snapshot (slipSnapshot)
 * @param rows  slipRows(sale): what the slip prints
 */
export function slipShadow(sale, rows) {
  if (!sale || !Object.prototype.hasOwnProperty.call(sale, 'taxMode')) return { bill: { skip: 'slip-without-snapshot' }, printed: {} };
  if ((Number(sale.serviceCharge) || 0) > 0) return { bill: { skip: 'slip-service-charge-amount-only' }, printed: {} };
  if (hasCess(sale.items)) return { bill: { skip: 'cess' }, printed: {} };
  const row = (k) => (rows || []).find((r) => r.key === k);
  const printed = {
    subtotal: printedPaise(row('subtotal')?.amount),
    discount: printedPaise(row('discount')?.amount),
    gst: printedPaise(row('gst')?.amount),
    total: printedPaise(row('total')?.amount),
  };
  if (row('delivery')) printed.delivery = printedPaise(row('delivery').amount);
  return {
    bill: {
      taxMode: mode(sale.taxMode),
      lines: (sale.items || []).map((i) => ({ quantity: i.quantity, price: i.price, taxRate: i.taxRate })),
      discount: sale.discount ?? 0,
      deliveryFee: sale.deliveryFee || 0,
    },
    printed,
  };
}

// ── receipt: POSReceipt on a saved sale ─────────────────────────────────────

/**
 * @param sale  the saved sales row (discount, delivery_method, items)
 * @param r     what POSReceipt worked out: { taxMode, items: [{qty, rate, taxRate}],
 *              taxable (as printed), totalTax, cgst?, sgst? (as printed: the
 *              rounded GST split with the odd paisa on CGST), grandTotal,
 *              discount, rows? } where rows (a
 *              sale with a bill discount only) are the rows it printed
 *              between Subtotal and TOTAL (components/invoice/receiptTotals.js)
 */
export function receiptShadow(sale, r) {
  if (!sale) return { bill: { skip: 'no-sale' }, printed: {} };
  if (String(sale.delivery_method || '').toUpperCase() === 'DELIVERY') return { bill: { skip: 'delivery-fee-not-stored' }, printed: {} };
  if (hasCess(sale.items)) return { bill: { skip: 'cess' }, printed: {} };
  const m = mode(r.taxMode);
  if (Array.isArray(r.rows)) return discountedReceipt(sale, r, m);
  const halves = r.cgst != null && r.sgst != null ? { cgst: r.cgst, sgst: r.sgst } : splitGst(r.totalTax);
  const printed = m === 'NONE'
    ? { subtotal: printedPaise(r.taxable), discount: printedPaise(r.discount), total: printedPaise(r.grandTotal) }
    : { taxable: printedPaise(r.taxable), cgst: printedPaise(halves.cgst), sgst: printedPaise(halves.sgst), discount: printedPaise(r.discount), total: printedPaise(r.grandTotal) };
  return {
    bill: {
      taxMode: m,
      lines: (r.items || []).map((i) => ({ quantity: i.qty, price: i.rate, taxRate: i.taxRate })),
      discount: sale.discount ?? 0,
    },
    printed,
  };
}

/**
 * A saved sale with a bill discount: POSReceipt prints the rows from
 * receiptTotals.js (r.rows). Only what is printed is compared: the Subtotal
 * when it is the lines' total (the core's subtotal), the Discount, CGST and
 * SGST when printed, and TOTAL. A bill saved under the old rule (GST on the
 * full lines, sales.gst_after_discount false) is skipped: the core works GST
 * out after the discount only, so it has no answer for such a bill.
 */
function discountedReceipt(sale, r, m) {
  const flagged = sale.gst_after_discount === true || sale.gstAfterDiscount === true;
  if (m !== 'NONE' && !flagged) return { bill: { skip: 'gst-before-discount-rule' }, printed: {} };
  const row = (k) => r.rows.find((x) => x.key === k);
  const printed = {};
  if (row('subtotal')?.means === 'items') printed.subtotal = printedPaise(row('subtotal').amount);
  if (row('discount')) printed.discount = printedPaise(row('discount').amount);
  if (row('cgst')) printed.cgst = printedPaise(row('cgst').amount);
  if (row('sgst')) printed.sgst = printedPaise(row('sgst').amount);
  printed.total = printedPaise(r.grandTotal);
  return {
    bill: {
      taxMode: m,
      lines: (r.items || []).map((i) => ({ quantity: i.qty, price: i.rate, taxRate: i.taxRate })),
      discount: sale.discount ?? 0,
    },
    printed,
  };
}

// ── invoice: InvoiceTemplate on an invoice that follows a saved sale ────────

const storedLine = (i) => ['taxable', 'cgst', 'sgst', 'igst'].some((k) => i?.[k] !== undefined && i?.[k] !== null && i?.[k] !== '');

/**
 * @param invoice the invoices row (sale_id, items)
 * @param t       what the page prints: { taxMode, items: [{qty, rate, taxRate}],
 *                taxable, totalTax, cgst, sgst, igst, grand, interstate,
 *                rateSummary? ([{rate, taxable, cgst, sgst, igst}], invoice models only),
 *                rows? (an invoice of a discounted bill: the rows its totals
 *                print, lib/invoiceBillDiscount) }
 */
export function invoiceShadow(invoice, t) {
  if (!invoice?.sale_id) return { bill: { skip: 'invoice-not-from-a-bill' }, printed: {} };
  const raw = Array.isArray(invoice.items) ? invoice.items : [];
  if (raw.some(storedLine)) return { bill: { skip: 'stored-line-figures' }, printed: {} };
  if (hasCess(raw)) return { bill: { skip: 'cess' }, printed: {} };
  const m = mode(t.taxMode);
  if (Array.isArray(t.rows)) return discountedInvoice(invoice, t, m);
  let printed;
  if (m === 'NONE') {
    printed = { subtotal: printedPaise(t.taxable), total: printedPaise(t.grand) };
  } else {
    printed = { taxable: printedPaise(t.taxable), total: printedPaise(t.grand) };
    if (t.interstate) printed.igst = printedPaise(t.igst);
    else Object.assign(printed, { cgst: printedPaise(t.cgst), sgst: printedPaise(t.sgst) });
    for (const r of t.rateSummary || []) {
      const bp = Math.round((Number(r.rate) || 0) * 100);
      printed[`rate:${bp}:taxable`] = printedPaise(r.taxable);
      printed[`rate:${bp}:gst`] = printedPaise(r.cgst) + printedPaise(r.sgst) + printedPaise(r.igst);
    }
  }
  return {
    bill: {
      taxMode: m,
      lines: (t.items || []).map((i) => ({ quantity: i.qty, price: i.rate, taxRate: i.taxRate })),
      // The invoice row keeps no bill discount. When the screen knew the bill's
      // discount it printed the rows above (discountedInvoice); here it did not,
      // so a stored total that holds a discount shows as total-not-from-lines.
      discount: 0,
    },
    printed,
  };
}

/**
 * An invoice of a bill with a bill discount: its totals print the rows of
 * lib/invoiceBillDiscount (the bill's discount, copied from the bill). As for
 * the receipt, only what is printed is compared, and a bill made under the
 * old GST-before-discount rule is skipped (the core has no answer for it).
 */
function discountedInvoice(invoice, t, m) {
  if (m !== 'NONE' && invoice.sale_gst_after_discount !== true) return { bill: { skip: 'gst-before-discount-rule' }, printed: {} };
  const row = (k) => t.rows.find((x) => x.key === k);
  const printed = {};
  if (row('subtotal')?.means === 'items') printed.subtotal = printedPaise(row('subtotal').amount);
  for (const k of ['discount', 'cgst', 'sgst', 'igst']) if (row(k)) printed[k] = printedPaise(row(k).amount);
  printed.total = printedPaise(t.grand);
  for (const r of t.rateSummary || []) {
    const bp = Math.round((Number(r.rate) || 0) * 100);
    printed[`rate:${bp}:taxable`] = printedPaise(r.taxable);
    printed[`rate:${bp}:gst`] = printedPaise(r.cgst) + printedPaise(r.sgst) + printedPaise(r.igst);
  }
  return {
    bill: {
      taxMode: m,
      lines: (t.items || []).map((i) => ({ quantity: i.qty, price: i.rate, taxRate: i.taxRate })),
      discount: invoice.sale_discount ?? 0,
    },
    printed,
  };
}

/**
 * Fire and forget. `build` is called only when the switch is on (demo shop and
 * the browser flag) and returns { bill, printed } from one of the above, so a
 * shop with the switch off pays for one localStorage read. Never throws.
 */
export function shadowPrinted(where, tenantId, build, billId = null) {
  try {
    if (!shadowEnabled(tenantId)) return Promise.resolve({ status: 'off' });
    const built = build();
    return shadowPrintedBill(where, tenantId, built?.bill, built?.printed, { billId });
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
