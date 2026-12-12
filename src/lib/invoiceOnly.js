/**
 * "Invoice only": a sales invoice that changes nothing.
 *
 * It is the old "Manual bill" under a new switch on the New invoice screen
 * (owner approved the merge, Dec 2026). Same storage as before: a row in
 * `estimates` with doc_type MANUAL_INVOICE and status ACCEPTED, numbered on
 * the device. No sale, no invoice row, so no stock, payment, customer
 * balance, books or GST return is touched. Nothing in this file writes.
 */
import { shopDay } from './estimateView';

/** The stored doc_type. Kept: old rows carry it and the Estimates page reads it. */
export const INVOICE_ONLY_DOC_TYPE = 'MANUAL_INVOICE';

/**
 * Was the page opened for the old Manual bill type? `MANUAL_INVOICE` is the
 * real key the chip used; `MANUAL_BILL` is accepted too, as people say it.
 * Either lands on Sales invoice with the switch on.
 */
export const isLegacyManualType = (t) => t === 'MANUAL_INVOICE' || t === 'MANUAL_BILL';

/** The number, made on the device (unchanged from Manual bill). */
export const invoiceOnlyNumber = (now = Date.now()) => `MB-${now.toString(36).toUpperCase()}`;

/**
 * Customer is required: a name that is blank, or just "Walk-in", is not a
 * customer an invoice can be shared with.
 */
export const invoiceOnlyPartyMissing = (party) => {
  const name = String(party?.name || '').trim();
  return !name || /^walk[\s-]?in( customer)?$/i.test(name);
};

/**
 * Should a saved estimate row show on the Invoices list as "Invoice only"?
 * A manual bill that was rejected, or converted into a real sale (whose own
 * invoice is already listed), is left out.
 */
export const isInvoiceOnlyEstimate = (e) =>
  !!e && e.doc_type === INVOICE_ONLY_DOC_TYPE && !e.deleted_at
  && e.status !== 'REJECTED' && e.status !== 'CONVERTED';

/**
 * The estimate row as the shape the Invoices list and the invoice template
 * read. `paid_amount` is 0 and `payment_status` is null: no payment is kept.
 * The id is prefixed so it can never collide with an invoice id.
 */
export const invoiceOnlyRow = (e) => ({
  id: `invoice-only:${e.id}`,
  estimate_id: e.id,
  invoice_only: true,
  invoice_number: e.estimate_number,
  invoice_date: shopDay(e.estimate_date) || shopDay(e.created_at) || null,
  client_id: e.client_id || null,
  client_name: e.client_name || null,
  client_gstin: e.client_gstin || null,
  place_of_supply: e.place_of_supply || '',
  items: e.items || [],
  taxable_amount: e.taxable_amount, tax_total: e.tax_total,
  cgst_amount: e.cgst_amount, sgst_amount: e.sgst_amount, igst_amount: e.igst_amount,
  round_off: e.round_off, grand_total: e.grand_total, is_interstate: e.is_interstate,
  notes: e.notes || null,
  paid_amount: 0,
  payment_status: null,
});

/**
 * What the invoice template prints for one. `payment_status: 'PAID'` is what
 * Manual bill always passed: it keeps the UPI "scan to pay" box off a bill
 * that collects nothing. No `id`, so a WhatsApp share carries no view link
 * (that link is for real invoices only).
 */
export const invoiceOnlyPrintBill = (row) => ({
  invoice_number: row.invoice_number, invoice_date: row.invoice_date, client_name: row.client_name,
  client_gstin: row.client_gstin || null, place_of_supply: row.place_of_supply || '',
  items: row.items || [], taxable_amount: row.taxable_amount, tax_total: row.tax_total,
  cgst_amount: row.cgst_amount, sgst_amount: row.sgst_amount, igst_amount: row.igst_amount,
  round_off: row.round_off, grand_total: row.grand_total, is_interstate: row.is_interstate,
  notes: row.notes || null, payment_status: 'PAID',
});

export const invoiceOnlyClient = (bill) => ({ name: bill.client_name, gst_no: bill.client_gstin, state: bill.place_of_supply });
