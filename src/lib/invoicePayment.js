/**
 * Record payment on an invoice: one call to the server's payment function.
 * ==========================================================================
 *
 * Before this, the Invoices page wrote the invoice row itself: the full
 * balance set it PAID, anything less wrote paid_amount and PARTIAL. The
 * invoices table has no money trigger, so neither write made a receipt, moved
 * the bill (sales row), the client's balance or the cash book -- and the next
 * receipt for that client re-spread its bills and wrote the invoice back.
 *
 * Now the money goes through the same server functions the rest of the app
 * uses, and the browser writes no paid amount of its own:
 *
 *   a client's bill   settle_client_payment, with p_bills = [the bill]. The
 *                     customer screen's Collect payment: ONE receipt, put on
 *                     this bill first (credit bills too), the bill's and its
 *                     invoices' paid amounts, the client's balance and the
 *                     cash book, all by the server. Refuses a voided or
 *                     deleted bill, or a bill of another client.
 *   a walk-in bill    settle_sale_payment (there is no client to hold a
 *                     receipt): the bill's paid amount, its INV- invoice and
 *                     a "Collection on sale" cash-book entry.
 *
 * Both carry a resend-safe id (p_id / p_op_id) from lib/resendKeys: pressing
 * Record again after an error resends the same id, and the server records it
 * once even if the first try had landed. A queued payment keeps its id in the
 * outbox, so a replay is also recorded once.
 *
 * WHERE IT GOES (desktop, and a web shop that bills from the device)
 *   The payment is put in the outbox first, the figures on screen and on the
 *   device move at once, and the sync engine sends it. The outbox is FIFO, so
 *   a payment on a bill still waiting to be sent goes after that bill.
 *
 * WHEN IT IS HELD
 *   Online, a payment on a figure the server has not confirmed is held
 *   (lib/moneyGate), as every other payment is. Offline on a local-first
 *   install it is not: the owner accepted that the server checks it when it
 *   syncs, and a refusal then shows in Sync Diagnostics.
 */
import { invoiceOutstanding } from './invoiceList';

/** The resend key: the same invoice and amount is the same payment until confirmed. */
export const invoicePaymentKey = (invoiceId, amount) => `INVPAY|${invoiceId}|${Number(amount)}`;

const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const isWalkIn = (id) => !id || id === 'WALKIN';
const refusal = (message, code) => Object.assign(new Error(message), { code, local: true });

/**
 * Which server function, with which arguments. Pure: no network, no state.
 * Returns { error } when the payment cannot be put on the books from here.
 *
 * `sale` is the invoice's bill as this screen has it (may be missing: not
 * loaded, or a bill still waiting to be sent -- the server decides then).
 */
export function planInvoicePayment({ invoice, sale = null, amount, tenantId, userId = null, today, opId }) {
  const amt = round2(amount);
  if (!invoice?.id) return { error: refusal('No invoice to record the payment on.', 'NO_INVOICE') };
  if (!(amt > 0)) return { error: refusal('Enter an amount above zero.', 'BAD_AMOUNT') };
  const out = invoiceOutstanding(invoice);
  if (amt > round2(out) + 0.004) {
    return { error: refusal(`That is more than this bill's balance. Up to ${round2(out).toFixed(2)}.`, 'ABOVE_BALANCE') };
  }
  const st = String(invoice.status || '').toUpperCase();
  if (invoice.deleted_at || st === 'CANCELLED' || st === 'VOID' || st === 'VOIDED') {
    return { error: refusal('This invoice was cancelled, so a payment cannot be recorded on it.', 'INVOICE_NOT_LIVE') };
  }
  // No bill behind the invoice: neither payment function can put money on it,
  // and writing the invoice row alone is what left the books behind before.
  if (!invoice.sale_id) {
    return {
      error: refusal(
        isWalkIn(invoice.client_id)
          ? 'This invoice has no bill behind it, so a payment cannot be recorded on it here.'
          : 'This invoice has no bill behind it, so a payment cannot be put on it here. Record it on the customer\'s account (Collect payment) instead.',
        'INVOICE_HAS_NO_BILL',
      ),
    };
  }
  // A voided or deleted bill. The client path's server refuses this itself;
  // the walk-in path's does not, so it is refused here for both.
  if (sale && (sale.voided_at || sale.deleted_at)) {
    return { error: refusal('This bill was voided or deleted, so a payment cannot be recorded on it.', 'BILL_NOT_LIVE') };
  }

  const clientId = sale && Object.prototype.hasOwnProperty.call(sale, 'shopId')
    ? (isWalkIn(sale.shopId) ? null : sale.shopId)
    : (isWalkIn(invoice.client_id) ? null : invoice.client_id);

  if (clientId) {
    return {
      fn: 'settle_client_payment',
      saleId: invoice.sale_id,
      clientId,
      amount: amt,
      payload: {
        p_id: opId,
        p_tenant_id: tenantId,
        p_client_id: clientId,
        p_amount: amt,
        p_date: today,
        p_method: 'CASH',
        p_notes: `Payment on invoice ${invoice.invoice_number || invoice.id}`,
        p_recorded_by: userId,
        p_bills: [String(invoice.sale_id)],
      },
    };
  }
  return {
    fn: 'settle_sale_payment',
    saleId: invoice.sale_id,
    clientId: null,
    amount: amt,
    payload: {
      p_sale_id: invoice.sale_id,
      p_amount: amt,
      p_tenant_id: tenantId,
      p_method: 'CASH',
      p_date: today,
      p_op_id: opId,
    },
  };
}

