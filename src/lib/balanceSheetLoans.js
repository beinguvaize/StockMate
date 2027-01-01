/**
 * Loans on the Balance Sheet while a loan's drawdown is not in the books.
 *
 * 2300 Loans Payable is credited by nothing yet (the loan amount itself is
 * never posted: an open question for the owner and his accountant), while
 * every EMI debits it with the principal repaid. So 2300 can hold a net
 * DEBIT, which get_gl_balances returns as a negative liability. A negative
 * "Loans Payable" reads as nonsense; the GL's own figure is a debit, and a
 * debit sits on the assets side. So it is shown there, as what it is, and
 * both sides move by the same amount: the sheet balances exactly as the GL
 * says.
 */
export const LOAN_REPAYMENTS_LABEL = 'Loan repayments (loan amount not yet in the books)';
export const LOAN_REPAYMENTS_NOTE =
  'These are repayments on a loan whose loan amount was never entered in the books; they show here until it is.';

/** `t`: the sheet's figures (loansPayable credit-positive, as get_gl_balances).
 *  Returns a copy with loansPayable >= 0 and loanRepaymentsAhead >= 0. */
export function presentLoans(t) {
  const lp = Number(t?.loansPayable) || 0;
  if (lp >= 0) return { ...t, loanRepaymentsAhead: 0 };
  const x = -lp;
  return {
    ...t,
    loansPayable: 0,
    loanRepaymentsAhead: x,
    totalLiabilities: (Number(t.totalLiabilities) || 0) + x,
    totalAssets: (Number(t.totalAssets) || 0) + x,
  };
}
