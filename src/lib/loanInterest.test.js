import { describe, it, expect, vi } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn() }));
const { loanStats } = await import('../hooks/useAccounts');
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
