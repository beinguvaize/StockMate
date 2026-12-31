/**
 * Edit and delete of a bill (a sale): which bill a row is, whether it can be
 * changed now, and what deleting it does. Pure: nothing here reads or writes.
 *
 * The server decides (delete_sale, 20270134; edit_sale): these rules only
 * keep the screens from offering what the server will refuse, and say why in
 * the same words. The figures are display only, like owesAfter for payments.
 *
 * A bill is stored twice: the sale, and for a named client with money owed an
 * automatic invoice 'INV-' + sale id (process_sale / edit_sale). That
 * automatic invoice is NOT a GST tax invoice: it is the same bill. A GST tax
 * invoice is one issued on purpose (convert_sale_to_invoice): a different id,
 * a number from the series, a client GSTIN. Same rule as edit_sale.
 */

import { E_INVOICING_LIVE } from './eInvoice';

export const autoInvoiceId = (saleId) => `INV-${saleId}`;

const live = (r) => r && !r.deleted_at;
const up = (v) => String(v || '').toUpperCase();
const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };

/** IRN states that mean one exists or is on its way (delete_sale refuses these). */
const IRN_BUSY = new Set(['SUCCESS', 'PENDING', 'PROCESSING']);
export const hasIrn = (inv) => !!inv && (!!inv.irn || IRN_BUSY.has(up(inv.irn_status)));

/** The live GST tax invoice issued for a sale, or null. */
export function gstInvoiceOf(sale, invoices) {
  if (!sale) return null;
  const auto = autoInvoiceId(sale.id);
  return (invoices || []).find((i) => live(i) && i.id !== auto
    && (String(i.sale_id || '') === String(sale.id) || (sale.invoice_id && i.id === sale.invoice_id))) || null;
}

/** Any live invoice of the sale (the automatic one too) with an IRN, or null. */
export function irnInvoiceOf(sale, invoices) {
  if (!sale) return null;
  return (invoices || []).find((i) => live(i) && String(i.sale_id || '') === String(sale.id) && hasIrn(i)) || null;
}

