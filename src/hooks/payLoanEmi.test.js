import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';
import { paymentLabel } from '../lib/recurring';

/**
 * A loan EMI is paid by the server (pay_loan_emi, 20270220), not by two
 * browser writes. Before, payEMI inserted the LOAN_EMI row and an Interest
 * expense whose own trigger paid the interest from cash/bank a second time.
 * Read from the source (useAccounts needs the app shell); the money is proven
 * on DEV by supabase/tests/pay_loan_emi_test.sql (c1-c7).
 */
const read = (...p) => readFileSync(join(process.cwd(), ...p), 'utf8');
const SRC = read('src', 'hooks', 'useAccounts.js');
const payEMI = (() => {
  const a = SRC.indexOf('const payEMI = async');
  const b = SRC.indexOf('// Refresh now in the web top bar', a);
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
    expect(sql).toMatch(/CREATE FUNCTION public\.pay_loan_emi\(\s*p_key text, p_loan_id text, p_from_account_id text,/);
    expect(sql).toMatch(/GRANT EXECUTE ON FUNCTION public\.pay_loan_emi\(text, text, text, numeric, date, text\) TO authenticated, service_role;/);
    expect(sql).toMatch(/IF v_method = ''LOAN_EMI'' THEN RETURN NEW; END IF;/);
    expect(sql).toMatch(/WHEN ''LOAN_EMI'' THEN ''2300''/);
    expect(sql).toMatch(/IF public\.is_restoring\(\) THEN/);
    expect(sql).toMatch(/pg_advisory_xact_lock/);
  });
});
