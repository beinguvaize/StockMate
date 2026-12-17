import { describe, it, expect } from 'vitest';
import { canPayLoanEmi, deleteBlockedReason, LOAN_HAS_PAYMENTS_TEXT } from './loanEmiAccess';

describe('deleteBlockedReason (server: trg_loan_delete_guard)', () => {
  it('a loan with payments: the server sentence', () => {
    expect(deleteBlockedReason({ type: 'LOAN' }, [{ id: 'ATX-EMI-a' }])).toBe(LOAN_HAS_PAYMENTS_TEXT);
    expect(LOAN_HAS_PAYMENTS_TEXT).toBe('This loan has payments. Undo them first, or keep the loan.');
  });
  it('a loan without payments, or any other account: deletable', () => {
    expect(deleteBlockedReason({ type: 'LOAN' }, [])).toBe(null);
    expect(deleteBlockedReason({ type: 'LOAN' }, undefined)).toBe(null);
    expect(deleteBlockedReason({ type: 'BANK' }, [{ id: 'x' }])).toBe(null);
  });
});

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
