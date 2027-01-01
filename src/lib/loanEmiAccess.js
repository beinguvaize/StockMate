/**
 * Who may pay or undo a loan EMI -- the web's copy of the server rule
 * is_owner_or_daybook_editor() (migration 20270220), so Pay EMI and
 * "Undo this payment" show only to logins the server will accept.
 *
 * Active login; OWNER or platform admin; or a login whose stored permissions
 * say daybook.edit (Cash & Bank is the web's daybook module). A template
 * role's built-in daybook access (STAFF, SALES) does not count: the server
 * reads the stored permissions only.
 */
/** The server's sentence (trg_loan_delete_guard, 20270220), shown before asking. */
export const LOAN_HAS_PAYMENTS_TEXT = 'This loan has payments. Undo them first, or keep the loan.';

/**
 * Why this account cannot be deleted, or null. A LOAN with payment rows is
 * refused by the server (hard or soft delete): its card would vanish while
 * its EMIs stay in the books, and Undo could no longer be reached.
 */
export function deleteBlockedReason(account, payments) {
  if (account?.type === 'LOAN' && Array.isArray(payments) && payments.length > 0) return LOAN_HAS_PAYMENTS_TEXT;
  return null;
}

export function canPayLoanEmi(user) {
  if (!user) return false;
  const status = String(user.status || '').replace(/\s/g, '').toUpperCase();
  if (status === 'INACTIVE' || user.deleted_at) return false;
  const roles = Array.isArray(user.roles) ? user.roles : [];
  if (roles.includes('OWNER') || roles.includes('GLOBAL_ADMIN')) return true;
  const edit = user.permissions && typeof user.permissions === 'object' ? user.permissions.daybook?.edit : undefined;
  return String(edit) === 'true';
}
