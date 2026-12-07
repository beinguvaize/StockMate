/**
 * The General Ledger report's journals for sales, the money that comes in
 * for them, and sales returns, written to agree with the server's posting:
 *
 *   gl_post_sale_row (20261023_gl_posts_each_event_once)
 *     Dr 1100 Accounts Receivable   totalAmount        ALWAYS, never Cash
 *     Cr 4000 Sales Revenue         totalAmount - GST
 *     Cr 2200 Output GST            GST                only when GST > 0
 *     Dr 5000 COGS / Cr 1200 Inventory   totalCogs     only when > 0
 *   Nothing at all (COGS included) for a deleted or voided sale, a status or
 *   paymentStatus of VOIDED, VOID, CANCELLED, FAILED or REFUNDED, or a total
 *   of exactly 0. Dated gl_txn_date(date): the first ten characters.
 *
 *   gl_post_sale_receipt_row, one per cash-ledger (account_transactions) row
 *   with ref_type SALE and a non-zero amount, dated that row's date:
 *     IN   Dr 1000 Cash & Bank / Cr 1100 Receivables   (sale receipt)
 *     OUT  Dr 1100 Receivables / Cr 1000 Cash & Bank   (sale refund)
 *   The cash ledger holds the counter money: what was paid at the till and
 *   every later collection on a cash/UPI/bank bill (settle_sale_payment,
 *   settle_client_payment raise paidAmount, post_sale_to_ledger writes the
 *   row). Money for a CREDIT bill is a client_payments row instead, journalled
 *   by lib/glPaymentLines -- the server posts each rupee once, and so does
 *   the report.
 *
 *   The inferred receipt (history step 2b of the same migration): a sale rung
 *   before the cash ledger recorded sales has no ledger row, so the server
 *   posted Dr 1000 / Cr 1100 for its paidAmount on the sale's day -- for a
 *   posted sale whose paymentMethod is not CREDIT or UDHAAR and that has no
 *   SALE ledger row at all. A later real ledger row drops it.
 *
 *   gl_post_sales_returns (20260930_one_definition_of_gst, as live)
 *     Dr 4000 Sales Revenue         total_amount - GST
 *     Dr 2200 Output GST            GST                only when GST > 0
 *     Cr 1100 Receivables           total_amount       return for a client (client_id set)
 *     Cr 1000 Cash & Bank           total_amount       walk-in return
 *     Dr 1200 Inventory / Cr 5000 COGS   sum(quantity * cost_price), when > 0
 *   Nothing for a total of exactly 0. Dated the return's date.
 *
 * GST is the server's sale_gst_amount / sales_return_gst_amount, restated
 * here only to SHOW the journal the server already posted (the report cannot
 * call it per row). NONE mode: 0. Per live line with tax_rate > 0:
 *   INCLUSIVE  line_total - line_total / (1 + rate/100)
 *   otherwise  line_total * rate/100            (EXCLUSIVE, the default)
 * summed, rounded to paise, and 0 if negative or larger than the bill.
 */

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const ISO_DAY = /^\d{4}-\d{2}-\d{2}$/;

/** The server's VOIDED/VOID/... set, shared by gl_post_sale_row and get_pl_ranged. */
const DEAD_STATES = new Set(['VOIDED', 'VOID', 'CANCELLED', 'FAILED', 'REFUNDED']);
const up = (v) => String(v ?? '').toUpperCase();

/** A valid YYYY-MM-DD day from the first ten characters, or null. */
function dayOf(value) {
  if (value == null) return null;
  const s = String(value).slice(0, 10);
  if (!ISO_DAY.test(s)) return null;
  const d = new Date(`${s}T00:00:00Z`);
  if (Number.isNaN(d.getTime()) || d.toISOString().slice(0, 10) !== s) return null;
  return s;
}

/** Does the server post a journal for this sale (gl_post_sale_row's exclusions)? */
export function isGlPostedSale(s) {
  if (!s || s.deleted_at || s.voided_at) return false;
  if (DEAD_STATES.has(up(s.status)) || DEAD_STATES.has(up(s.paymentStatus))) return false;
  return (Number(s.totalAmount) || 0) !== 0;
}

/** One rule for sale and return GST: the server's, clamp included. */
function gstOf(lines, taxMode, total) {
  const mode = up(taxMode || 'EXCLUSIVE');
  if (mode === 'NONE') return 0;
  let g = 0;
  for (const li of lines || []) {
    if (!li || li.deleted_at) continue;
    const rate = Number(li.tax_rate) || 0;
    if (rate <= 0) continue;
    const lt = Number(li.line_total) || 0;
    g += mode === 'INCLUSIVE' ? lt - lt / (1 + rate / 100) : lt * (rate / 100);
  }
  g = r2(g);
  return g < 0 || g > (Number(total) || 0) ? 0 : g;
}

/** sale_gst_amount(sale, tax_mode, total) over the sale's sale_items rows. */
export const saleGstAmount = (items, taxMode, total) => gstOf(items, taxMode, total);

/** sales_return_gst_amount over the return's sales_return_items rows (billed rate). */
export const returnGstAmount = (items, taxMode, total) => gstOf(items, taxMode, total);

const line = (account, accountCode, debit, credit, description) => ({ account, accountCode, debit, credit, description });

