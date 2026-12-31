/**
 * The invoice of a bill that is still waiting on this device.
 *
 * A sales invoice made on the New invoice screen is a bill: it saves through
 * process_sale (useSales.placeSale). Where bills are kept on the device
 * (desktop, or a web shop with local-first saving on) the bill is queued in
 * the outbox and sent by the sync engine. The server then writes the bill's
 * invoice itself, id 'INV-' + the bill's id, for every bill of a named client
 * (20270176), and gives it its number (tg_invoices_bill_number) at that
 * moment.
 *
 * So the invoice the server WILL write is known now, except its number. This
 * builds that row for the device copy, so the invoice shows in the Invoices
 * list at once. It has the server's id, so the server's row replaces it when
 * it is read back after the sync: one invoice, never two.
 *
 * The number is NOT made up on the device: two devices, or a device and the
 * server, could print the same number. Until the server's row arrives the
 * invoice has no number (invoice_number null), and that is what marks it as
 * waiting. Every row the server writes has a number, and the cache merges the
 * server's row over this one, so no flag is left behind after the sync.
 */

const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/** The id process_sale gives a bill's invoice. */
export const invoiceIdForSale = (saleId) => `INV-${saleId}`;

/**
 * The words shown where the number will go, and why the actions are off.
 */
export const WAITING_NUMBER = 'Number on sync';
export const WAITING_REASON =
  'Saved on this device. It gets its invoice number when it reaches the server, at the next sync. '
  + 'Print, share, payment, e-Way bill and the other actions open then.';

/**
 * A bill's invoice still waiting to be sent: built on this device, with no
 * number yet. A row read from the server always has a number.
 */
export function isWaitingInvoice(inv) {
  if (!inv || inv.invoice_number) return false;
  const saleId = inv.sale_id;
  return !!saleId && inv.id === invoiceIdForSale(saleId);
}

/**
 * The invoice row the server will write for a queued bill, or null when it
 * will write none.
 *
 * Follows process_sale's own rules (20270176 and its paid-amount block):
 *   - only a bill of a client that exists in the shop gets one (walk-in: none)
 *   - paid >= total: PAID and paid = total; some paid: PARTIAL; none: UNPAID
 *   - grand_total is the total rounded to paise; invoice_date is the bill's date
 *
 * @param {object} p
 * @param {string} p.saleId       the queued bill's id (process_sale p_id)
 * @param {string} p.tenantId
 * @param {object|null} p.client  the client from the shop's list (must have id)
 * @param {Array}  p.items        the bill's lines as process_sale gets them
 * @param {number} p.totalAmount
 * @param {number} p.paidAmount
 * @param {string} p.date         YYYY-MM-DD
 * @param {string} [p.now]        ISO time, for created_at
 */
export function waitingInvoiceRow({ saleId, tenantId, client, items = [], totalAmount, paidAmount, date, now }) {
  if (!saleId || !tenantId || !client?.id) return null;
  const total = round2(totalAmount);
  const paidIn = Math.max(0, round2(paidAmount));
  let status; let paid;
  if (paidIn >= total) { status = 'PAID'; paid = total; }
  else if (paidIn > 0) { status = 'PARTIAL'; paid = paidIn; }
  else { status = 'UNPAID'; paid = 0; }
  const at = now || new Date().toISOString();
  return {
    id: invoiceIdForSale(saleId),
    tenant_id: tenantId,
    invoice_number: null,
    client_id: client.id,
    client_name: client.name || null,
    sale_id: saleId,
    invoice_date: date,
    grand_total: total,
    amount: total,
    paid_amount: paid,
    payment_status: status,
    items: Array.isArray(items) ? items : [],
    // A paid bill is not a delivery waiting to go out (20270176).
    delivery_status: total - paid > 0 ? 'PENDING' : null,
    created_at: at,
    updated_at: at,
    deleted_at: null,
  };
}

/**
 * The lines of a bill as process_sale stores them (useSales.placeSale's own
 * mapping), from the document screen's line items.
 */
export function saleItemsForInvoice(lines = []) {
  return lines.map((i) => ({
    id: i.productId || i.id,
    quantity: i.quantity,
    name: i.name,
    rate: i.price ?? i.rate ?? 0,
    taxRate: Number(i.taxRate ?? i.tax_rate ?? 0),
    cess: Number(i.cess ?? i.cess_rate ?? 0),
    hsn: i.hsn || i.hsn_code || null,
  }));
}
