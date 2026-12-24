import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';
import { paymentLabel } from '../lib/recurring';
import { byEmiOrder, undoableEmi, loanStats } from './useAccounts';

/**
 * A loan EMI is paid by the server (pay_loan_emi, 20270220), not by two
 * browser writes. Before, payEMI inserted the LOAN_EMI row and an Interest
 * expense whose own trigger paid the interest from cash/bank a second time.
 * Read from the source (useAccounts needs the app shell); the money is proven
 * on DEV by supabase/tests/pay_loan_emi_test.sql (c1-c12).
 */
const read = (...p) => readFileSync(join(process.cwd(), ...p), 'utf8');
const SRC = read('src', 'hooks', 'useAccounts.js');
const payEMI = (() => {
  const a = SRC.indexOf('const payEMI = async');
  const b = SRC.indexOf('// Undo the loan', a);
  expect(a).toBeGreaterThan(-1);
  expect(b).toBeGreaterThan(a);
  return SRC.slice(a, b);
})();

describe('payEMI goes through pay_loan_emi', () => {
  it('one server call with the payment key, loan, account, amount, date and mode', () => {
    expect(payEMI).toMatch(/supabase\.rpc\('pay_loan_emi', \{/);
    for (const k of ['p_key: key', 'p_loan_id: loan.id', 'p_from_account_id: fromAccountId', 'p_amount:', 'p_date:', 'p_mode: mode']) {
      expect(payEMI).toContain(k);
    }
  });
  it('writes no rows itself: no LOAN_EMI insert, no interest expense', () => {
    expect(payEMI).not.toMatch(/restInsert\(/);
    expect(payEMI).not.toMatch(/'expenses'/);
  });
  it('refuses without a key and returns a server error as it came', () => {
    expect(payEMI).toMatch(/if \(!key\) return \{ error:/);
    expect(payEMI).toMatch(/if \(error\) return \{ error \};/);
  });
  it('a retry the server already had says so instead of claiming a new payment', () => {
    expect(payEMI).toMatch(/data\?\.replay/);
    expect(payEMI).toMatch(/Nothing new was paid/);
  });
  it('the date is the shop day, not the UTC day', () => {
    expect(payEMI).toMatch(/todayISOInAppTZ\(\)/);
    expect(payEMI).not.toMatch(/toISOString\(\)\.slice\(0, 10\)/);
  });
});

describe('PayEmiDialog keeps one key per payment', () => {
  const DLG = read('src', 'components', 'accounts', 'AccountDialogs.jsx');
  it('made once when the dialog opens and sent with every press', () => {
    expect(DLG).toMatch(/const \[payKey\] = useState\(\(\) => generateUUID\(\)\)/);
    expect(DLG).toMatch(/run\(from, p\.amount, payKey\)/);
  });
  it('Accounts passes it to payEMI', () => {
    expect(read('src', 'pages', 'Accounts.jsx')).toMatch(/payEMI\(\{ loan: emiFor, fromAccountId, amount, key \}\)/);
  });
  it('the key fits the server rule', () => {
    const uuid = '0b7c3f8e-5d0a-4b1e-9c2f-1a2b3c4d5e6f';
    expect(/^[A-Za-z0-9_-]{8,64}$/.test(uuid)).toBe(true);
  });
});

describe('the books around it', () => {
  it('the interest expense shows its method as Loan EMI', () => {
    expect(paymentLabel('LOAN_EMI')).toBe('Loan EMI');
  });
  it('the balance sheet shows 2300 Loans Payable', () => {
    const bs = read('src', 'components', 'reports', 'BalanceSheetReport.jsx');
    expect(bs).toMatch(/code === '2300'\) t\.loansPayable = bal/);
    expect(bs).toMatch(/label: 'Loans Payable', value: gl\.loansPayable/);
  });
  it('the migration: one new RPC signature, grants, no-cash interest, 2300 credit', () => {
    const sql = read('supabase', 'migrations', '20270220_pay_loan_emi.sql');
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.pay_loan_emi\(\s*p_key text, p_loan_id text, p_from_account_id text,/);
    expect(sql).toMatch(/GRANT EXECUTE ON FUNCTION public\.pay_loan_emi\(text, text, text, numeric, date, text\) TO authenticated, service_role;/);
    expect(sql).toMatch(/IF v_method = ''LOAN_EMI'' THEN RETURN NEW; END IF;/);
    expect(sql).toMatch(/WHEN ''LOAN_EMI'' THEN ''2300''/);
    expect(sql).toMatch(/IF public\.is_restoring\(\) THEN/);
    expect(sql).toMatch(/pg_advisory_xact_lock/);
  });
});

describe('the replay order and the undoable EMI match the server', () => {
  it('date, then created_at, then id (pay_loan_emi ORDER BY t.date, t.created_at, t.id)', () => {
    const rows = [
      { id: 'b', date: '2026-12-05', created_at: '2026-12-05T10:00:00Z' },
      { id: 'a', date: '2026-12-05', created_at: '2026-12-05T11:00:00Z' },
      { id: 'c', date: '2026-12-01', created_at: '2026-12-09T00:00:00Z' },
    ];
    expect([...rows].sort(byEmiOrder).map((r) => r.id)).toEqual(['c', 'b', 'a']);
    const sql = read('supabase', 'migrations', '20270220_pay_loan_emi.sql');
    expect(sql).toContain('ORDER BY t.date, t.created_at, t.id');
    expect(sql).toContain('ORDER BY t.date DESC, t.created_at DESC, t.id DESC LIMIT 1');
  });
  it('only the latest, and only one the server wrote, can be undone', () => {
    const newer = { id: 'ATX-EMI-k2', date: '2026-12-15', created_at: '2026-12-15T10:00:00Z' };
    const older = { id: 'ATX-EMI-k1', date: '2026-12-10', created_at: '2026-12-10T10:00:00Z' };
    expect(undoableEmi([older, newer])).toBe(newer);
    expect(undoableEmi([newer, older])).toBe(newer);
    expect(undoableEmi([older, { id: 'ATX-old1', date: '2026-12-20' }])).toBe(null);
    expect(undoableEmi([])).toBe(null);
  });
  it('loanStats replays in that order', () => {
    const loan = { loan_principal: 10000, loan_rate: 2.4, loan_tenure_months: 10, loan_emi: 1000 };
    const st = loanStats(loan, [{ id: 'ATX-EMI-a', amount: 1000, date: '2026-12-10' }, { id: 'ATX-EMI-b', amount: 1000, date: '2026-12-15' }]);
    expect(st.rows.map((r) => [r.interest, r.principal])).toEqual([[20, 980], [18, 982]]);
    expect(st.outstanding).toBe(8038);
  });
});

describe('Undo this payment goes through reverse_loan_emi', () => {
  const rev = SRC.slice(SRC.indexOf('const reverseEMI = async'), SRC.indexOf('// Refresh now in the web top bar'));
  it('one server call with an undo key and the EMI id; the error as it came', () => {
    expect(rev).toMatch(/supabase\.rpc\('reverse_loan_emi', \{ p_key: key, p_emi_id: emiId \}\)/);
    expect(rev).toMatch(/if \(error\) return \{ error \};/);
    expect(rev).not.toMatch(/\.delete\(|restDelete|'expenses'/);
  });
  it('the Accounts page offers it on the latest server-written EMI only, with one key per undo', () => {
    const page = read('src', 'pages', 'Accounts.jsx');
    expect(page).toMatch(/undoableEmi\(loanPayments\?\.\[activeAcc\.id\] \|\| \[\]\)/);
    expect(page).toMatch(/lastEmi && p\.id === lastEmi\.id/);
    expect(page).toMatch(/setUndoing\(\{ emi: p, key: generateUUID\(\), busy: false \}\)/);
    expect(page).toMatch(/reverseEMI\(\{ emiId: undoing\.emi\.id, key: undoing\.key \}\)/);
    // A refused undo is said in the undo bar, with the server's sentence.
    expect(page).toMatch(/setUndoing\(\(u\) => \(u \? \{ \.\.\.u, busy: false, error: res\.error \} : u\)\)/);
    expect(page).toMatch(/<WriteFailure error=\{undoing\.error\} noun="undo"/);
  });
  it('opening another loan drops an undo asked for on the last one', () => {
    const page = read('src', 'pages', 'Accounts.jsx');
    expect(page).toMatch(/const setActive = \(id\) => \{ setActiveRaw\(id\); setUndoing\(null\); \};/);
    // every way of changing the open ledger goes through it
    expect(page).not.toMatch(/setActiveRaw\((?!id\))/);
  });
  it('Pay EMI and Undo show only to logins the server accepts', () => {
    const page = read('src', 'pages', 'Accounts.jsx');
    expect(page).toMatch(/const canEmi = canPayLoanEmi\(currentUser\);/);
    expect(page).toMatch(/ls\.outstanding > 0 && canEmi && <Button/);
    expect(page).toMatch(/activeLoan\.outstanding > 0 && canEmi && <Button/);
    expect(page).toMatch(/canEmi && lastEmi && p\.id === lastEmi\.id/);
  });
  it('a loan with payments offers no Delete, and says why', () => {
    const page = read('src', 'pages', 'Accounts.jsx');
    expect(page).toMatch(/deleteBlocked=\{deleteBlockedReason\(editAcc, loanPayments\?\.\[editAcc\.id\]\)\}/);
    const dlg = read('src', 'components', 'accounts', 'AccountDialogs.jsx');
    expect(dlg).toMatch(/onDelete && !deleteBlocked && \(confirmDelete/);
  });
  it('pay and undo re-check the shared Expenses and Day Book lists', () => {
    expect(SRC).toMatch(/readStore\.refresh\(tenantId, \['expenses', 'day_book'\]\)/);
    // the same keys useFinance stores them under
    const fin = read('src', 'hooks', 'useFinance.js');
    expect(fin).toMatch(/expenses: 'expenses', dayBook: 'day_book'/);
    expect(payEMI).toMatch(/fetchAll\(\);\n\s+refreshExpenses\(\);/);
    expect(rev).toMatch(/fetchAll\(\);\n\s+refreshExpenses\(\);/);
  });
});

describe('the server works out interest as the web does (monthInterest, PR 571)', () => {
  const SQL = read('supabase', 'migrations', '20270220_pay_loan_emi.sql');
  it('multiplies first and divides once, in the replay and in the payment', () => {
    // 13 / 12 is cut short: 75,000 at 13% came to 812 instead of 813.
    expect(SQL.match(/v_int := round\([^;]*;/g)).toEqual([
      'v_int := round(v_bal * COALESCE(v_loan.loan_rate, 0) / 1200);',
      'v_int := round(v_out * COALESCE(v_loan.loan_rate, 0) / 1200);',
    ]);
  });
});
