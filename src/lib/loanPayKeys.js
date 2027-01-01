import { createResendKeys } from './resendKeys';
import { mayHaveCommitted } from './serverReach';

/**
 * One id per loan payment, kept until the payment is known to be in or out.
 *
 * pay_loan_emi (20270220) ignores a resend only if it carries the first try's
 * id. After a lost answer the payment may be saved, and the dialog can be
 * closed and opened again before anyone looks, so the id is kept per loan
 * here, not in the dialog.
 *
 * Only a newly opened dialog gets a new id. While one is open and the lost
 * payment turns up in the loan's rows, that dialog's payment is done: a new id
 * there would make its next press of Pay a second payment.
 */
export function createLoanPayKeys(makeId) {
  const keys = createResendKeys(makeId);
  const lost = new Set();   // loans with a try that got no answer
  const done = (loanId) => { keys.done(loanId); lost.delete(loanId); };
  const rowOf = (loanId, payments) => (payments || []).find((p) => p.id === `ATX-EMI-${keys.take(loanId)}`) || null;
  return {
    /** The dialog opens. `payments`: the loan's rows as last read; a kept payment that is in them is done. */
    open(loanId, payments) { if (rowOf(loanId, payments)) done(loanId); },
    /** The id for a press of Pay. The same for every press until the payment is done. */
    take: (loanId) => keys.take(loanId),
    /** The open dialog's payment, once it is in the loan's rows: it is done. Null until then. */
    recorded(loanId, payments) {
      const row = rowOf(loanId, payments);
      if (row) done(loanId);
      return row;
    },
    /** May an earlier try of this payment be saved already? */
    mayBeSaved: (loanId) => lost.has(loanId),
    /** The server answered. A payment that was undone can never use its id again. */
    settle(loanId, error) {
      if (!error || error.hint === 'EMI_UNDONE') done(loanId);
      else if (mayHaveCommitted(error)) lost.add(loanId);
    },
  };
}

export const loanPayKeys = createLoanPayKeys();
