//! What each person is paid in a pay run: pay for the days, provident fund (PF), ESI,
//! professional tax, tax advised by the accountant (TDS), and what is left to pay. For the
//! browser binding, as a second opinion.
//!
//! The rule is the web's `lib/payRun.js`, `lib/monthlyPay.js` and `lib/statutory.js`, which
//! the server function `payroll-run` runs as they are. This follows them on exact numbers:
//!
//! - a salary is paid by calendar days: salary x days paid / days it covers, to the rupee;
//!   a day-rate wage is the sum of the days, to the rupee;
//! - PF, professional tax and TDS go to the nearest rupee, ESI up to the next one. All are
//!   worked out on the rounded pay;
//! - professional tax: the slab is read on the months the state goes by (1, 6 or 12), then
//!   divided back to one month and held to a twelfth of the yearly limit;
//! - what earlier runs already took for the same days comes off each deduction, never below 0;
//! - net pay is rounded once more (a bonus may have paise) and is never below 0.
//!
//! Rates, limits and slabs are INPUT: the caller passes the ones in `statutory.js`. None is
//! kept here, so a change of rate stays in one place. Whether they are right in law is not
//! looked at. How many days a person worked, was absent, or was paid for before, is input too.

use crate::money::round_div;

const RUPEE: i64 = 100;
/// The four deductions, in the order of a pay slip.
pub const DEDUCTIONS: usize = 4;

/// Shares in millionths (12% = 120,000), money in paise.
#[derive(Clone, Copy, Debug)]
pub struct Rates {
    pub pf_e6: i64,
    /// PF is worked out on at most this much pay, unless the person pays on all of it.
    pub pf_ceiling: i64,
    pub esi_e6: i64,
    /// Above this pay there is no ESI.
    pub esi_limit: i64,
    /// Professional tax: the most in a year.
    pub tax_year_cap: i64,
}

/// A state's professional tax.
#[derive(Clone, Debug)]
pub struct Slabs {
    /// Months of pay the slabs are read on.
    pub months: u32,
    /// (pay up to and including, tax), lowest first. An open top slab has the largest number.
    pub rows: Vec<(i64, i64)>,
}

