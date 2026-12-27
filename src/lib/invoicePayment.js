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
 * WHEN THE ANSWER IS LOST
 *   A payment sent straight to the server is noted on the device first, with the
 *   client payments (lib/unsurePayments), so a reload, another page and the
 *   client's own account know of it. While that note stands the next payment goes
 *   under its id: the server takes an id once, so only one of the two is ever
 *   recorded, and when it was the earlier one takeRepeat says so.
 *   hooks/useInvoicePay looks the payment up and reads the invoice again.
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
import { mayHaveCommitted } from './serverReach';
import { amountsTried, clearPending, keepPending, keepSending, pendingPayment, walkInParty } from './unsurePayments';

/** The resend key: the same invoice and amount is the same payment until confirmed. */
export const invoicePaymentKey = (invoiceId, amount) => `INVPAY|${invoiceId}|${Number(amount)}`;

const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const isWalkIn = (id) => !id || id === 'WALKIN';
const refusal = (message, code) => Object.assign(new Error(message), { code, local: true });

/** The client a payment on this invoice is filed under; null for a walk-in bill. */
export const payingClient = (invoice, sale = null) => {
  const id = sale && Object.prototype.hasOwnProperty.call(sale, 'shopId') ? sale.shopId : invoice?.client_id;
  return isWalkIn(id) ? null : id;
};
/** Whose note (lib/unsurePayments) a payment on this invoice is; null when it cannot be paid here. */
export const paymentParty = (invoice, sale = null) => (invoice?.sale_id
  ? payingClient(invoice, sale) || walkInParty(invoice.sale_id) : null);

// Invoice id -> the earlier payment the server already had, when the last one sent was only a repeat of it.
const repeats = new Map();
/** { amount, deleted, id } once (a walk-in bill's: walkIn, way; { oneOf: amounts } when the server cannot say which), when the last payment on this invoice recorded nothing new; else null. */
export function takeRepeat(invoiceId) {
  const found = repeats.get(invoiceId) || null;
  repeats.delete(invoiceId);
  return found;
}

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

  const clientId = payingClient(invoice, sale);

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
 * Can a queued payment on this invoice go under the noted payment's id? Not when the note names
 * another bill, or when more than one amount went out under the id: the server may have taken the
 * other one, and nobody reads the answer to a queued payment. A note from the client's screens names no bill.
 */
export const canTakePlace = (prior, invoice) => (prior.bill == null || String(prior.bill) === String(invoice?.sale_id)) && amountsTried(prior).length === 1;
/** Is this what the noted payment was: one that can take its place, of the same amount? */
export const isSamePayment = (prior, { invoice, amount }) => canTakePlace(prior, invoice) && round2(prior.amount) === round2(amount);

/**
 * The server took this id before. Which payment was that? null: this one (the browser itself may
 * send a call twice when the connection is cut). Else the earlier one, for takeRepeat.
 *
 * A client's payment: the server says its amount, 0 when it was deleted since. A walk-in's: only
 * what is paid on the bill now, so it is held against what was paid before the first try
 * (`before`) and at this one (`now`). The two do not fit one amount, as when another till took money: { oneOf }, all that were tried.
 */
function repeatOf(answer, amount, earlier, { before, now }) {
  const had = answer.payment_row_amount;
  if (had != null) {
    if (round2(had) === amount && !earlier.includes(amount)) return null;
    return { amount: Number(had) || earlier[0], deleted: !Number(had) };
  }
  if (answer.paid_amount == null) return { amount: earlier[0], deleted: false };
  const since = round2(answer.paid_amount - before);
  const justNow = round2(answer.paid_amount - now);
  if (earlier.every((a) => a === amount)) return { amount, deleted: false };
  if (earlier.includes(since) && (justNow === 0 || justNow === since)) return { amount: since, deleted: false };
  if (since === amount && justNow === amount) return null;
  if (justNow === 0 && earlier.length === 1) return { amount: earlier[0], deleted: false };
  return { oneOf: [amount, ...earlier.filter((a) => a !== amount)] };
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

  const { tenantId, invoice, sale } = args;
  const party = paymentParty(invoice, sale);
  // An earlier payment without an answer: its note holds the id from here on, not the keys.
  const prior = party ? pendingPayment(tenantId, party) : null;
  // Nobody reads the answer to a queued payment, so there only the same payment goes under the old id.
  const again = prior && (!localCopy || isSamePayment(prior, { invoice, amount: args.amount }));
  const key = invoicePaymentKey(invoice?.id, args.amount);
  const opId = again ? prior.id : keys.take(key);
  const plan = planInvoicePayment({ ...args, opId });
  if (plan.error) { keys.done(key); return { kind: 'refused', error: plan.error }; }
  repeats.delete(invoice.id);

  const op = { table: plan.fn, type: 'rpc', payload: plan.payload };

  if (localCopy) {
    const q = await queueFirst(op, `invoicePayment ${args.invoice.id}`);
    if (q.stop) return { kind: 'notSaved', stop: q.stop, error: q.stop.error, plan };
    if (q.queued) {
      keys.done(key);
      if (prior) clearPending(tenantId, party, prior.id);
      return { kind: 'queued', plan, opIds: q.opIds || [] };
    }
    // Could not keep it on the device, but online: send it now.
  }

  // days: when it was tried. A walk-in bill's payment cannot be read by its id, so its day is told only when there was one.
  const days = [...new Set([...(again ? prior.days || [prior.date] : []), args.today].filter(Boolean))];
  const earlier = again ? amountsTried(prior) : [];
  const paidNow = round2(invoice.paid_amount);
  const paidBefore = again && prior.paidBefore != null ? prior.paidBefore : paidNow;
  const note = { id: opId, amount: plan.amount, method: 'CASH', date: args.today, days, bill: plan.saleId, tried: earlier, paidBefore };
  const notSaved = keepSending(tenantId, party, note);
  let res;
  try {
    res = await restRpc(plan.fn, plan.payload);
  } catch (err) {
    res = { error: err };
  }
  const error = res?.error || null;
  if (!error) {
    keys.done(key);
    clearPending(tenantId, party, opId);
    if (again && res?.data?.duplicate) {
      const repeat = repeatOf(res.data, plan.amount, earlier, { before: paidBefore, now: paidNow });
      const was = prior.days || [prior.date];
      if (repeat) repeats.set(invoice.id, { ...repeat,
        ...(repeat.deleted || repeat.oneOf ? {} : plan.clientId ? { id: opId } : { walkIn: true, way: { method: 'CASH', date: was.length === 1 ? was[0] : '' } }) });
    }
    return { kind: 'sent', plan, data: res?.data ?? null };
  }
  if (isOfflineError(error) || mayHaveCommitted(error)) {
    keepPending(tenantId, party, { ...note, error });
    keys.done(key);
  } else notSaved();
  if (isOfflineError(error)) {
    if (localCopy && await queueAfterTransportFailure(op, `invoicePayment ${args.invoice.id}`)) {
      clearPending(tenantId, party, opId);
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
