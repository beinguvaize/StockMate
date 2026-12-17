import { describe, it, expect } from 'vitest';
import { canPayLoanEmi } from './loanEmiAccess';

// Same cases as supabase/tests/pay_loan_emi_test.sql c7.
describe('canPayLoanEmi (server: is_owner_or_daybook_editor)', () => {
  it('owner and platform admin may', () => {
    expect(canPayLoanEmi({ roles: ['OWNER'], status: 'ACTIVE' })).toBe(true);
    expect(canPayLoanEmi({ roles: ['GLOBAL_ADMIN'] })).toBe(true);
  });
  it('a login with stored daybook.edit may (boolean or string)', () => {
    expect(canPayLoanEmi({ roles: ['CUSTOM'], permissions: { daybook: { view: true, edit: true } } })).toBe(true);
    expect(canPayLoanEmi({ roles: ['CUSTOM'], permissions: { daybook: { edit: 'true' } } })).toBe(true);
  });
  it('STAFF without a stored permission, accounts.edit only, nobody: refused', () => {
    expect(canPayLoanEmi({ roles: ['STAFF'], permissions: {} })).toBe(false);
    expect(canPayLoanEmi({ roles: ['CUSTOM'], permissions: { accounts: { edit: true } } })).toBe(false);
    expect(canPayLoanEmi({ roles: ['CUSTOM'], permissions: { daybook: { view: true } } })).toBe(false);
    expect(canPayLoanEmi(null)).toBe(false);
  });
  it('an off login is refused, even an owner', () => {
    expect(canPayLoanEmi({ roles: ['OWNER'], status: 'INACTIVE' })).toBe(false);
    expect(canPayLoanEmi({ roles: ['OWNER'], status: ' in active ' })).toBe(false);
  });
});