#[derive(Clone, Debug)]
pub enum Pay {
    /// `lost_halves`: half days not paid. `cycle_days`: the days the salary covers.
    Salary { salary: i64, cycle_days: u32, period_days: u32, lost_halves: u32 },
    /// Each day's wage, in 1/10,000 rupee.
    Days(Vec<i64>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pf {
    No,
    Capped,
    FullPay,
}

#[derive(Clone, Debug)]
pub struct Person {
    pub pay: Pay,
    pub pf: Pf,
    pub esi: bool,
    pub tax: Option<Slabs>,
    pub tds: i64,
    /// Paid by earlier runs for the same days.
    pub paid_before: i64,
    /// Taken by earlier runs for the same days, whole rupees: per deduction, and a sum
    /// saved without its parts.
    pub taken_before: [i64; DEDUCTIONS],
    pub taken_before_other: i64,
    /// Overtime + commission + bonus - other deductions.
    pub extras: i64,
}

/// Paise.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PayLine {
    pub base: i64,
    /// What the unpaid days cost.
    pub lost: i64,
    /// PF, ESI, professional tax, TDS.
    pub deductions: [i64; DEDUCTIONS],
    pub net: i64,
}

fn rupees(n: i128, d: i128) -> i64 {
    round_div(n, d * RUPEE as i128) * RUPEE
}

fn base_pay(p: &Pay) -> (i64, i64) {
    match p {
        Pay::Days(wages) => (rupees(wages.iter().map(|w| *w as i128).sum(), 100), 0),
        Pay::Salary { salary, cycle_days, period_days, lost_halves } => {
            if *salary <= 0 || *cycle_days == 0 {
                return (0, 0);
            }
            let halves = *period_days as i64 * 2;
            let of = |h: i64| rupees(*salary as i128 * h as i128, *cycle_days as i128 * 2);
            let lost = *lost_halves as i64;
            (of((halves - lost).max(0)), of(halves).min(of(lost)))
        }
    }
}

fn month_tax(pay: i64, s: &Slabs, year_cap: i64) -> i64 {
    if pay <= 0 || s.months == 0 {
        return 0;
    }
    let read_on = pay as i128 * s.months as i128;
    let charge = s.rows.iter().find(|(up_to, _)| read_on <= *up_to as i128).map_or(0, |r| r.1);
    // The smaller of charge / months and cap / 12.
    let (charge, cap, months) = (charge as i128 * 12, year_cap as i128 * s.months as i128, s.months as i128);
    rupees(charge.min(cap), months * 12)
}

/// Takes off what earlier runs took: each deduction's own, then a sum without parts, spread
/// by what is left on each (whole rupees; the largest fractions get the odd ones).
fn less_taken(lines: &mut [i64; DEDUCTIONS], before: &[i64; DEDUCTIONS], other: i64) {
    for (l, b) in lines.iter_mut().zip(before) {
        *l -= (*l).min((*b).max(0));
    }
    let pool: i64 = lines.iter().sum();
    let rest = pool.min(other.max(0));
    if rest == 0 {
        return;
    }
    let d = pool as i128 * RUPEE as i128;
    let share = lines.map(|l| rest as i128 * l as i128);
    let mut odd = rest;
    for (l, n) in lines.iter_mut().zip(&share) {
        let take = (n / d) as i64 * RUPEE;
        *l -= take;
        odd -= take;
    }
    // The odd rupees, one each, to the largest fractions; on a tie the first.
    let mut left = share.map(|n| n % d);
    while odd > 0 {
        let mut at = 0;
        for i in 1..DEDUCTIONS {
            if left[i] > left[at] {
                at = i;
            }
        }
        left[at] = -1;
        lines[at] -= RUPEE;
        odd -= RUPEE;
    }
}

pub fn pay_line(p: &Person, r: &Rates) -> PayLine {
    let (base, lost) = base_pay(&p.pay);
    let on = |pay: i64, share: i64| pay.max(0) as i128 * share as i128;
    let pf = match p.pf {
        Pf::No => 0,
        Pf::Capped => rupees(on(base.min(r.pf_ceiling), r.pf_e6), 1_000_000),
        Pf::FullPay => rupees(on(base, r.pf_e6), 1_000_000),
    };
    let esi = if p.esi && base <= r.esi_limit {
        let d = 1_000_000 * RUPEE as i128;
        ((on(base, r.esi_e6) + d - 1) / d) as i64 * RUPEE
    } else {
        0
    };
    let tax = p.tax.as_ref().map_or(0, |s| month_tax(base, s, r.tax_year_cap));
    let mut deductions = [pf, esi, tax, rupees(p.tds.max(0) as i128, 1)];
    less_taken(&mut deductions, &p.taken_before, p.taken_before_other);
    let net = base + p.extras - p.paid_before - deductions.iter().sum::<i64>();
    PayLine { base, lost, deductions, net: rupees(net as i128, 1).max(0) }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Made-up rates: the real ones live in statutory.js.
    const R: Rates = Rates { pf_e6: 100_000, pf_ceiling: 10_000_00, esi_e6: 10_000, esi_limit: 20_000_00, tax_year_cap: 1_200_00 };

    fn person(pay: Pay) -> Person {
        Person { pay, pf: Pf::No, esi: false, tax: None, tds: 0, paid_before: 0, taken_before: [0; 4], taken_before_other: 0, extras: 0 }
    }
    fn salary(rupees: i64, cycle_days: u32, period_days: u32, lost_halves: u32) -> Pay {
        Pay::Salary { salary: rupees * 100, cycle_days, period_days, lost_halves }
    }
    fn base(p: Pay) -> (i64, i64) {
        let l = pay_line(&person(p), &R);
        (l.base, l.lost)
    }

    #[test]
    fn pay_for_the_days() {
        assert_eq!(base(salary(15_000, 30, 30, 0)), (15_000_00, 0));
        assert_eq!(base(salary(15_000, 30, 30, 3)), (14_250_00, 750_00));
        // 7,500 over 28 days, 3.5 of them: 937.50 exactly, so 938
        assert_eq!(base(salary(7_500, 28, 28, 49)).0, 938_00);
        // a week's wage run over a month, and more days lost than the run has
        assert_eq!(base(salary(700, 7, 31, 0)).0, 3_100_00);
        assert_eq!(base(salary(700, 7, 2, 10)), (0, 200_00));
        assert_eq!(base(salary(0, 30, 30, 0)), (0, 0));
        // 400, 200 and 333.25: 933.25
        assert_eq!(base(Pay::Days(vec![4_000_000, 2_000_000, 3_332_500])), (933_00, 0));
    }

    #[test]
    fn deductions() {
        let tax = |months, rows: &[(i64, i64)]| Some(Slabs { months, rows: rows.to_vec() });
        let mut p = Person { pf: Pf::Capped, esi: true, tds: 99_60, tax: tax(6, &[(90_000_00, 0), (i64::MAX, 135_00)]), ..person(salary(15_001, 30, 30, 0)) };
        // PF on 10,000; ESI 150.01 up to 151; 135 / 6 = 22.50 up to 23; TDS 99.60
        assert_eq!(pay_line(&p, &R).deductions, [1_000_00, 151_00, 23_00, 100_00]);
        assert_eq!(pay_line(&p, &R).net, (15_001 - 1_274) * 100);
        p.pf = Pf::FullPay;
        assert_eq!(pay_line(&p, &R).deductions[0], 1_500_00);
        // exactly on the slab's end, and exactly on the ESI limit
        p.pay = salary(15_000, 30, 30, 0);
        assert_eq!(pay_line(&p, &R).deductions[1..3], [150_00, 0]);
        p.pay = salary(20_000, 30, 30, 0);
        assert_eq!(pay_line(&p, &R).deductions[1], 200_00);
        p.pay = salary(20_001, 30, 30, 0);
        assert_eq!(pay_line(&p, &R).deductions[1], 0);
        // the yearly limit: 1,200 / 12
        p.tax = tax(1, &[(i64::MAX, 500_00)]);
        assert_eq!(pay_line(&p, &R).deductions[2], 100_00);
        // no pay: only the advised tax, and nothing below 0
        p.pay = salary(0, 30, 30, 0);
        assert_eq!((pay_line(&p, &R).deductions, pay_line(&p, &R).net), ([0, 0, 0, 100_00], 0));
    }

    #[test]
    fn earlier_runs_and_extras() {
        let mut p = Person { pf: Pf::Capped, esi: true, tds: 100_00, ..person(salary(10_000, 30, 30, 0)) };
        assert_eq!(pay_line(&p, &R).deductions, [1_000_00, 100_00, 0, 100_00]);
        p.taken_before = [400_00, 500_00, 7_00, 0];
        assert_eq!(pay_line(&p, &R).deductions, [600_00, 0, 0, 100_00]);
        // 10 spread over 600 and 100: 8.57 and 1.43, so 9 and 1
        p.taken_before_other = 10_00;
        assert_eq!(pay_line(&p, &R).deductions, [591_00, 0, 0, 99_00]);
        p.taken_before_other = 9_999_00;
        assert_eq!(pay_line(&p, &R).deductions, [0; 4]);
        (p.paid_before, p.extras) = (4_000_00, 50_50);
        assert_eq!(pay_line(&p, &R).net, 6_051_00);
        p.paid_before = 20_000_00;
        assert_eq!(pay_line(&p, &R).net, 0);
    }
}
