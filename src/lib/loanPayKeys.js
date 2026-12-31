import { createResendKeys } from './resendKeys';

/**
 * One id per loan payment, kept until the payment is known to be in or out.
 *
 * pay_loan_emi (20270220) ignores a resend only if it carries the first try's
 * id. After a lost answer the payment may be saved, and the dialog can be
 * closed and opened again before anyone looks, so the id is kept per loan
 * here, not in the dialog.
 */
export function createLoanPayKeys(makeId) {
  const keys = createResendKeys(makeId);
  return {
    /** The id for the next press of Pay. `payments`: the loan's rows as last read. */
    take(loanId, payments = []) {
      const id = keys.take(loanId);
      // The lost payment turned up in the ledger: it is done, this is a new one.
      if (!(payments || []).some((p) => p.id === `ATX-EMI-${id}`)) return id;
      keys.done(loanId);
      return keys.take(loanId);
    },
    /** The server answered. A payment that was undone can never use its id again. */
    settle(loanId, error) {
      if (!error || error.hint === 'EMI_UNDONE') keys.done(loanId);
    },
  };
}

export const loanPayKeys = createLoanPayKeys();
