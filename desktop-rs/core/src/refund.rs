//! What the till pays back for a return, worked out by the server's rule
//! (`till_process_return` with `sales_return_refund_total`): one function for the
//! screen and for the save. `returns.rs` is the web's returns, another rule.

use crate::bill::{Bill, TaxMode, PAISA};
use crate::money::round_div;
use crate::wide::round_big;
use num_bigint::BigInt;

impl Bill {
    /// What the server books for `qty` (thousandths per line, 0 = stays), per line; the sum is the
    /// refund. Each line's `qty x rate` less its part of the discount, rounded to the paisa; then all
    /// lines together are rounded once, and with GST on top their GST once more. Each return stands
    /// alone, so a bill that comes back in parts can add up to a paisa or two more or less than was paid.
    ///
    /// Not the server's: a product on two lines at two prices. Its own line's price and share are used
    /// here (what the customer paid); the server takes those of the product's first line.
    pub fn refund_rule(&self, qty: &[i64]) -> Vec<i64> {
        let r = self.rule();
        let sub: i128 = r.value.iter().sum();
        let (mut net, mut gst, mut given) = (0i128, 0i128, 0i64);
        let mut out = Vec::with_capacity(self.lines.len());
        for (i, l) in self.lines.iter().enumerate() {
            let q = qty.get(i).copied().unwrap_or(0).max(0) as i128;
            let value = q * l.rate as i128 * 100;
            let share = round_div(q * r.shares[i].max(0) as i128, l.qty.max(1) as i128) as i128 * PAISA;
            let left = value - share.min(value);
            net += left;
            gst += left * l.tax_bp as i128;
            // the lines so far, as the server rounds them: the lines add up to the whole
            let so_far = match self.mode {
                TaxMode::Exclusive => round_div(net, PAISA) + round_div(gst, 10_000 * PAISA),
                TaxMode::Inclusive => round_div(net, PAISA),
                // no shares per line: the discount goes by value
                TaxMode::None => round_big(&(BigInt::from(net) * (sub - r.discount_exact)), &(BigInt::from(sub.max(1)) * PAISA)),
            };
            out.push(so_far - given);
            given = so_far;
        }
        out
    }