/**
 * @param s       sales row: id, date, totalAmount, totalCogs, status,
 *                paymentStatus, voided_at, deleted_at
 * @param items   that sale's sale_items rows: line_total, tax_rate, deleted_at
 * @param taxMode business_profile.tax_mode (null = EXCLUSIVE)
 * @returns { date, lines, cogsLines, gst } or null when the server posts nothing.
 *          lines = the sale itself, cogsLines = its COGS pair (same journal on
 *          the server, shown as COGS rows in the report).
 */
export function saleGlEntry(s, items, taxMode) {
  if (!isGlPostedSale(s)) return null;
  const total = r2(s.totalAmount);
  const cogs = Number(s.totalCogs) || 0;
  const gst = saleGstAmount(items, taxMode, total);
  const description = 'Sale';
  const lines = [
    line('Accounts Receivable', '1100', total, 0, description),
    line('Sales Revenue', '4000', 0, r2(total - gst), description),
  ];
  if (gst > 0) lines.push(line('Output GST', '2200', 0, gst, description));
  const cogsLines = cogs > 0
    ? [
      line('Cost of Goods Sold', '5000', r2(cogs), 0, 'Cost of Goods Sold'),
      line('Inventory', '1200', 0, r2(cogs), 'Inventory reduction'),
    ]
    : [];
  return { date: dayOf(s.date), lines, cogsLines, gst };
}

/**
 * @param a account_transactions row: id, date, direction, amount, ref_type
 * @returns { date, lines } or null when the server posts nothing for it
 */
export function saleReceiptGlEntry(a) {
  if (!a || a.ref_type !== 'SALE') return null;
  const amount = r2(a.amount);
  if (amount === 0) return null;
  const isIn = up(a.direction || 'IN') === 'IN';
  const description = isIn ? 'Sale receipt' : 'Sale refund';
  return {
    date: dayOf(a.date),
    lines: isIn
      ? [line('Cash & Bank', '1000', amount, 0, description), line('Accounts Receivable', '1100', 0, amount, description)]
      : [line('Accounts Receivable', '1100', amount, 0, description), line('Cash & Bank', '1000', 0, amount, description)],
  };
}

/**
 * The receipt the server inferred for a sale that has no cash-ledger row.
 * @param s           sales row (paidAmount, paymentMethod and the posting fields)
 * @param hasLedgerRow whether any account_transactions SALE row names this sale
 * @returns { date, lines } or null
 */
export function inferredSaleReceiptGlEntry(s, hasLedgerRow) {
  if (hasLedgerRow || !s || s.deleted_at || s.voided_at) return null;
  if (DEAD_STATES.has(up(s.status)) || DEAD_STATES.has(up(s.paymentStatus))) return null;
  const method = up(s.paymentMethod);
  if (method === 'CREDIT' || method === 'UDHAAR') return null;
  const paid = r2(s.paidAmount);
  if (!(paid > 0)) return null;
  const description = 'Sale receipt (inferred from the sale)';
  return {
    date: dayOf(s.date),
    lines: [line('Cash & Bank', '1000', paid, 0, description), line('Accounts Receivable', '1100', 0, paid, description)],
  };
}

/**
 * Is this return's bill voided (sale_void_for_books, 20270167)? The server
 * drops a voided bill's return journals with the bill's own. `r.sale` is the
 * embedded bill (voided_at, status, paymentStatus); a return with no bill is
 * never on a voided one. A deleted bill is not counted, as on the server.
 */
export function isReturnOnVoidedBill(r) {
  const s = r?.sale;
  if (!s || r.sale_id == null) return false;
  return Boolean(s.voided_at) || DEAD_STATES.has(up(s.status)) || DEAD_STATES.has(up(s.paymentStatus));
}

/**
 * @param r       sales_returns row: id, date, total_amount, client_id, sale_id,
 *                sale (embedded bill: voided_at, status, paymentStatus)
 * @param items   its sales_return_items rows: line_total, tax_rate, quantity,
 *                cost_price, deleted_at
 * @returns { date, lines, cogsLines, gst } or null for a zero return or one
 *          whose bill is voided (no journal on the server)
 */
export function salesReturnGlEntry(r, items, taxMode) {
  const total = r2(r?.total_amount);
  if (!r || total === 0) return null;
  if (isReturnOnVoidedBill(r)) return null;
  const gst = returnGstAmount(items, taxMode, total);
  let cost = 0;
  for (const li of items || []) {
    if (!li || li.deleted_at) continue;
    cost += (Number(li.quantity) || 0) * (Number(li.cost_price) || 0);
  }
  cost = r2(cost);
  const toClient = r.client_id != null && r.client_id !== '';
  const description = 'Sales return';
  const lines = [line('Sales Revenue', '4000', r2(total - gst), 0, description)];
  if (gst > 0) lines.push(line('Output GST', '2200', gst, 0, description));
  lines.push(toClient
    ? line('Accounts Receivable', '1100', 0, total, description)
    : line('Cash & Bank', '1000', 0, total, description));
  const cogsLines = cost > 0
    ? [
      line('Inventory', '1200', cost, 0, 'Returned stock'),
      line('Cost of Goods Sold', '5000', 0, cost, 'Return cost reversed'),
    ]
    : [];
  return { date: dayOf(r.date), lines, cogsLines, gst };
}
