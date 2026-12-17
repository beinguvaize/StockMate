/**
 * What can be done to one expense from the Expenses page: the row's "···"
 * menu and the detail panel both ask here, so a rule about which expenses
 * may be changed lives in this one place.
 *
 * Today it is the permission checks the page has always made. (Payroll
 * salary rows can still be edited and deleted here: a known defect, left as
 * it is for now.)
 */
export const LOAN_EMI_READ_ONLY_TEXT =
  'This is the interest on a loan EMI. It changes only with the EMI: use "Undo this payment" on the loan in Accounts.';

export function expenseRowActions(expense, hasPermission) {
  const can = (p) => (typeof hasPermission === 'function' ? !!hasPermission(p) : false);
  // Loan EMI interest (20270220): the server refuses any edit or delete; it
  // is undone only with its EMI (reverse_loan_emi).
  if (expense && String(expense.payment_method || '').trim().toUpperCase() === 'LOAN_EMI') {
    return { canEdit: false, canDelete: false, readOnlyReason: LOAN_EMI_READ_ONLY_TEXT };
  }
  return {
    canEdit: !!expense && can('EDIT_EXPENSE'),
    canDelete: !!expense && can('DELETE_EXPENSE'),
    // Why the row cannot be changed, shown in the panel; null when it can.
    readOnlyReason: null,
  };
}

export default expenseRowActions;
