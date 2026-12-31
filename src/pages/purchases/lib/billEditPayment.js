/**
 * "Pay now" on the Edit bill form: which saved lines the money goes to, and
 * what to say when a payment fails.
 * ==========================================================================
 *
 * The form's lines carry `id: null` for a line added in this edit; the page
 * gives each one an id of its own when it inserts it (process_purchase saves
 * under the id it is handed). The payment loop used to walk the FORM's lines,
 * so an added line was paid with purchaseId null and the payment failed.
 * It now walks the saved lines: kept lines by their id, added lines by the id
 * they were saved under, in the form's order (oldest line first, as before).
 *
 * The money still moves on the server, one settle_purchase_payment per line
 * (payPurchase); this only decides the slices, through the register's own
 * allocatePayment.
 */
import { allocatePayment } from './register';
import { isCreditType } from '../../../lib/bills';
import { classifyWrite } from '../../../lib/serverReach';
import { formatCurrency } from '../../../lib/utils';

/**
 * The bill's lines as saved, for allocatePayment.
 * @param formLines     payload.lines from BillEditForm (id null = added line)
 * @param originalLines the bill's lines before the edit (for paid_amount)
 * @param addedIds      the ids the added lines were saved under, in the order
 *                      they appear among the form's added lines
 */
export function savedBillLines(formLines = [], originalLines = [], addedIds = []) {
  let k = 0;
  const out = [];
  for (const l of formLines) {
    const id = l.id || addedIds[k++] || null;
    if (!id) continue; // an added line that did not save: nothing to pay
    const was = l.id ? originalLines.find((x) => x.id === l.id) : null;
    out.push({
      ...(was || {}),
      id,
      total_amount: Number(l.total_amount) || 0,
      // A line added now was saved on credit with nothing paid.
      paid_amount: was ? Number(was.paid_amount) || 0 : 0,
    });
  }
  return out;
}

/**
 * The bill's lines before the edit, as a payment after it finds them: the list's own row where
 * it has one (another device may have paid since the form was opened), and nothing paid on a
 * bill that was not on credit and is now, because the server starts it unpaid
 * (reconcile_purchase_money).
 */
export function linesBeforePay(originalLines = [], purchases = [], paymentType = '') {
  return originalLines.map((l) => {
    const now = (purchases || []).find((x) => x.id === l.id) || l;
    return isCreditType(paymentType) && !isCreditType(now.payment_type) ? { ...now, paid_amount: 0 } : now;
  });
}

/** The slices to pay: [{ purchaseId, amount }], never past what a line owes. */
export const billEditPaymentSlices = (formLines, originalLines, addedIds, amount) =>
  allocatePayment(savedBillLines(formLines, originalLines, addedIds), amount);

/**
 * What the form shows as paid and still due. Paid is the lines' own paid_amount,
 * which holds the money given at entry too: the payment rows alone do not. Due is
 * what the slices above could place, so the form never offers more than they take.
 * A line added now has no id yet; it counts as unpaid.
 */
export function billEditFigures(formLines = [], originalLines = []) {
  const lines = formLines.map((l, i) => ({ ...l, id: l.id || `added-${i}` }));
  const sum = (list, key) => Math.round(list.reduce((t, x) => t + x[key], 0) * 100) / 100;
  return {
    paid: sum(savedBillLines(lines, originalLines), 'paid_amount'),
    due: sum(billEditPaymentSlices(lines, originalLines, [], Infinity), 'amount'),
  };
}

/**
 * The message when a slice fails. The bill itself is already saved, so it is
 * never "nothing was changed". A dropped connection may have recorded the
 * slice, so that case says it could not be confirmed and that the bill is
 * being read again (the page starts that right after); a refusal gives the server's reason.
 */
export function billPaymentFailure(error, { done = 0, amount = 0 } = {}) {
  const f = classifyWrite(error, { noun: 'payment' });
  const head = `The bill saved. ${done > 0.005 ? `${formatCurrency(done)} of ${formatCurrency(amount)} was recorded.` : 'The payment was not recorded.'}`;
  if (f.maySaved) {
    return {
      maySaved: true,
      text: `The bill saved. ${done > 0.005 ? `${formatCurrency(done)} of ${formatCurrency(amount)} was recorded; the rest ` : 'The payment '}could not be confirmed (${f.detail}). It may have been recorded: the bill is being read again now, wait for that before paying again.`,
    };
  }
  // Held on this computer before it was sent (lib/paymentOnTheWay notSent): the server was not asked.
  if (error?.code === 'PAYMENT_NOT_SENT') return { maySaved: false, text: `${head} Nothing was sent: ${f.detail}` };
  return { maySaved: false, text: `${head} The server refused it: ${f.detail}` };
}