/**
 * What the screen shows until the server's copy lands: the invoice, its bill
 * and the client moved by the amount. Display only -- the server recomputes
 * every one of these when the payment reaches it.
 */
export function optimisticAfterPayment({ invoice, sale = null, client = null, amount }) {
  const amt = round2(amount);
  const total = round2(invoice?.grand_total);
  const paid = Math.min(total, round2((Number(invoice?.paid_amount) || 0) + amt));
  const rows = {
    invoice: { ...invoice, paid_amount: paid, payment_status: paid >= total ? 'PAID' : 'PARTIAL' },
    sale: null,
    client: null,
  };
  if (sale) {
    const sTotal = round2(sale.totalAmount);
    const sPaid = Math.min(sTotal, round2((Number(sale.paidAmount) || 0) + amt));
    rows.sale = { ...sale, paidAmount: sPaid, paymentStatus: sPaid >= sTotal ? 'PAID' : 'PARTIAL' };
  }
  if (client) {
    rows.client = { ...client, outstanding_balance: Math.max(0, round2((Number(client.outstanding_balance) || 0) - amt)) };
  }
  return rows;
}

/**
 * Send (or queue) one invoice payment. Every outcome is named; none is
 * guessed:
 *
 *   held            online and a figure is unconfirmed: nothing sent
 *   refused         this screen cannot put it on the books (plan error)
 *   notSaved        the device could not keep it and there is no connection
 *   queued          on disk, in the outbox behind anything already there
 *   sent            the server recorded it
 *   rejected        the server refused, in its own words
 *   queuedAfterDrop the connection dropped; kept for replay under the same id
 *   unconfirmed     the connection dropped and it could not be kept: the
 *                   server MAY have it (never "Not saved")
 *
 * deps: { localCopy, offline, gate, keys, restRpc, queueFirst,
 *         queueAfterTransportFailure, isOfflineError }
 */
export async function sendInvoicePayment(deps, args) {
  const { localCopy, offline, gate, keys, restRpc, queueFirst, queueAfterTransportFailure, isOfflineError } = deps;
  const isOffline = typeof offline === 'function' ? !!offline() : false;

  // Online: never act on an unconfirmed figure. Offline on a device that
  // keeps its own copy: the server checks it at sync time instead.
  if (gate?.held && !(localCopy && isOffline)) {
    return { kind: 'held', error: gate.error || Object.assign(new Error(gate.reason || 'Waits for the latest figures.'), { held: true }) };
  }

  const key = invoicePaymentKey(args.invoice?.id, args.amount);
  const opId = keys.take(key);
  const plan = planInvoicePayment({ ...args, opId });
  if (plan.error) { keys.done(key); return { kind: 'refused', error: plan.error }; }

  const op = { table: plan.fn, type: 'rpc', payload: plan.payload };

  if (localCopy) {
    const q = await queueFirst(op, `invoicePayment ${args.invoice.id}`);
    if (q.stop) return { kind: 'notSaved', stop: q.stop, error: q.stop.error, plan };
    if (q.queued) {
      keys.done(key);
      return { kind: 'queued', plan, opIds: q.opIds || [] };
    }
    // Could not keep it on the device, but online: send it now.
  }

  let res;
  try {
    res = await restRpc(plan.fn, plan.payload);
  } catch (err) {
    res = { error: err };
  }
  const error = res?.error || null;
  if (!error) {
    keys.done(key);
    return { kind: 'sent', plan, data: res?.data ?? null };
  }
  if (isOfflineError(error)) {
    if (localCopy && await queueAfterTransportFailure(op, `invoicePayment ${args.invoice.id}`)) {
      keys.done(key);
      return { kind: 'queuedAfterDrop', plan };
    }
    console.error('[invoicePayment] server unreachable and not queued:', error);
    return { kind: 'unconfirmed', error, plan };
  }
  // Refused: the call rolled back whole, so its id holds no claim and the
  // next press may reuse it.
  console.error(`[invoicePayment] ${plan.fn} refused:`, error);
  return { kind: 'rejected', error, plan };
}
