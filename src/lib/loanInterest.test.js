import { describe, it, expect, vi } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn() }));
const { loanStats, emiOf } = await import('../hooks/useAccounts');
const { emiPreview } = await import('./accountsView');

// Whole numbers only: balance in paise, rate in hundredths of a percent.
const byHand = (paise, r) => Number((BigInt(paise) * BigInt(r) * 2n + 12000000n) / 24000000n);

describe('one month of loan interest, when it is exactly on 50 paise', () => {
  // 75,000 at 13%: 812.50 a month, so 813
  const loan = { loan_principal: 75000, loan_rate: 13, loan_tenure_months: 12, loan_emi: 6699 };

  it('goes up, in the loan and in the Pay EMI preview', () => {
    const s = loanStats(loan, [{ amount: 6699 }]);
    expect([s.interestPaid, s.principalPaid, s.outstanding]).toEqual([813, 5886, 69114]);
    expect(emiPreview(loan, { outstanding: 75000 }, 6699)).toMatchObject({ interest: 813, principal: 5886, foreclose: 75813 });
  });

  it('is right for every rate up to 24% and every kind of balance', () => {
    const wrong = [];
    for (let r = 25; r <= 2400; r += 1) {
      for (let b = 100; b <= 5_000_000; b += r % 25 ? 49_950 : 1_050) {
        const got = emiPreview({ loan_rate: r / 100 }, { outstanding: b }, 0).interest;
        if (got !== byHand(b * 100, r)) wrong.push([b, r / 100, got]);
      }
    }
    expect(wrong).toEqual([]);
  });

  it('no rate, no interest', () => {
    expect(emiPreview({}, { outstanding: 75000 }, 100).interest).toBe(0);
    expect(loanStats({ loan_principal: 1000, loan_tenure_months: 10 }, [{ amount: 100 }]).interestPaid).toBe(0);
  });
});

describe('a loan paid off before the interest was put right', () => {
  // The page as it was: each payment held to what it showed as owed plus interest.
  const oldInterest = (b, rate) => Math.round(b * (rate / 12 / 100));
  const payOffTheOldWay = (loan) => {
    const paid = []; let bal = loan.loan_principal;
    while (bal > 0) {
      const i = oldInterest(bal, loan.loan_rate); const amount = Math.min(loan.loan_emi, bal + i);
      paid.push({ amount }); bal -= amount - i;
    }
    return paid;
  };

  it('stays paid off: 75,000 at 13%, and 5,000 other loans', () => {
    const one = { loan_principal: 75000, loan_rate: 13, loan_tenure_months: 12, loan_emi: 6699 };
    const s = loanStats(one, payOffTheOldWay(one));
    expect([s.outstanding, s.principalPaid, s.rows[0].interest, s.rows.at(-1).balanceAfter]).toEqual([0, 75000, 812, 0]);
    const open = [];
    for (let k = 0; k < 5000; k += 1) {
      const rate = [8, 8.75, 9.5, 10.25, 13][k % 5]; const months = 6 + (k % 55);
      const principal = 10000 + 50 * ((k * 7919) % 9000);
      const loan = { loan_principal: principal, loan_rate: rate, loan_tenure_months: months, loan_emi: emiOf(principal, rate, months) };
      if (loanStats(loan, payOffTheOldWay(loan)).outstanding !== 0) open.push(loan);
    }
    expect(open).toEqual([]);
  });

  it('a loan that was not paid off keeps the right figures', () => {
    const loan = { loan_principal: 75000, loan_rate: 13, loan_tenure_months: 12, loan_emi: 6699 };
    const allButOne = payOffTheOldWay(loan).slice(0, -1);
    expect(loanStats(loan, allButOne).rows[0].interest).toBe(813);
    expect(loanStats(loan, allButOne).outstanding).toBeGreaterThan(6000);
    expect(loanStats(loan, []).outstanding).toBe(75000);
  });
});
