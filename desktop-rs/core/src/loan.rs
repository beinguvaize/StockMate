//! A loan the shop repays: its monthly instalment, what is still owed, and how one payment
//! splits into interest and principal. For the browser binding, as a second opinion.
//!
//! The server has NO rule for these: it stores what the web sends (the instalment on the
//! account, the payment, and its interest as an expense, which is in the P&L). So this
//! follows the web's `emiOf`, `loanStats` and `payEMI` (`hooks/useAccounts.js`), exactly:
//!
//! - the monthly rate is the yearly one / 12, on the reducing balance;
//! - instalment = P·r·(1+r)^n / ((1+r)^n − 1), or P / n without interest. Rounded once;
//! - instalment, interest, principal and outstanding are whole rupees. Interest is charged
//!   once per payment, whatever the days between two payments;
//! - a payment smaller than its interest adds the rest to what is owed;
//! - the last payment is held to what is owed plus its interest.
//!
//! The web's balance can go half a rupee below zero when the principal has paise; it is
//! cleared then, and here it is 0.

use crate::money::round_div;
use crate::wide::{pow10, round_big, Dec};
use num_bigint::BigInt;
use num_traits::pow;

/// Paise, except the rate and the months.
#[derive(Clone, Debug)]
pub struct Loan {
    pub principal: i64,
    /// Percent a year.
    pub rate_pct: Dec,
    pub months: u32,
    /// The instalment saved with the loan; None: worked out.
    pub emi: Option<i64>,
}

/// Paise, whole rupees.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Payment {
    pub amount: i64,
    pub interest: i64,
    pub principal: i64,
}

/// Paise, whole rupees.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LoanFigures {
    pub emi: i64,
    pub outstanding: i64,
    pub interest_paid: i64,
    pub principal_paid: i64,
}

const RUPEE: i64 = 100;

/// Saturating here and below: years of unpaid interest at a mistyped rate must not panic.
fn rupees(paise: i64) -> i64 {
    round_div(paise as i128, RUPEE as i128).saturating_mul(RUPEE)
}

/// The monthly instalment.
pub fn emi(principal: i64, rate_pct: &Dec, months: u32) -> i64 {
    if principal <= 0 || months == 0 {
        return 0;
    }
    let p = BigInt::from(principal);
    // 1 + r = a / b
    let b: BigInt = pow10(rate_pct.dp) * 1200;
    let a: BigInt = &b + &rate_pct.mant;
    let (n, d) = if a == b {
        (p, BigInt::from(months) * RUPEE)
    } else {
        let (an, bn) = (pow(a.clone(), months as usize), pow(b.clone(), months as usize));
        (p * &rate_pct.mant * &an, b * (an - bn) * RUPEE)
    };
    round_big(&n, &d).saturating_mul(RUPEE)
}

fn interest(balance: i64, rate_pct: &Dec) -> i64 {
    round_big(&(BigInt::from(balance) * &rate_pct.mant), &(pow10(rate_pct.dp) * 1200 * RUPEE)).saturating_mul(RUPEE)
}

/// Where the loan stands after `paid` (amounts, oldest first).
pub fn loan_figures(l: &Loan, paid: &[i64]) -> LoanFigures {
    let mut f = LoanFigures { emi: l.emi.unwrap_or_else(|| emi(l.principal, &l.rate_pct, l.months)), ..LoanFigures::default() };
    let mut balance = l.principal;
    for amount in paid {
        let i = interest(balance, &l.rate_pct);
        let p = rupees(*amount).saturating_sub(i).min(rupees(balance));
        balance = balance.saturating_sub(p).max(0);
        f.interest_paid = f.interest_paid.saturating_add(i);
        f.principal_paid = f.principal_paid.saturating_add(p);
    }
    f.outstanding = rupees(balance);
    f
}

/// The next payment as it is saved. `asked` None: the instalment.
pub fn next_payment(l: &Loan, f: &LoanFigures, asked: Option<i64>) -> Payment {
    let interest = interest(f.outstanding, &l.rate_pct);
    let amount = rupees(asked.unwrap_or(f.emi)).min(f.outstanding.saturating_add(interest));
    Payment { amount, interest, principal: (amount - interest).max(0) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn d(s: &str) -> Dec {
        Dec::parse(s, 3).unwrap()
    }
    fn loan(rupees: i64, rate: &str, months: u32) -> Loan {
        Loan { principal: rupees * 100, rate_pct: d(rate), months, emi: None }
    }

    #[test]
    fn instalments_worked_by_hand() {
        // 1,00,000 at 12% over 12 months: 8,884.88; without interest over 7: 14,285.71
        assert_eq!(emi(10_000_000, &d("12"), 12), 888_500);
        assert_eq!(emi(10_000_000, &d("0"), 7), 1_428_600);
        // one month: the principal and one month's interest
        assert_eq!(emi(10_000_000, &d("12"), 1), 10_100_000);
        assert_eq!((emi(0, &d("12"), 12), emi(100, &d("12"), 0)), (0, 0));
        // 40 years with a long rate does not overflow
        assert_eq!(emi(10_000_000, &d("9.123456789012345678"), 480) / 100, 781);
    }

    #[test]
    fn half_a_rupee_goes_up() {
        // 1,050 at 12%: 10.50 of interest
        let l = loan(1_050, "12", 12);
        let p = next_payment(&l, &loan_figures(&l, &[]), Some(20_000));
        assert_eq!(p, Payment { amount: 20_000, interest: 1_100, principal: 18_900 });
        assert_eq!(emi(15 * 100, &d("0"), 2), 800); // 7.50
    }

    #[test]
    fn payments_one_after_another() {
        let l = loan(10_000, "12", 12);
        // 1,000 (interest 100), then 50 (interest 91: 41 more is owed)
        let f = loan_figures(&l, &[100_000, 5_000]);
        assert_eq!((f.outstanding, f.interest_paid, f.principal_paid), (914_100, 19_100, 85_900));
        assert_eq!(next_payment(&l, &f, None), Payment { amount: f.emi, interest: 9_100, principal: f.emi - 9_100 });
    }

    #[test]
    fn the_last_payment_is_what_is_owed() {
        let l = loan(1_000, "12", 12);
        assert_eq!(next_payment(&l, &loan_figures(&l, &[]), Some(500_000)), Payment { amount: 101_000, interest: 1_000, principal: 100_000 });
        let f = loan_figures(&l, &[500_000, 10_000]);
        assert_eq!((f.outstanding, f.interest_paid, f.principal_paid), (0, 1_000, 100_000));
        // 100.50 owed: 101 clears it, and a later payment changes nothing
        let odd = Loan { principal: 10_050, emi: Some(5_000), ..loan(0, "0", 3) };
        let f = loan_figures(&odd, &[10_100, 10_100]);
        assert_eq!((f.emi, f.outstanding, f.principal_paid), (5_000, 0, 10_100));
    }
}
