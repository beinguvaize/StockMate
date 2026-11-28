import { describe, it, expect } from 'vitest';
import { expenseRowActions } from './expenseRowActions';

describe('expenseRowActions', () => {
  const perms = (...p) => (k) => p.includes(k);
  it('follows the edit and delete permissions', () => {
    expect(expenseRowActions({ id: 'a' }, perms('EDIT_EXPENSE', 'DELETE_EXPENSE'))).toMatchObject({ canEdit: true, canDelete: true, readOnlyReason: null });
    expect(expenseRowActions({ id: 'a' }, perms('EDIT_EXPENSE'))).toMatchObject({ canEdit: true, canDelete: false });
    expect(expenseRowActions({ id: 'a' }, perms())).toMatchObject({ canEdit: false, canDelete: false });
  });
  it('a staff-advance expense is read only, whatever the permissions', () => {
    const adv = { id: 'PAYADV-r1-emp1', payment_method: 'ADVANCE', category: 'Salary', payroll_id: 'r1' };
    const r = expenseRowActions(adv, perms('EDIT_EXPENSE', 'DELETE_EXPENSE'));
    expect(r).toMatchObject({ canEdit: false, canDelete: false, advance: { href: '/payroll/employee/emp1?tab=advances' } });
    expect(r.readOnlyReason).toMatch(/Payroll/);
    // A stock write-off (ADJUSTMENT) is not an advance: normal rules.
    expect(expenseRowActions({ id: 'wo1', payment_method: 'ADJUSTMENT' }, perms('EDIT_EXPENSE'))).toMatchObject({ canEdit: true, advance: null });
  });
  it('nothing for no expense or no permission check', () => {
    expect(expenseRowActions(null, perms('EDIT_EXPENSE'))).toMatchObject({ canEdit: false, canDelete: false });
    expect(expenseRowActions({ id: 'a' }, undefined)).toMatchObject({ canEdit: false, canDelete: false });
  });
});
