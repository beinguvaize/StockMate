//! How old the money is that is owed, by customers or to suppliers. For the browser binding,
//! as a second opinion on the web's `buildAging` (`lib/receivableAging.js`), the age bands of
//! the Clients list (`lib/overdue.js`) and supplier ageing (`reports/apAgingFigures.js`).
//! Which bills are unpaid, and by how much, is given.
//!
//! Bills have no due dates, so the age is the days since the bill: 0 for a bill dated after
//! today. The caller adds groups up for a screen that has fewer, and supplier ageing, which
//! allows 30 days, reads the first group as not yet due. Each unpaid amount is rounded once,
//! to the paisa; every other figure is a sum, but for [`overdue`].

use crate::money::round_div;

/// 0-30, 31-60, 61-90, 91-120, 121-150 and over 150 days.
pub const GROUPS: usize = 6;

#[derive(Clone, Copy, Debug)]
pub struct Unpaid {
    /// The customer's or supplier's place in the caller's list.
    pub who: usize,
    /// yyyymmdd
    pub day: i64,
    /// Ten-thousandths of a rupee.
    pub unpaid_e4: i64,
}

/// Paise.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Owed {
    pub total: i64,
    pub groups: [i64; GROUPS],
    pub bills: i64,
    /// The age of the oldest bill.
    pub oldest: i64,
}

impl Owed {
    fn add(&mut self, amount: i64, days: i64) {
        self.total += amount;
        self.groups[group(days)] += amount;
        self.bills += 1;
        self.oldest = self.oldest.max(days);
    }
}

fn group(days: i64) -> usize {
    [30, 60, 90, 120, 150].iter().filter(|last| days > **last).count()
}

/// The part of a balance that is on bills over 30 days old. The balance has the last word on
/// what is owed, so it is split as the bills are. Half a rupee or less counts as nothing owed.
pub fn overdue(bills: &Owed, balance: i64) -> i64 {
    if balance <= 50 || bills.total <= 0 {
        return 0;
    }
    round_div(balance as i128 * (bills.total - bills.groups[0]) as i128, bills.total as i128)
}

/// Days since 1 March of year 0, for a yyyymmdd day.
fn day_number(day: i64) -> i64 {
    let (y, m, d) = (day / 10_000, day / 100 % 100, day % 100);
    // The year starts in March, so the leap day is its last.
    let (y, m) = if m > 2 { (y, m - 3) } else { (y - 1, m + 9) };
    y * 365 + y / 4 - y / 100 + y / 400 + (m * 153 + 2) / 5 + d
}

/// One entry a customer, then everybody together.
pub fn ageing(bills: &[Unpaid], customers: usize, today: i64) -> (Vec<Owed>, Owed) {
    let mut each = vec![Owed::default(); customers];
    let mut all = Owed::default();
    for b in bills {
        let amount = round_div(b.unpaid_e4 as i128, 100);
        let days = (day_number(today) - day_number(b.day)).max(0);
        if let Some(who) = each.get_mut(b.who) {
            who.add(amount, days);
        }
        all.add(amount, days);
    }
    (each, all)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn days_across_months_and_leap_years() {
        let days = |a, b| day_number(b) - day_number(a);
        assert_eq!(days(20260301, 20260301), 0);
        assert_eq!(days(20260228, 20260301), 1);
        assert_eq!(days(20280228, 20280301), 2);
        assert_eq!(days(20251224, 20261224), 365);
        assert_eq!(days(20000101, 20260101), 9497);
    }

    #[test]
    fn a_group_ends_on_its_last_day() {
        assert_eq!([0, 30, 31, 60, 61, 90, 91, 120, 121, 150, 151].map(group), [0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5]);
    }

    #[test]
    fn sums_are_of_rounded_amounts() {
        let b = |who, day, unpaid_e4| Unpaid { who, day, unpaid_e4 };
        let (each, all) = ageing(&[b(0, 20261224, 10050), b(1, 20261101, 10050), b(0, 20261231, 20000)], 2, 20261224);
        assert_eq!(each[0], Owed { total: 301, groups: [301, 0, 0, 0, 0, 0], bills: 2, oldest: 0 });
        assert_eq!(each[1], Owed { total: 101, groups: [0, 101, 0, 0, 0, 0], bills: 1, oldest: 53 });
        assert_eq!((all.total, all.bills, all.oldest), (402, 3, 53));
    }

    #[test]
    fn the_overdue_part_of_a_balance() {
        let bills = Owed { total: 300, groups: [100, 200, 0, 0, 0, 0], bills: 2, oldest: 40 };
        assert_eq!([300, 1000, 101, 51, 50, 0, -500].map(|b| overdue(&bills, b)), [200, 667, 67, 34, 0, 0, 0]);
        let half = Owed { total: 200, groups: [100, 100, 0, 0, 0, 0], ..bills };
        assert_eq!(overdue(&half, 101), 51);
        assert_eq!(overdue(&Owed::default(), 1000), 0);
    }
}
