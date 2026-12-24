/**
 * Payments this device is keeping because the server would not record them.
 *
 * A payment taken on a device that keeps its own copy is queued, and the paid
 * amount on screen moves at once. If the server then refuses it, its sentence
 * is stored with the queued entry (lastError, lastCode) and was shown only in
 * Sync Diagnostics. This reads that; it sends, changes and removes nothing.
 */
import { isTransportFailure } from './writeOutcome';

/** The bill a queued payment names first. */
const BILL_OF = {
  settle_sale_payment: (p) => p.p_sale_id,
  settle_client_payment: (p) => p.p_bills?.[0],
};
/**
 * The server answered no, so nothing of the call was kept. Any other code
 * (busy, signed out, no answer) is still being tried, and says nothing.
 */
const SAID_NO = /^(DB|VAL|PLAN)-|^SRV-03$/;

/** Bill id -> its payments that were refused, or that the sync gave up on. */
export function refusedPayments(ops) {
  const byBill = new Map();
  for (const op of ops || []) {
    const p = op?.payload || {};
    const bill = op?.type === 'rpc' && BILL_OF[op.table]?.(p);
    const refused = SAID_NO.test(op?.lastCode || '');
    const stopped = op?.status === 'FAILED';
    if (!bill || !(refused || stopped)) continue;
    const key = String(bill);
    byBill.set(key, [...(byBill.get(key) || []), {
      opId: op.opId, amount: Number(p.p_amount) || 0, takenAt: op.createdAt || null, refused, stopped,
      // A later try that lost the connection writes over the server's words.
      reason: op.lastError && !(refused && isTransportFailure({ message: op.lastError })) ? op.lastError : null,
    }]);
  }
  return byBill;
}

/**
 * Which invoice and customer a queued entry is about, from this device's copy
 * ({ invoices, sales, clients }); null for what it does not know.
 */
export function aboutOp(op, { invoices = [], sales = [], clients = [] } = {}) {
  const p = op?.payload || {};
  if (op?.table === 'invoices') return { number: p.invoice_number || null, customer: p.client_name || null };
  const bill = BILL_OF[op?.table]?.(p) || (/_sale$/.test(op?.table || '') ? p.p_id || p.p_sale_id : null);
  const same = (a, b) => a != null && b != null && String(a) === String(b);
  const invoice = bill ? invoices.find((i) => same(i.sale_id, bill)) : null;
  const sale = bill ? sales.find((s) => same(s.id, bill)) : null;
  const clientId = p.p_client_id || p.p_shop_id || invoice?.client_id || sale?.shopId;
  return {
    number: invoice?.invoice_number || sale?.bill_no || p.p_bill_no || null,
    customer: clients.find((c) => same(c.id, clientId))?.name || invoice?.client_name || sale?.customerInfo?.name || null,
  };
}
