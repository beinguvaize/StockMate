import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';
import { presentLoans, LOAN_REPAYMENTS_LABEL, LOAN_REPAYMENTS_NOTE } from './balanceSheetLoans';

const sheet = (o) => ({ cash: 0, loansPayable: 0, totalAssets: 0, totalLiabilities: 0, totalEquity: 0, ...o });
const balanced = (t) => Math.abs(t.totalAssets - (t.totalLiabilities + t.totalEquity)) < 0.005;

describe('loans on the Balance Sheet while no loan amount is posted', () => {
  it('a 2300 debit (repayments only) is never a negative Loans Payable', () => {
    // GL: Cr cash 1000 (EMI), Dr 2300 980, Dr 5200 20 -> cash -1000, 2300 -980, equity -20
    const gl = sheet({ cash: -1000, loansPayable: -980, totalAssets: -1000, totalLiabilities: -980, totalEquity: -20 });
    expect(balanced(gl)).toBe(true);
    const t = presentLoans(gl);
    expect(t.loansPayable).toBe(0);
    expect(t.loanRepaymentsAhead).toBe(980);
    expect(t.totalAssets).toBe(-20);
    expect(t.totalLiabilities).toBe(0);
    expect(balanced(t)).toBe(true);
  });
  it('a loan with its amount in the books is left as it is', () => {
    const gl = sheet({ cash: 9000, loansPayable: 9020, totalAssets: 9000, totalLiabilities: 9020, totalEquity: -20 });
    expect(presentLoans(gl)).toEqual({ ...gl, loanRepaymentsAhead: 0 });
  });
  it('the sheet shows the line under its own group with the note, and the Loans Payable line from the adjusted figure', () => {
    const src = readFileSync(join(process.cwd(), 'src', 'components', 'reports', 'BalanceSheetReport.jsx'), 'utf8');
    expect(src).toContain('return presentLoans(t);');
    expect(src).toMatch(/gl\.loanRepaymentsAhead > 0 \? \[\{ title: 'Loan repayments', note: LOAN_REPAYMENTS_NOTE/);
    expect(src).toContain("{ label: 'Loans Payable', value: gl.loansPayable }");
    expect(src).toMatch(/g\.note && <tr>/);
    expect(LOAN_REPAYMENTS_LABEL).toBe('Loan repayments (loan amount not yet in the books)');
    expect(LOAN_REPAYMENTS_NOTE.split('. ').length).toBe(1);
  });
});
