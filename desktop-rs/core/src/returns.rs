//! What a return from a bill gives back, as the server records it. For the browser
//! binding (core-wasm), as a second opinion on the web's `lib/returnRefund.js`.
//!
//! The server's functions this follows (migrations 20270171, 20270188 and 20270253):
//!   `sale_order_discount_shares`  each bill line's part of the bill discount
//!   `write_sales_return_lines`    a returned line's GST rate and part of the discount
//!   `sales_return_line_terms`     which of the bill's lines a returned line belongs to
//!   `sales_return_refund_capped`  the refund held to what the bill has left
//!   `sales_return_refund_total`   the refund stored on the return
//!   `sales_return_gst_amount`     the GST the return takes back out of the books
//!   `client_refund_limit`         the most that may be paid back in money
//!
//! Two things differ from the bill's own rule ([`crate::bill::server_rule`]) and are
//! kept as the server has them: the discount is capped at the EXACT value of the goods
//! (not that value rounded), and an EXCLUSIVE refund is `ROUND(net, 2) + ROUND(gst, 2)`,
//! two roundings, where a bill's total is rounded once.
//!
//! The till's own returns (`bill::refund_share`) are another rule and are not touched.

use crate::bill::TaxMode;
use crate::wide::{pow10, round_big, Dec};
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::{Signed, Zero};

/// A line of the bill, or of the return. `product` only has to match between the two.
#[derive(Clone, Debug)]
pub struct ReturnLine {
    pub product: u32,
    /// Millionths. The server keeps a returned quantity as sent, and its till call takes
    /// up to 6 decimals, so three are not enough here. Never round to fit: refuse.
    pub qty_micro: i64,
    pub price: Dec,
    pub gst_bp: u32,
}

/// Integer paise.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Refund {
    pub total: i64,
    pub gst: i64,
    /// Each returned line's part of the bill discount, in line order.
    pub shares: Vec<i64>,
    /// The GST rate each returned line took, which the server stores on it.
    pub rates: Vec<u32>,
}

/// Units of a product at one GST rate that came back on the bill's earlier returns.
#[derive(Clone, Debug)]
pub struct Returned {
    pub product: u32,
    pub qty_micro: i64,
    pub gst_bp: u32,
}

/// A product's units on the bill at one GST rate, and their part of the discount.
struct AtRate {
    gst_bp: u32,
    sold: i128,
    share: BigInt,
    /// Units an earlier return, or this one, already took.
    gone: i128,
}

struct Terms {
    product: u32,
    /// In bill order.
    rates: Vec<AtRate>,
}

/// Half a thousandth of a unit: the server's slack when it counts units left.
const SLACK_MICRO: i128 = 500;

impl Terms {
    /// What a line of `qty` units takes: (GST rate, units sold, their share), those of the
    /// rate it says while that rate has the units left; else of the first rate that has;
    /// else the first line's rate over the whole product (`sales_return_line_terms`).
    fn take(&mut self, qty: i128, said: u32) -> (u32, i128, BigInt) {
        if self.rates.len() > 1 {
            let fits = |r: &AtRate| r.sold - r.gone >= qty - SLACK_MICRO;
            let own = self.rates.iter().position(|r| r.gst_bp == said && fits(r)).or_else(|| self.rates.iter().position(fits));
            if let Some(i) = own {
                let r = &mut self.rates[i];
                r.gone += qty;
                return (r.gst_bp, r.sold, r.share.clone());
            }
        }
        (self.rates[0].gst_bp, self.rates.iter().map(|r| r.sold).sum(), self.rates.iter().map(|r| &r.share).sum())
    }
}

