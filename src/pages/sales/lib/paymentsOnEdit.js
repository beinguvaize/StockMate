import { formatCurrency } from '../../../lib/utils';

/**
 * Editing a saved bill: what the server will say no to, said as soon as the
 * method or the client is changed. The rule is the server's
 * (refuse_credit_bill_payments_twice, 20270315) and so are the words; this
 * only reads the loaded bill, and it stops nothing.
 *
 * @param {object|null} edit      editMetaOf(the saved bill)
 * @param {string}      clientId  the client selected now
 * @param {string}      method    the payment method selected now
 * @returns {string} the sentence, or '' (also when the bill's payments were not loaded)
 */
export function paymentsOnEdit(edit, clientId, method) {
  if (!edit || method === 'CREDIT' || !edit.clientId || edit.clientId === 'WALKIN' || edit.receiptPaid == null) return '';
  const moved = clientId !== edit.clientId;
  const wasCredit = edit.paymentMethod === 'CREDIT';
  const paid = wasCredit ? edit.paidAmount - (moved ? 0 : edit.receiptPaid) : (moved ? edit.receiptPaid : 0);
  if (Math.round(paid * 100) <= 0) return '';
  const what = !wasCredit
    ? 'was already received from the client on this bill. Keep the client on it.'
    : `was already received on this credit bill. Keep ${moved ? 'the client and Credit, and' : 'it on Credit and'} record the rest with Collect payment.`;
  return `${formatCurrency(paid)} ${what} If that payment was a mistake, delete it first, then edit the bill.`;
}