const invoiceLabel = (inv) => String(inv?.invoice_number || inv?.id || '').replace(/^#+/, '');

const NO_E_INVOICE = 'E-invoicing is not available yet: no e-invoice was made on the GST portal.';

export const REASONS = {
  returned: 'This bill has a return. Undo the return first (Sales, Returns), then the bill can be changed or deleted.',
  gst: (inv) => `${invoiceLabel(inv)} is a GST invoice. Its number has to stay in your series, so it cannot be changed or deleted here. Fixing it needs a credit note, which bookledger cannot make yet.`,
  // Not live: the mark in the books came from no portal. The server still
  // refuses these bills (BILL_HAS_IRN), so the block stays and says why.
  get irnExtra() {
    return E_INVOICING_LIVE
      ? ' It has an e-invoice number (IRN), which is cancelled on the GST portal within 24 hours.'
      : ` It is also marked for an e-invoice (IRN). ${NO_E_INVOICE}`;
  },
  irn: (inv) => (!E_INVOICING_LIVE
    ? `${invoiceLabel(inv)} is marked for an e-invoice (IRN), so it cannot be changed or deleted here. ${NO_E_INVOICE}`
    : `${invoiceLabel(inv)} has an e-invoice number (IRN), or one is being generated, so it cannot be changed or deleted here. An IRN is cancelled on the GST portal within 24 hours.`),
  standalone: (inv) => `${invoiceLabel(inv)} was made on the Invoices page. No server function changes or deletes an invoice yet, so it cannot be changed or deleted here.`,
  voided: 'This bill was voided. It cannot be changed.',
  noRights: 'Needs the Sales edit permission. Ask the shop owner.',
  offline: 'Deleting a bill needs the internet. Connect, then try again.',
};

/**
 * What a client-statement row is, for its ⋮ menu.
 *   { kind: 'sale', sale, invoice }        a bill (credit or counter, with or without its INV- invoice)
 *   { kind: 'invoice', invoice, sale, reason }  a GST / IRN / Invoices-page invoice: Open only
 *   null                                   not a bill (payment, return, brought forward)
 */
export function billTargetFor(row, { sales, invoices } = {}) {
  if (!row || (row.type !== 'SALE' && row.type !== 'INVOICE')) return null;
  const saleById = (id) => (sales || []).find((s) => String(s.id) === String(id)) || null;
  if (row.type === 'SALE') {
    const id = String(row.id).replace(/-cash-debit$/, '');
    const sale = saleById(id);
    return sale && live(sale) ? { kind: 'sale', sale, invoice: null } : null;
  }
  const inv = (invoices || []).find((i) => i.id === row.id);
  if (!inv) return null;
  const sale = inv.sale_id ? saleById(inv.sale_id) : null;
  if (sale && live(sale) && inv.id === autoInvoiceId(sale.id) && !gstInvoiceOf(sale, invoices)) {
    return { kind: 'sale', sale, invoice: inv };
  }
  const reason = hasIrn(inv) && inv.id !== (sale && autoInvoiceId(sale.id))
    ? REASONS.gst(inv) + REASONS.irnExtra
    : hasIrn(inv) ? REASONS.irn(inv)
      : inv.sale_id ? REASONS.gst(inv) : REASONS.standalone(inv);
  return { kind: 'invoice', invoice: inv, sale, reason };
}

/**
 * Can this bill be edited / deleted right now, and if not, why.
 *   returnedSaleIds  Set of sale ids with a live return
 *   canEdit          the Sales edit permission
 *   hold             lib/moneyGate holdGate result
 *   offline          desktop with no connection (delete needs the server)
 * Returns { edit: reason|'' , del: reason|'' }; '' means allowed.
 */
export function billBlocks(sale, { invoices, returnedSaleIds, canEdit = true, hold = null, offline = false } = {}) {
  if (!sale) return { edit: 'Bill not found.', del: 'Bill not found.' };
  const gst = gstInvoiceOf(sale, invoices);
  const irn = irnInvoiceOf(sale, invoices);
  const returned = !!returnedSaleIds?.has?.(sale.id);
  const fixed = returned ? REASONS.returned
    : gst ? REASONS.gst(gst) + (hasIrn(gst) ? REASONS.irnExtra : '')
      : irn ? REASONS.irn(irn) : '';
  const voided = !!sale.voided_at || up(sale.paymentStatus) === 'VOIDED';
  const edit = fixed || (voided ? REASONS.voided : '') || (!canEdit ? REASONS.noRights : '') || (hold?.held ? hold.reason : '');
  const del = fixed || (!canEdit ? REASONS.noRights : '') || (hold?.held ? hold.reason : '') || (offline ? REASONS.offline : '');
  return { edit, del };
}

/** The bill's own money (taken with it at the counter), as post_sale_to_ledger posts it. */
export function ownMoney(sale) {
  if (!sale || up(sale.paymentMethod) === 'CREDIT') return 0;
  return Math.max(0, num(sale.paidAmount) - num(sale.receipt_paid));
}

/**
 * What deleting the bill does, for the dialog.
 *   balance  clients.outstanding_balance when the page has it, else null
 * The client's balance drops by the bill less its own money: receipts stay
 * receipts and the server spreads them over the other bills.
 */
export function billDeleteEffect(sale, balance = null) {
  const items = Array.isArray(sale?.items) ? sale.items : [];
  const products = new Set(items.map((i) => i.productId || i.product_id || i.id).filter(Boolean)).size;
  const pieces = items.reduce((s, i) => s + num(i.quantity), 0);
  const total = num(sale?.totalAmount);
  const own = ownMoney(sale);
  const drop = Math.max(0, total - own);
  const known = balance !== null && balance !== undefined && Number.isFinite(Number(balance));
  return {
    total,
    credit: up(sale?.paymentMethod) === 'CREDIT',
    method: up(sale?.paymentMethod),
    products,
    pieces,
    own,
    drop,
    before: known ? Number(balance) : null,
    after: known ? Math.round((Number(balance) - drop) * 100) / 100 : null,
  };
}

/** A short bill reference as the Sales list shows it: the part after the last dash. */
export const billRef = (id) => String(id || '').split('-').pop();

/** The server's stable refusal code (HINT), when the error carries one. */
export const refusalCode = (err) => (err && typeof err === 'object' ? err.hint || err.details?.hint || null : null);
