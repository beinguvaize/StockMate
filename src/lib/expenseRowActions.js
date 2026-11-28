/**
 * What can be done to one expense from the Expenses page: the row's "···"
 * menu and the detail panel both ask here, so a rule about which expenses
 * may be changed lives in this one place.
 *
 * Today it is the permission checks the page has always made. (Payroll
 * salary rows can still be edited and deleted here: a known defect, left as
 * it is for now.)
 */
import { lockedAdvanceExpense } from './staffAdvances';

export function expenseRowActions(expense, hasPermission) {
  const can = (p) => (typeof hasPermission === 'function' ? !!hasPermission(p) : false);
  // Written by the server for a staff advance (pay kept back, a write-off):
  // changed only from the employee's advances, never here.
  const advance = expense ? lockedAdvanceExpense(expense) : null;
  if (advance) {
    return {
      canEdit: false,
      canDelete: false,
      readOnlyReason: `${advance.label}: it moved no money, and is changed from the employee's advances in Payroll.`,
      advance,
    };
  }
  return {
    canEdit: !!expense && can('EDIT_EXPENSE'),
    canDelete: !!expense && can('DELETE_EXPENSE'),
    // Why the row cannot be changed, shown in the panel; null when it can.
    readOnlyReason: null,
    advance: null,
  };
}

export default expenseRowActions;