/// The refund for returning `back` from `bill`. `after_discount` is the bill's
/// `gst_after_discount` mark; without it the refund is units × rate and nothing more.
/// `earlier` is what the bill's standing returns already took.
pub fn refund(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, earlier: &[Returned], back: &[ReturnLine], mode: TaxMode) -> Refund {
    let dp = bill.iter().chain(back).map(|l| l.price.dp).chain([4]).max().unwrap_or(4);
    let paisa = pow10(dp + 4); // a value is qty (6 decimals) × price (dp decimals)
    let ten4 = BigInt::from(10_000);
    let value = |l: &ReturnLine| BigInt::from(l.qty_micro) * l.price.at(dp);

    let mut terms: Vec<Terms> = Vec::new();
    if after_discount {
        let values: Vec<BigInt> = bill.iter().map(value).collect();
        let sub: BigInt = values.iter().sum();
        let d = (BigInt::from(bill_discount.max(0)) * &paisa).min(sub.clone());
        let mut given = BigInt::zero();
        for (i, (l, v)) in bill.iter().zip(&values).enumerate() {
            let share = if d.is_zero() {
                BigInt::zero()
            } else if i + 1 == bill.len() {
                &d - &given
            } else {
                BigInt::from(round_big(&(&d * v), &(&sub * &paisa))) * &paisa
            };
            given += &share;
            let at = match terms.iter().position(|t| t.product == l.product) {
                Some(at) => at,
                None => {
                    terms.push(Terms { product: l.product, rates: Vec::new() });
                    terms.len() - 1
                }
            };
            let rates = &mut terms[at].rates;
            match rates.iter_mut().find(|r| r.gst_bp == l.gst_bp) {
                Some(r) => {
                    r.sold += l.qty_micro as i128;
                    r.share += share;
                }
                None => rates.push(AtRate { gst_bp: l.gst_bp, sold: l.qty_micro as i128, share, gone: 0 }),
            }
        }
        for e in earlier {
            if let Some(r) = terms.iter_mut().find(|t| t.product == e.product).and_then(|t| t.rates.iter_mut().find(|r| r.gst_bp == e.gst_bp)) {
                r.gone += e.qty_micro as i128;
            }
        }
    }

    // (what the customer paid for the line, before GST on top; its GST rate)
    let mut nets: Vec<(BigInt, u32)> = Vec::with_capacity(back.len());
    let mut shares = Vec::with_capacity(back.len());
    for l in back {
        let v = value(l);
        let t = terms.iter_mut().find(|t| t.product == l.product).map(|t| t.take(l.qty_micro as i128, l.gst_bp));
        // The part of the discount per unit sold, times the units returned; never more
        // than the line is worth.
        let share = match &t {
            Some((_, sold, all)) if *sold > 0 && all.is_positive() => {
                let part = round_big(&(BigInt::from(l.qty_micro) * all), &(BigInt::from(*sold) * &paisa));
                (BigInt::from(part) * &paisa).min(v.clone())
            }
            _ => BigInt::zero(),
        };
        shares.push(round_big(&share, &paisa));
        nets.push((v - share, t.map_or(l.gst_bp, |t| t.0)));
    }

    let rates = nets.iter().map(|n| n.1).collect();
    let net: BigInt = nets.iter().map(|n| &n.0).sum();
    let gst = match mode {
        TaxMode::None => 0,
        TaxMode::Exclusive => {
            let on_top: BigInt = nets.iter().map(|(n, bp)| n * BigInt::from(*bp)).sum();
            round_big(&on_top, &(&paisa * &ten4))
        }
        TaxMode::Inclusive => {
            // net - net / (1 + bp/10^4) = net × bp / (10^4 + bp), over one denominator.
            let den = nets.iter().filter(|n| n.1 > 0).fold(BigInt::from(1), |a, n| a.lcm(&BigInt::from(10_000 + n.1 as i64)));
            let inside: BigInt = nets.iter().map(|(n, bp)| n * BigInt::from(*bp) * (&den / BigInt::from(10_000 + *bp as i64))).sum();
            round_big(&inside, &(&den * &paisa))
        }
    };
    let goods = round_big(&net, &paisa);
    let total = if after_discount && mode == TaxMode::Exclusive { goods + gst } else { goods };
    // GST above the refund means the line data is wrong: the server books none.
    Refund { total, gst: if gst > total { 0 } else { gst }, shares, rates }
}

/// What limits a refund on a bill, in paise.
#[derive(Clone, Copy, Debug)]
pub struct BillLeft {
    pub bill_total: i64,
    /// What the bill's standing returns came to.
    pub given_back: i64,
    /// Only for a bill with no customer that is not paid in full: the money received less
    /// the money paid back. None otherwise.
    pub cash_left: Option<i64>,
}

/// The refund comes to more than Rs 1 above what the bill has left: the server refuses it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AboveBill {
    pub left: i64,
}

/// A refund held to its bill (`sales_return_refund_capped`). It is cut to what the bill has
/// left; but on a marked bill, when it is more than Rs 1 above, it is refused, unless a
/// returned product is on more than one line of the bill. A walk-in gets at most the money
/// that came in.
pub fn hold_to_bill(r: Refund, after_discount: bool, bill: &[ReturnLine], back: &[ReturnLine], left: BillLeft) -> Result<Refund, AboveBill> {
    let room = left.bill_total.saturating_sub(left.given_back).max(0);
    let on_two_lines = back.iter().any(|b| bill.iter().filter(|l| l.product == b.product).count() > 1);
    if after_discount && !on_two_lines && r.total.saturating_sub(room) > 100 {
        return Err(AboveBill { left: room });
    }
    let total = r.total.min(room).min(left.cash_left.map_or(i64::MAX, |c| c.max(0)));
    Ok(Refund { total, gst: if r.gst > total { 0 } else { r.gst }, shares: r.shares, rates: r.rates })
}

