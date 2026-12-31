/**
 * The General Ledger report's journals for money paid to suppliers and money
 * received from clients, written to agree with the server's posting
 * (20261023_gl_posts_each_event_once):
 *
 *   gl_post_supplier_payment_row   Dr 2000 Accounts Payable / Cr 1000 Cash & Bank
 *   gl_post_client_payment_row     Dr 1000 Cash & Bank      / Cr 1100 Accounts Receivable
 *
 * One journal per live row, for the row's amount, as the server posts it:
 *   · a soft-deleted row (deleted_at set) posts nothing: a deleted payment, an
 *     edited payment's old rows (edit_supplier_payment deletes, then re-pays
 *     under a new id) and an advance fully used up by apply_supplier_advances
 *     (its -APPn slices carry the money) all have their journal dropped;
 *   · an amount of exactly 0 posts nothing; any other amount posts as it is;
 *   · every live row posts, whatever it is: a payment against a bill, a FIFO
 *     slice (-1, -2 ...), an advance or its unused remainder, an -APPn slice,
 *     money paid with a bill (-PAY), the rest paid when a credit bill is
 *     switched to paid-now (-REST) -- and a credit-note offset (payment_method
 *     CREDIT_NOTE), which the server also posts as Dr 2000 / Cr 1000 although
 *     no money moved. The report shows what the server's GL holds.
 * The account a payment left from (supplier_payments.account_id) does not
 * change the journal: the GL has one cash control account, 1000.
 *
 * Dates, as the server dates them:
 *   supplier payment  COALESCE(date, created_at::date)
 *   client payment    gl_txn_date(date, created_at::date): the first ten
 *                     characters of date when they parse, else created_at's day
 */

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const ISO_DAY = /^\d{4}-\d{2}-\d{2}$/;

/** A valid YYYY-MM-DD day, or null. */
function dayOf(value) {
  if (value == null) return null;
  const s = String(value).slice(0, 10);
  if (!ISO_DAY.test(s)) return null;
  const d = new Date(`${s}T00:00:00Z`);
  if (Number.isNaN(d.getTime()) || d.toISOString().slice(0, 10) !== s) return null;
  return s;
}

/** gl_txn_date(value, fallback): value's day when it parses, else fallback's. */
export const glTxnDate = (value, fallback) => dayOf(value) ?? dayOf(fallback);

const live = (row) => row && !row.deleted_at && r2(row.amount) !== 0;

/**
 * @param sp supplier_payments row: id, amount, date, created_at, deleted_at,
 *           payment_method, supplier_name
 * @returns { date, lines: [{ account, accountCode, debit, credit, description }] }
 *          or null when the server posts nothing for it
 */
export function supplierPaymentGlEntry(sp) {
  if (!live(sp)) return null;
  const amount = r2(sp.amount);
  const offset = String(sp.payment_method || '').toUpperCase() === 'CREDIT_NOTE';
  const description = offset
    ? 'Supplier payment (credit-note offset)'
    : `Supplier payment${sp.supplier_name ? ` · ${sp.supplier_name}` : ''}`;
  return {
    date: dayOf(sp.date) ?? dayOf(sp.created_at),
    lines: [
      { account: 'Accounts Payable', accountCode: '2000', debit: amount, credit: 0, description },
      { account: 'Cash & Bank', accountCode: '1000', debit: 0, credit: amount, description },
    ],
  };
}

/**
 * @param cp client_payments row: id, amount, date, created_at, deleted_at
 * @returns { date, lines } or null when the server posts nothing for it
 */
export function clientPaymentGlEntry(cp) {
  if (!live(cp)) return null;
  const amount = r2(cp.amount);
  const description = 'Client payment received';
  return {
    date: glTxnDate(cp.date, cp.created_at),
    lines: [
      { account: 'Cash & Bank', accountCode: '1000', debit: amount, credit: 0, description },
      { account: 'Accounts Receivable', accountCode: '1100', debit: 0, credit: amount, description },
    ],
  };
}

/**
 * Money paid back to a named client (client_refunds, 20270187
 * gl_post_client_refund_row): Dr 1100 Accounts Receivable / Cr 1000 Cash &
 * Bank, on COALESCE(date, created_at). A walk-in refund (no client) posts
 * NOTHING: the walk-in return's own journal already credited Cash in full.
 *
 * @param rf client_refunds row: id, client_id, amount, date, created_at, deleted_at
 */
export function clientRefundGlEntry(rf) {
  if (!live(rf) || !String(rf.client_id || '').trim()) return null;
  const amount = r2(rf.amount);
  const description = 'Refund paid to client';
  return {
    date: dayOf(rf.date) ?? dayOf(rf.created_at),
    lines: [
      { account: 'Accounts Receivable', accountCode: '1100', debit: amount, credit: 0, description },
      { account: 'Cash & Bank', accountCode: '1000', debit: 0, credit: amount, description },
    ],
  };
}
