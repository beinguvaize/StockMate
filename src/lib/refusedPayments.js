/**
 * Payments this device is keeping because the server would not record them.
 *
 * A payment taken on a device that keeps its own copy is queued, and the paid
 * amount on screen moves at once. If the server then refuses it, its sentence
 * is stored with the queued entry (lastError, lastCode) and was shown only in
 * Sync Diagnostics. This reads that; it sends, changes and removes nothing.
 */

/** The bill a queued payment names first. */
const BILL_OF = {
  settle_sale_payment: (p) => p.p_sale_id,
  settle_client_payment: (p) => p.p_bills?.[0],
};
/** The server answered no. Any other code (busy, signed out, no answer) is still being tried, and says nothing. */
const SAID_NO = /^(DB|VAL|PLAN)-|^SRV-03$/;
/**
 * A no that does not say whether an earlier try, whose answer was lost, was
 * kept: "already saved" (DB-01); no access now (DB-02), which the server checks
 * before it looks for a resend; and an app or server out of step (SRV-03).
 */
const SAYS_NOTHING_OF_BEFORE = /^(DB-01|DB-02|SRV-03)$/;
/** The last try ended without the server's answer. The queue then keeps the code of the try before. */
const NO_ANSWER = /network|fetch|load failed|offline|connection|time(d )?out|abort|session has expired/i;

/**
 * Bill id -> its payments that were refused, or that failed too many times.
 * `refused` only when nothing of the call can have been kept; else not confirmed.
 */
export function refusedPayments(ops) {
  const byBill = new Map();
  for (const op of ops || []) {
    const p = op?.payload || {};
    const bill = op?.type === 'rpc' && BILL_OF[op.table]?.(p);
    const saidNo = SAID_NO.test(op?.lastCode || '');
    if (!bill || !(saidNo || op.status === 'FAILED')) continue;
    const noAnswer = NO_ANSWER.test(op.lastError || '');
    const key = String(bill);
    byBill.set(key, [...(byBill.get(key) || []), {
      opId: op.opId, amount: Number(p.p_amount) || 0, takenAt: op.createdAt || null,
      refused: saidNo && !noAnswer && !SAYS_NOTHING_OF_BEFORE.test(op.lastCode),
      // A lost connection writes over the server's words.
      reason: noAnswer ? null : op.lastError || null,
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
