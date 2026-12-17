import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Smoke test: the Cash and Bank page renders its states with the accounts
 * hook stubbed. The rules are tested in lib/accountsView.
 */
const state = {};
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({}) }, restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: state.user }) }));
vi.mock('../hooks/useAccounts', async (orig) => ({ ...(await orig()), useAccounts: () => state.hook }));

globalThis.React = React;
const { default: Accounts } = await import('./Accounts.jsx');

const hook = (over = {}) => ({
  accounts: [
    { id: 'C', type: 'CASH', name: 'Cash in hand', is_default: true },
    { id: 'B1', type: 'BANK', name: 'Current account', bank_name: 'Sample Bank', account_no: '000011114521', is_default: true },
    { id: 'B2', type: 'BANK', name: 'Savings account' },
    { id: 'U1', type: 'UPI', name: 'Shop UPI', upi_id: 'shop@upi', linked_bank_account_id: 'B1' },
    { id: 'L', type: 'LOAN', name: 'Shop loan', loan_principal: 250000, loan_rate: 12, loan_tenure_months: 36 },
  ],
  txns: [], balances: { C: 24380, B1: 88600, B2: 13400, U1: 0 }, loading: false, error: null, refetch() {},
  createAccount() {}, updateAccount() {}, removeAccount() {}, setDefaultAccount() {}, addTxn() {}, transfer() {},
  loanPayments: {}, payEMI() {}, ...over,
});
const html = () => renderToStaticMarkup(<Accounts />);
const { offlineError, timeoutError } = await import('../lib/needsInternet');
const plain = (h) => h.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');

describe('Cash and Bank page', () => {
  beforeEach(() => { state.hook = hook(); state.user = { roles: ['OWNER'], status: 'ACTIVE' }; });

  it('shows the total and one card per account, UPI folded into its bank', () => {
    const out = html();
    expect(out).toContain('₹1,26,380.00');
    expect(out).toContain('Cash in hand');
    expect(out).toContain('Sample Bank · ••••4521');
    expect(out).toContain('shop@upi');
    expect(out).not.toContain('Shop UPI');
    expect(out).toContain('Set as default');
    expect(out).toContain('Pay EMI ₹8,304.00');
    expect(out).toContain('0/36 paid');
    // A login the server would refuse (pay_loan_emi: owner or daybook.edit) sees no Pay EMI.
    state.user = { roles: ['STAFF'], status: 'ACTIVE', permissions: {} };
    expect(html()).not.toContain('Pay EMI');
    state.user = { roles: ['OWNER'], status: 'ACTIVE' };
    expect(out).toContain('Transfer');
    expect(out).toContain('Add account');
  });

  it('says there are no accounts yet', () => {
    state.hook = hook({ accounts: [], balances: {} });
    const out = html();
    expect(out).toContain('No accounts yet.');
    expect(out).toContain('₹0.00');
  });

  it('says it could not load, with the reason and a retry', () => {
    state.hook = hook({ accounts: [], balances: {}, error: new Error('Failed to fetch') });
    const out = html();
    expect(out).toContain('Could not load accounts');
    expect(out).toContain('Failed to fetch');
    expect(out).toContain('Try again');
  });

  // Approved offline-message boards A, D and E.
  it('offline: the content area says it needs the internet, no total, no cards, no zero (board A)', () => {
    state.hook = hook({ ledgerError: offlineError() });
    const out = html();
    const t = plain(out);
    expect(t).toContain('Connect to the internet to see your accounts');
    expect(t).toContain('Waiting for internet');
    expect(t).toContain('Sales, stock and bills still work without internet.');
    expect(t).not.toContain('Total balance');
    expect(t).not.toContain('Cash in hand');
    expect(t).not.toContain('₹');
    expect(t).not.toContain('Try again');
    // Transfer is held (it starts from the balances); Add account still works.
    expect(out).toContain('data-testid="held-action"');
    expect(out).toContain('Needs internet: a transfer starts from the balances');
    expect(t).toContain('Add account');
  });

  it('online but the read timed out: Accounts did not load, Try again, the reason (board D)', () => {
    state.hook = hook({ ledgerError: timeoutError() });
    const out = html();
    const t = plain(out);
    expect(t).toContain('Accounts did not load');
    expect(t).toContain('took too long to answer. Nothing was changed.');
    expect(t).toContain('Try again');
    expect(t).toContain('Details: no answer after 15 seconds');
    expect(t).not.toContain('Total balance');
    expect(t).not.toContain('₹');
    // Not held: the internet is on.
    expect(out).not.toContain('data-testid="held-action"');
  });

  it('a read refused by the server shows its own words', () => {
    state.hook = hook({ ledgerError: { message: 'permission denied for table account_transactions' } });
    expect(plain(html())).toContain('Details: permission denied for table account_transactions');
  });

  it('internet back: "Getting the latest" while it reads, then the cards in place (board E)', () => {
    state.hook = hook({ ledgerError: offlineError(), ledgerLoading: true, loading: true });
    const t = plain(html());
    expect(t).toContain('Getting the latest');
    expect(t).not.toContain('₹');
    state.hook = hook();
    expect(plain(html())).toContain('₹1,26,380.00');
  });

  it('the accounts list failing as well while offline is still "needs internet", not a fault', () => {
    state.hook = hook({ accounts: [], balances: {}, error: new TypeError('Failed to fetch'), ledgerError: offlineError() });
    const t = plain(html());
    expect(t).toContain('Connect to the internet to see your accounts');
    expect(t).not.toContain('Could not load accounts');
  });
});