/// The most that may be paid back in money, in paise. `value` is the return about to be
/// recorded (None: no return, only the credit held now); `balance` is what the customer
/// owes (negative: credit held), None for a walk-in, who is paid the whole value.
pub fn refund_limit(value: Option<i64>, balance: Option<i64>) -> i64 {
    match (value, balance) {
        (v, None) => v.unwrap_or(0).max(0),
        (None, Some(b)) => b.saturating_neg().max(0),
        (Some(v), Some(b)) => v.max(0).min(v.saturating_sub(b).max(0)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn l(product: u32, qty_milli: i64, price: &str, gst_bp: u32) -> ReturnLine {
        ReturnLine { product, qty_micro: qty_milli * 1000, price: Dec::parse(price, 8).unwrap(), gst_bp }
    }

    /// The DEV sample bill of the web's returnRefund.test.js: 2 × 250 at 18% and
    /// 1 × 500 at 5%, ₹100 off. process_sales_return stored 265.50 / GST 40.50
    /// (EXCLUSIVE) and 225.00 / 34.32 (INCLUSIVE) for one unit of the first.
    fn bill() -> Vec<ReturnLine> {
        vec![l(1, 2000, "250", 1800), l(2, 1000, "500", 500)]
    }

    #[test]
    fn the_dev_sample() {
        let one = [l(1, 1000, "250", 0)]; // the bill's rate counts, not the return line's
        let r = refund(&bill(), 10_000, true, &[], &one, TaxMode::Exclusive);
        assert_eq!(r, Refund { total: 26_550, gst: 4_050, shares: vec![2_500], rates: vec![1800] });
        let r = refund(&bill(), 10_000, true, &[], &one, TaxMode::Inclusive);
        assert_eq!(r, Refund { total: 22_500, gst: 3_432, shares: vec![2_500], rates: vec![1800] });
    }

    #[test]
    fn everything_back_is_the_whole_bill() {
        assert_eq!(refund(&bill(), 10_000, true, &[], &bill(), TaxMode::Exclusive).total, 100_350);
        assert_eq!(refund(&bill(), 10_000, true, &[], &bill(), TaxMode::Inclusive).total, 90_000);
    }

    #[test]
    fn an_unmarked_bill_gives_back_units_times_rate() {
        let one = [l(1, 1000, "250", 1800)];
        for mode in [TaxMode::Exclusive, TaxMode::Inclusive, TaxMode::None] {
            let r = refund(&bill(), 10_000, false, &[], &one, mode);
            assert_eq!((r.total, r.shares), (25_000, vec![0]));
        }
    }

    #[test]
    fn a_product_on_two_lines_shares_over_both() {
        let b = [l(1, 1000, "100", 1800), l(1, 3000, "100", 500)];
        let r = refund(&b, 4_000, true, &[], &[l(1, 1000, "100", 0)], TaxMode::Exclusive);
        assert_eq!(r, Refund { total: 10_620, gst: 1_620, shares: vec![1_000], rates: vec![1800] }); // first line's 18%
    }

    /// The cases of supabase/tests/return_own_gst_rate_test.sql, by its numbers.
    #[test]
    fn one_product_at_two_rates() {
        let one = |bp| l(1, 1000, "100", bp);
        let ex = |bill: &[ReturnLine], d, earlier: &[Returned], back: &[ReturnLine]| {
            let r = refund(bill, d, true, earlier, back, TaxMode::Exclusive);
            (r.total, r.gst)
        };
        let (up, down) = ([one(500), one(1800)], [one(1800), one(500)]);
        assert_eq!(ex(&up, 0, &[], &up), (22_300, 2_300)); // 1
        assert_eq!(ex(&down, 0, &[], &down), (22_300, 2_300)); // 2
        assert_eq!(ex(&up, 0, &[], &[one(1800)]), (11_800, 1_800)); // 3a
        let gone = |gst_bp| [Returned { product: 1, qty_micro: 1_000_000, gst_bp }];
        assert_eq!(ex(&up, 0, &gone(1800), &[one(500)]), (10_500, 500)); // 3b
        assert_eq!(ex(&up, 0, &[], &[one(0)]), (10_500, 500)); // 4a: no rate said
        assert_eq!(ex(&up, 0, &gone(500), &[one(500)]), (11_800, 1_800)); // 4b: that one is gone
        assert_eq!(ex(&up, 0, &[], &[one(1800), one(1800)]), (22_300, 2_300)); // 5
        assert_eq!(ex(&up, 2_000, &[], &up), (20_070, 2_070)); // 6
        assert_eq!(ex(&up, 0, &[], &[l(1, 2000, "100", 500)]), (21_000, 1_000)); // 8: over both
        let r = refund(&up, 0, true, &[], &up, TaxMode::Inclusive);
        assert_eq!((r.total, r.gst), (20_000, 2_002)); // i1
    }

    #[test]
    fn held_to_the_bill() {
        let left = |bill_total, given_back, cash_left| BillLeft { bill_total, given_back, cash_left };
        let r = |total, gst| Refund { total, gst, shares: vec![0], rates: vec![0] };
        let one = [l(1, 1000, "100", 1800)];
        let two = [l(1, 1000, "100", 1800), l(1, 1000, "100", 500)];
        let total = |o: Result<Refund, AboveBill>| o.map(|r| (r.total, r.gst));
        assert_eq!(total(hold_to_bill(r(539, 26), true, &one, &one, left(538, 0, None))), Ok((538, 26))); // 10
        assert_eq!(total(hold_to_bill(r(200, 0), true, &one, &one, left(100, 0, None))), Ok((100, 0))); // Rs 1: rounding
        assert_eq!(hold_to_bill(r(201, 0), true, &one, &one, left(100, 0, None)), Err(AboveBill { left: 100 }));
        assert_eq!(hold_to_bill(r(17_700, 2_700), true, &one, &one, left(23_600, 11_800, None)), Err(AboveBill { left: 11_800 })); // 11b
        assert_eq!(total(hold_to_bill(r(23_600, 3_600), true, &two, &two[..1], left(22_300, 0, None))), Ok((22_300, 3_600))); // 9
        assert_eq!(total(hold_to_bill(r(10_000, 0), false, &[], &one, left(9_000, 0, None))), Ok((9_000, 0))); // n1
        assert_eq!(total(hold_to_bill(r(2_500, 0), false, &[], &one, left(9_000, 7_500, None))), Ok((1_500, 0))); // n2b
        assert_eq!(total(hold_to_bill(r(10_000, 0), false, &[], &one, left(9_000, 0, Some(5_000)))), Ok((5_000, 0))); // n4
        assert_eq!(total(hold_to_bill(r(4_500, 600), false, &[], &one, left(9_000, 4_500, Some(500)))), Ok((500, 0))); // n5b; GST above it: none
        assert_eq!(total(hold_to_bill(r(500, 0), false, &[], &one, left(100, 900, Some(-5)))), Ok((0, 0)));
    }

    #[test]
    fn two_roundings_on_a_price_before_gst() {
        // 0.125 × 41 = 5.125 -> 5.13; 5% of 5.125 = 0.25625 -> 0.26: 5.39 (a bill says 5.38)
        let b = [l(1, 125, "41", 500)];
        assert_eq!(refund(&b, 0, true, &[], &b, TaxMode::Exclusive).total, 539);
    }

    #[test]
    fn nothing_bad_happens_on_empty_input() {
        assert_eq!(refund(&[], 500, true, &[], &[], TaxMode::Inclusive), Refund::default());
        assert_eq!(refund(&[], 500, true, &[], &[l(9, 1000, "10", 0)], TaxMode::None).total, 1_000);
    }

    #[test]
    fn a_quantity_with_more_than_three_decimals_is_not_rounded() {
        // As DEV stored it: 0.3335 sold at 100 + 18%, 0.1235 back -> 12.35 + 2.22.
        // Thousandths would give 0.124 (14.63) or 0.123 (14.51).
        let q = |qty_micro| ReturnLine { qty_micro, ..l(1, 0, "100", 1800) };
        let r = refund(&[q(333_500)], 0, true, &[], &[q(123_500)], TaxMode::Exclusive);
        assert_eq!((r.total, r.gst), (1_457, 222));
        // One millionth is a quantity, worth nothing.
        assert_eq!(refund(&[q(333_500)], 0, true, &[], &[q(1)], TaxMode::None).total, 0);
    }

    #[test]
    fn limit() {
        assert_eq!(refund_limit(Some(500), None), 500); // walk-in
        assert_eq!(refund_limit(Some(500), Some(200)), 300); // 200 owed is cleared first
        assert_eq!(refund_limit(Some(500), Some(900)), 0);
        assert_eq!(refund_limit(Some(500), Some(-900)), 500); // never above the return
        assert_eq!(refund_limit(None, Some(-900)), 900);
        assert_eq!(refund_limit(None, Some(900)), 0);
        assert_eq!(refund_limit(None, None), 0);
    }
}