    /// What the customer gets back: [`Bill::refund_rule`], but never more than is left of what was paid
    /// when `given` paise went back before. The last lines get less.
    ///
    /// `closes`: this return brings back the last of the bill, and the server settles the roundings with it
    /// (20270295): what is left is paid, if that is within a rupee of the return's own figure.
    pub fn refund(&self, qty: &[i64], given: i64, closes: bool) -> Vec<i64> {
        let mut left = (self.totals().total - given.max(0)).max(0);
        let mut out = self.refund_rule(qty);
        let more = left - out.iter().sum::<i64>();
        if closes && (1..=100).contains(&more) {
            if let Some(i) = qty.iter().take(out.len()).rposition(|q| *q > 0) {
                out[i] += more;
            }
        }
        for x in &mut out {
            *x = (*x).min(left);
            left -= *x;
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use crate::bill::{Bill, Line, TaxMode};

    fn w(id: u32, qty: i64, rate: i64, bp: u32) -> Line {
        Line { product_id: id, name: String::new(), code: String::new(), qty, loose: true, rate, tax_bp: bp, cost: 0 }
    }
    fn l(id: u32, qty: i64, rate: i64, bp: u32) -> Line {
        w(id, qty * 1000, rate, bp)
    }
    fn bill(mode: TaxMode, lines: Vec<Line>, discount: i64) -> Bill {
        Bill { lines, discount, customer_id: None, mode }
    }

    /// By hand from the SQL: the lines are added up first and rounded once.
    #[test]
    fn a_refund_is_rounded_as_the_server_rounds_it() {
        // 3 x 0.335 kg at 10.01 = 3.35335 each: 10.06005 together, not 3 x 3.35
        let b = bill(TaxMode::Inclusive, vec![w(1, 335, 1_001, 0), w(2, 335, 1_001, 0), w(3, 335, 1_001, 0)], 0);
        assert_eq!(b.refund(&[335; 3], 0, false), vec![335, 336, 335]);
        // the price of 100.00 for 3 comes back one at a time: 33.33 each time, 99.99 in all
        let b = bill(TaxMode::Inclusive, vec![l(1, 3, 5_000, 0)], 5_000);
        assert_eq!((b.totals().total, b.refund(&[1000], 0, false), b.refund(&[3000], 0, false)), (10_000, vec![3_333], vec![10_000]));
        // GST on top: the goods and the GST are rounded apart. 2 x 0.05 at 18 %: 0.10 + 0.018
        let b = bill(TaxMode::Exclusive, vec![l(1, 2, 5, 1800)], 0);
        assert_eq!((b.refund_rule(&[1000]), b.refund_rule(&[2000])), (vec![6], vec![12]));
        // the shares of the contract's example: 93.33 + 16.80; then 140.00 + 19.13 in all
        let b = bill(TaxMode::Exclusive, vec![l(1, 1, 10_000, 1800), l(2, 1, 5_000, 500)], 1_000);
        assert_eq!(b.refund(&[1000, 1000], 0, false), vec![11_013, 4_900]);
        // no GST: the discount goes by value and nothing is rounded before the end. 1/3 of 10.00 off 30.00
        let b = bill(TaxMode::None, vec![l(1, 1, 1_000, 0), l(2, 2, 1_000, 0)], 1_000);
        assert_eq!((b.refund(&[1000, 0], 0, false), b.refund(&[1000, 1000], 0, false), b.refund(&[1000, 2000], 0, false)), (vec![667, 0], vec![667, 666], vec![667, 1_333]));
        // nothing back, too few quantities, a free bill, an empty one
        assert_eq!(b.refund(&[], 0, false), vec![0, 0]);
        for mode in [TaxMode::Inclusive, TaxMode::Exclusive, TaxMode::None] {
            assert_eq!(bill(mode, vec![l(1, 3, 3_333, 1800)], 9_999).refund(&[2000], 0, false), vec![0]);
            assert_eq!(bill(mode, vec![], 0).refund(&[1000], 0, false), Vec::<i64>::new());
        }
    }

    /// The dearer line of one product comes back at its own price.
    #[test]
    fn a_product_at_two_prices_goes_back_at_the_price_of_its_line() {
        let b = bill(TaxMode::Inclusive, vec![l(1, 1, 5_560, 0), l(1, 1, 6_680, 0)], 0);
        assert_eq!((b.refund(&[1000, 0], 0, false), b.refund(&[0, 1000], 0, false)), (vec![5_560, 0], vec![0, 6_680]));
    }

    /// As the server does from 20270295 on, when the last of a bill is back.
    #[test]
    fn the_last_return_closes_on_what_was_paid() {
        // 100.00 for 3: 33.33 each time, 33.34 the last time
        let b = bill(TaxMode::Inclusive, vec![l(1, 3, 5_000, 0)], 5_000);
        assert_eq!((b.refund(&[1000], 6_666, false), b.refund(&[1000], 6_666, true)), (vec![3_333], vec![3_334]));
        // on the last line that comes back, and less as well as more
        let b = bill(TaxMode::Inclusive, vec![l(1, 1, 100, 0), l(2, 1, 100, 0), l(3, 1, 0, 0)], 0);
        assert_eq!((b.refund(&[1000, 1000, 0], 0, true), b.refund(&[0, 1000, 0], 97, true)), (vec![100, 100, 0], vec![0, 103, 0]));
        assert_eq!(b.refund(&[0, 1000, 0], 103, true), vec![0, 97, 0]);
        // a rupee is a rounding, more is a wrong price: that stays what it is
        assert_eq!((b.refund(&[0, 1000, 0], 0, true), b.refund(&[0, 1000, 0], 1, true)), (vec![0, 200, 0], vec![0, 199, 0]));
        let b = bill(TaxMode::Inclusive, vec![l(1, 1, 101, 0), l(2, 1, 100, 0)], 0);
        assert_eq!((b.refund(&[0, 1000], 0, true), b.refund(&[], 0, true)), (vec![0, 100], vec![0, 0]));
    }

    #[test]
    fn never_more_than_was_paid() {
        // 2.00 for 3: 0.67 each time, the third time 0.66 is left
        let b = bill(TaxMode::Inclusive, vec![l(1, 3, 100, 0)], 100);
        assert_eq!((b.refund_rule(&[1000]), b.refund(&[1000], 67, false), b.refund(&[1000], 134, false)), (vec![67], vec![67], vec![66]));
        assert_eq!((b.refund(&[1000], 200, false), b.refund(&[1000], 999, false)), (vec![0], vec![0]));
        // the last line gets less, not the first
        let b = bill(TaxMode::Inclusive, vec![l(1, 1, 100, 0), l(2, 1, 100, 0)], 0);
        assert_eq!(b.refund(&[1000, 1000], 1, false), vec![100, 99]);
        // whatever the goods, the price and the discount: all at once, and one after the other
        let mut x = 7u64;
        let mut r = |n: u64| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            (x % n) as i64
        };
        for i in 0..3_000 {
            let mode = [TaxMode::Exclusive, TaxMode::Inclusive, TaxMode::None][i % 3];
            let lines: Vec<Line> = (0..1 + r(5)).map(|p| w(p as u32, 1 + r(4_999), 1 + r(20_000), [0, 500, 1200, 1800][r(4) as usize])).collect();
            let mut b = bill(mode, lines, 0);
            let gross = b.totals().gross;
            b.discount = [0, r(gross as u64 + 1), gross][r(3) as usize];
            let paid = b.totals().total;
            if paid < 0 {
                continue;
            }
            let all: Vec<i64> = b.lines.iter().map(|l| l.qty).collect();
            let (mut left, mut given) = (all.clone(), 0);
            for _ in 0..4 {
                let back: Vec<i64> = left.iter().map(|q| r(*q as u64 + 1)).collect();
                left.iter_mut().zip(&back).for_each(|(l, q)| *l -= q);
                given += b.refund(&back, given, false).iter().sum::<i64>();
            }
            given += b.refund(&left, given, false).iter().sum::<i64>();
            assert!(given <= paid && b.refund(&all, 0, false).iter().sum::<i64>() <= paid, "{b:?}: paid {paid}, back {given}");
        }
    }
}
