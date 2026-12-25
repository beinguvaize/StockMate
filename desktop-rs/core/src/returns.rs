//! What a return from a bill gives back, as the server records it. For the browser
//! binding (core-wasm), as a second opinion on the web's `lib/returnRefund.js`.
//!
//! The server's functions this follows (migrations 20270171, 20270188, 20270253, 20270294, 20270295):
//!   `sale_order_discount_shares`  each bill line's part of the bill discount
//!   `write_sales_return_lines`    a returned line's GST rate and part of the discount
//!   `sales_return_line_terms`     which of the bill's lines a returned line belongs to
//!   `sales_return_refund_capped`  the refund held to what the bill has left
//!   `sales_return_refund_total`   the refund stored on the return: `booked` of
//!   `sales_return_figures`        the last return of a bill closes on what was paid for it
//!                                 (`sale_gst_way`), when the difference is a rounding
//!   `sales_return_gst_amount`     the GST the return takes back out of the books
//!   `client_refund_limit`         the most that may be paid back in money
//!
//! Two things differ from the bill's own rule ([`crate::bill::server_rule`]) and are
//! kept as the server has them: the discount is capped at the EXACT value of the goods
//! (not that value rounded), and an EXCLUSIVE refund is `ROUND(net, 2) + ROUND(gst, 2)`,
//! two roundings, where a bill's total is rounded once.
//!
//! The till's own returns (`refund.rs`) are another rule and are not touched.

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

/// A product's units on the bill at one GST rate and one price, and their part of the discount.
struct Sold {
    gst_bp: u32,
    price: BigInt,
    units: i128,
    share: BigInt,
    /// Units an earlier return, or this one, already took.
    gone: i128,
}

struct Terms {
    product: u32,
    /// In bill order.
    at: Vec<Sold>,
}

/// Half a thousandth of a unit: the server's slack when it counts units left.
const SLACK_MICRO: i128 = 500;
/// Two prices are the same to the server when they are this near, in 10^-5 rupee: a form may
/// round a price to the paisa.
const NEAR_E5: u32 = 501;

fn near(a: &BigInt, b: &BigInt, dp: u32) -> bool {
    (a - b).abs() <= pow10(dp - 5) * NEAR_E5
}

impl Terms {
    /// Which of the bill's prices the units already back came from (`sale_units_back`). Units go to
    /// the price nearest to their own, half a paisa at most; a price takes no more than was sold at
    /// it, and what does not fit goes to the next one near. The nearest pairs are served first over
    /// all that came back; of two as near the first on the bill, then the lower price that came back.
    fn took(&mut self, earlier: &[ReturnLine], dp: u32) {
        let mut back: Vec<(BigInt, u32, i128)> = Vec::new();
        for e in earlier.iter().filter(|e| e.product == self.product) {
            let price = e.price.at(dp);
            match back.iter_mut().find(|b| b.0 == price && b.1 == e.gst_bp) {
                Some(b) => b.2 += e.qty_micro as i128,
                None => back.push((price, e.gst_bp, e.qty_micro as i128)),
            }
        }
        back.sort_by(|a, b| (&a.0, a.1).cmp(&(&b.0, b.1)));
        let mut pairs = Vec::new();
        for (i, r) in self.at.iter().enumerate() {
            let same = |b: &(BigInt, u32, i128)| b.1 == r.gst_bp && near(&r.price, &b.0, dp);
            pairs.extend(back.iter().enumerate().filter(|(_, b)| same(b)).map(|(j, b)| ((&r.price - &b.0).abs(), i, j)));
        }
        pairs.sort();
        for (_, i, j) in pairs {
            let here = back[j].2.min(self.at[i].units - self.at[i].gone).max(0);
            self.at[i].gone += here;
            back[j].2 -= here;
        }
    }

    /// What a line of `qty` units takes: (GST rate, units sold, their share). Of the bill's lines
    /// that have the units left, those at the price and the rate it says; else at its price; else at
    /// its rate; else the first. If none has, the first line's rate over the whole product
    /// (`sales_return_line_terms`).
    fn take(&mut self, qty: i128, price: &BigInt, said: u32, dp: u32) -> (u32, i128, BigInt) {
        if self.at.len() > 1 {
            let fits = self.at.iter().enumerate().filter(|(_, r)| r.units - r.gone >= qty - SLACK_MICRO);
            // the first of the smallest: `false` sorts before `true`
            let own = fits.min_by_key(|(i, r)| (!near(&r.price, price, dp), r.gst_bp != said, *i)).map(|(i, _)| i);
            if let Some(i) = own {
                let r = &mut self.at[i];
                r.gone += qty;
                return (r.gst_bp, r.units, r.share.clone());
            }
        }
        (self.at[0].gst_bp, self.at.iter().map(|r| r.units).sum(), self.at.iter().map(|r| &r.share).sum())
    }
}

/// The refund for returning `back` from `bill`. `after_discount` is the bill's
/// `gst_after_discount` mark; without it the refund is units × rate, in a shop without GST less
/// their part by value of the bill's discount, and nothing more.
/// `earlier` is what the bill's standing returns already took, at the rates they were recorded with.
pub fn refund(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, earlier: &[ReturnLine], back: &[ReturnLine], mode: TaxMode) -> Refund {
    figures(bill, bill_discount, after_discount, earlier, back, mode, None)
}

/// [`refund`] as it is booked on a bill of which it is known what is left. `earlier` must be all
/// that is back of the bill.
pub fn refund_on_bill(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, earlier: &[ReturnLine], back: &[ReturnLine], mode: TaxMode, left: BillLeft) -> Result<Refund, AboveBill> {
    hold_to_bill(figures(bill, bill_discount, after_discount, earlier, back, mode, Some(left)), after_discount, bill, back, left)
}

/// Is everything on the bill back with this return?
fn all_back(bill: &[ReturnLine], earlier: &[ReturnLine], back: &[ReturnLine]) -> bool {
    let units = |of: &[ReturnLine], p: u32| of.iter().filter(|l| l.product == p).map(|l| l.qty_micro as i128).sum::<i128>();
    !bill.is_empty() && !back.is_empty() && bill.iter().all(|l| units(bill, l.product) <= SLACK_MICRO + units(earlier, l.product) + units(back, l.product))
}

fn figures(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, earlier: &[ReturnLine], back: &[ReturnLine], mode: TaxMode, left: Option<BillLeft>) -> Refund {
    let dp = bill.iter().chain(earlier).chain(back).map(|l| l.price.dp).chain([5]).max().unwrap_or(5);
    let paisa = pow10(dp + 4); // a value is qty (6 decimals) × price (dp decimals)
    let ten4 = BigInt::from(10_000);
    let value = |l: &ReturnLine| BigInt::from(l.qty_micro) * l.price.at(dp);

    let mut terms: Vec<Terms> = Vec::new();
    // GST on top of the whole bill, × 10^4
    let mut bill_gst = BigInt::zero();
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
            bill_gst += (v - &share) * BigInt::from(l.gst_bp);
            let t = match terms.iter().position(|t| t.product == l.product) {
                Some(t) => t,
                None => {
                    terms.push(Terms { product: l.product, at: Vec::new() });
                    terms.len() - 1
                }
            };
            let (at, price) = (&mut terms[t].at, l.price.at(dp));
            match at.iter_mut().find(|r| r.gst_bp == l.gst_bp && r.price == price) {
                Some(r) => {
                    r.units += l.qty_micro as i128;
                    r.share += share;
                }
                None => at.push(Sold { gst_bp: l.gst_bp, price, units: l.qty_micro as i128, share, gone: 0 }),
            }
        }
        for t in &mut terms {
            t.took(earlier, dp);
        }
    }

    // (what the customer paid for the line, before GST on top; its GST rate)
    let mut nets: Vec<(BigInt, u32)> = Vec::with_capacity(back.len());
    let mut shares = Vec::with_capacity(back.len());
    for l in back {
        let v = value(l);
        let t = terms.iter_mut().find(|t| t.product == l.product).map(|t| t.take(l.qty_micro as i128, &l.price.at(dp), l.gst_bp, dp));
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
    let all: BigInt = bill.iter().map(value).sum();
    let less = &all - (BigInt::from(bill_discount.max(0)) * &paisa).min(all.clone());
    let goods = if !after_discount && mode == TaxMode::None && all.is_positive() {
        // no line has a share of its own: the discount comes off the sum, by value
        round_big(&(&net * &less), &(&all * &paisa))
    } else {
        round_big(&net, &paisa)
    };
    let on_top = after_discount && mode == TaxMode::Exclusive;
    let own = if on_top { goods + gst } else { goods };
    // The last return of a bill is booked with what was paid for its goods less what went back
    // before, so that the parts add up to the bill. More than a rupee is no rounding.
    let total = match left {
        Some(left) if (after_discount || mode == TaxMode::None) && all_back(bill, earlier, back) => {
            let paid = if on_top { round_big(&(less * &ten4 + bill_gst), &(&paisa * &ten4)) } else { round_big(&less, &paisa) };
            let rest = paid.saturating_sub(left.given_back).max(0);
            // a total below its goods: the lines do not say what was paid
            if left.bill_total.saturating_add(1) >= paid && (own - rest).abs() <= 100 { rest } else { own }
        }
        _ => own,
    };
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
fn hold_to_bill(r: Refund, after_discount: bool, bill: &[ReturnLine], back: &[ReturnLine], left: BillLeft) -> Result<Refund, AboveBill> {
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
        for mode in [TaxMode::Exclusive, TaxMode::Inclusive] {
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
        let ex = |bill: &[ReturnLine], d, earlier: &[ReturnLine], back: &[ReturnLine]| {
            let r = refund(bill, d, true, earlier, back, TaxMode::Exclusive);
            (r.total, r.gst)
        };
        let (up, down) = ([one(500), one(1800)], [one(1800), one(500)]);
        assert_eq!(ex(&up, 0, &[], &up), (22_300, 2_300)); // 1
        assert_eq!(ex(&down, 0, &[], &down), (22_300, 2_300)); // 2
        assert_eq!(ex(&up, 0, &[], &[one(1800)]), (11_800, 1_800)); // 3a
        let gone = |gst_bp| [one(gst_bp)];
        assert_eq!(ex(&up, 0, &gone(1800), &[one(500)]), (10_500, 500)); // 3b
        assert_eq!(ex(&up, 0, &[], &[one(0)]), (10_500, 500)); // 4a: no rate said
        assert_eq!(ex(&up, 0, &gone(500), &[one(500)]), (11_800, 1_800)); // 4b: that one is gone
        assert_eq!(ex(&up, 0, &[], &[one(1800), one(1800)]), (22_300, 2_300)); // 5
        assert_eq!(ex(&up, 2_000, &[], &up), (20_070, 2_070)); // 6
        assert_eq!(ex(&up, 0, &[], &[l(1, 2000, "100", 500)]), (21_000, 1_000)); // 8: over both
        let r = refund(&up, 0, true, &[], &up, TaxMode::Inclusive);
        assert_eq!((r.total, r.gst), (20_000, 2_002)); // i1
    }

    /// The figures of supabase/tests/no_gst_return_discount_test.sql.
    #[test]
    fn a_shop_without_gst_gives_back_what_was_paid() {
        let b = [l(1, 3000, "100", 0), l(2, 1000, "200", 0)];
        let back = |bill: &[ReturnLine], d, back: &[ReturnLine]| {
            let r = refund(bill, d, false, &[], back, TaxMode::None);
            assert_eq!((r.gst, r.shares.iter().sum::<i64>()), (0, 0));
            r.total
        };
        assert_eq!(back(&[l(1, 10_000, "100", 0)], 10_000, &[l(1, 10_000, "100", 0)]), 90_000);
        assert_eq!((back(&b, 5_000, &b[..1]), back(&b, 5_000, &[l(1, 1000, "100", 0)]), back(&b, 5_000, &[l(1, 2000, "100", 0), b[1].clone()])), (27_000, 9_000, 36_000));
        assert_eq!(back(&[l(1, 1000, "333.33", 0)], 4_167, &[l(1, 1000, "333.33", 0)]), 29_166);
        assert_eq!(back(&[l(1, 1000, "100", 0)], 12_000, &[l(1, 1000, "100", 0)]), 0); // more than the goods
        assert_eq!(back(&b, 0, &b), 50_000);
        assert_eq!(back(&[l(1, 2000, "0", 0)], 1_000, &[l(1, 2000, "95", 0)]), 19_000); // no prices on the bill
    }

    /// Each price has its own share: units that were free carry nothing of the discount.
    #[test]
    fn one_product_at_two_prices() {
        let ex = |bill: &[ReturnLine], d, earlier: &[ReturnLine], back: &[ReturnLine]| {
            let r = refund(bill, d, true, earlier, back, TaxMode::Inclusive);
            (r.total, r.shares)
        };
        let paid = |units: i64| l(1, units * 1000, "100", 0);
        let free = |units: i64| l(1, units * 1000, "0", 0);
        for b in [[paid(5), free(5)], [free(5), paid(5)]] {
            assert_eq!(ex(&b, 10_000, &[], &[paid(5)]), (40_000, vec![10_000]));
            assert_eq!(ex(&b, 10_000, &[], &[free(5)]), (0, vec![0]));
            assert_eq!(ex(&b, 10_000, &[], &b).0, 40_000);
            assert_eq!(ex(&b, 10_000, &[paid(4)], &[paid(1)]), (8_000, vec![2_000]));
        }
        // the price comes before the rate, and the price of the form is rounded to the paisa
        let b = [l(1, 1000, "50", 500), l(1, 1000, "99.996", 1800)];
        let r = refund(&b, 1_500, true, &[], &[l(1, 1000, "100", 500)], TaxMode::Exclusive);
        assert_eq!((r.rates, r.shares), (vec![1800], vec![1_000]));
        // 0.00501 is the same price, 0.00502 is not: then the rate says which
        let which = |price: &str| refund(&b, 0, true, &[], &[l(1, 1000, price, 500)], TaxMode::Exclusive).rates[0];
        assert_eq!((which("99.99099"), which("99.99098")), (1800, 500));
        // all of that price are back: the next that has the units
        assert_eq!(ex(&[paid(1), l(1, 1000, "40", 0)], 1_400, &[paid(1)], &[paid(1)]), (9_600, vec![400]));
        // units that came back at a price rounded by a form are counted too: 5 at 20 and 5 at 10.005, 3 of
        // these back at 10.01. Two are left there; three are not, and at 10.02 none had been.
        let b = [l(1, 5000, "20", 0), l(1, 5000, "10.005", 0)];
        let share = |units: i64, before: &str| ex(&b, 1_500, &[l(1, 3000, before, 0)], &[l(1, units * 1000, "10.01", 0)]).1[0];
        assert_eq!((share(2, "10.01"), share(3, "10.01"), share(3, "10.02")), (200, 600, 300));
        // 3 back at 10.01 and 1 at 10.005 are the four sold at 10.005: the next is of the other line (9g)
        let b = [l(1, 4000, "10.005", 0), l(1, 4000, "20", 0)];
        let before = [l(1, 3000, "10.01", 0), l(1, 1000, "10.005", 0)];
        assert_eq!((ex(&b, 1_200, &before[1..], &before[1..]).1, ex(&b, 1_200, &before, &before[1..]).1), (vec![100], vec![200]));
        // near to two prices of the bill, it is of the nearest one only: the other has all its units left
        let b = [l(1, 1_000_000, "10.005", 0), l(1, 1_000_000, "10.01", 0)];
        assert_eq!(ex(&b, 1_000_750, &b[1..], &b[..1]).1, [500_250]);
        assert_eq!(ex(&b, 1_000_750, &b[..1], &b[1..]).1, [500_500]);
        // and what does not fit there is of the next: 4 at 10.01 are back, then one of the five at
        // 10.005 written as 10.01. Four of those are left, not five.
        let b = [l(1, 3000, "40", 0), l(1, 5000, "10.005", 0), l(1, 4000, "10.01", 0)];
        let before = [l(1, 4000, "10.01", 0), l(1, 1000, "10.01", 0)];
        let share = |before: &[ReturnLine], units: i64| ex(&b, 10_503, before, &[l(1, units * 1000, "10.005", 0)]).1[0];
        assert_eq!((share(&before[..1], 5), share(&before, 5), share(&before, 4)), (2_501, 4_376, 2_001));
        // the order the returns came in does not matter: 4 at 10.01 and 5 at 10.005 are each their own
        // price's, though the 10.01 line has room for the ones named first
        let b = [l(1, 5000, "10.005", 0), l(1, 5000, "10.01", 0)];
        let before = [l(1, 4000, "10.0075", 0), l(1, 5000, "10.005", 0)];
        let share = |before: &[ReturnLine]| ex(&b, 10_007, before, &[l(1, 1000, "10.005", 0)]).1[0];
        assert_eq!((share(&before), share(&[before[1].clone(), before[0].clone()])), (1_001, 1_001));
        // more than any one line had: over the whole product, as before
        assert_eq!(ex(&[paid(1), l(1, 1000, "40", 0)], 1_400, &[], &[l(1, 2000, "70", 0)]), (12_600, vec![1_400]));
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

    /// 20270295: the parts of a bill add up to it.
    #[test]
    fn the_last_return_closes_on_what_was_paid() {
        // 3 × 33.335 = 100.005: a bill of 100.01, and 33.34 for each
        let b = [l(1, 3000, "33.335", 0)];
        let one = l(1, 1000, "33.335", 0);
        let left = |bill_total, given_back| BillLeft { bill_total, given_back, cash_left: None };
        let last = |marked, mode, gone: usize, l| refund_on_bill(&b, 0, marked, &vec![one.clone(); gone], &[one.clone()], mode, l).map(|r| r.total);
        for (marked, mode) in [(true, TaxMode::Inclusive), (true, TaxMode::Exclusive), (true, TaxMode::None), (false, TaxMode::None)] {
            assert_eq!(last(marked, mode, 1, left(10_001, 3_334)), Ok(3_334), "one is still out");
            assert_eq!(last(marked, mode, 2, left(10_001, 6_668)), Ok(3_333));
            assert_eq!(last(marked, mode, 2, left(20_000, 6_567)), Ok(3_434), "a rupee");
            assert_eq!(last(marked, mode, 2, left(20_000, 6_566)), Ok(3_334), "more than a rupee: a wrong price, not a rounding");
            assert_eq!(last(marked, mode, 2, left(10_000, 6_668)), Ok(3_332), "and never more than the bill");
            assert_eq!(last(marked, mode, 2, left(9_999, 6_600)), Ok(3_334), "a total below its goods explains nothing");
        }
        // a bill of before the rule in a shop with GST: nothing is settled
        assert_eq!(last(false, TaxMode::Exclusive, 2, left(20_000, 6_668)), Ok(3_334));
    }

    #[test]
    fn two_roundings_on_a_price_before_gst() {
        // 0.125 × 41 = 5.125 -> 5.13; 5% of 5.125 = 0.25625 -> 0.26: 5.39 (a bill says 5.38)
        let b = [l(1, 125, "41", 500)];
        assert_eq!(refund(&b, 0, true, &[], &b, TaxMode::Exclusive).total, 539);
        let left = BillLeft { bill_total: 538, given_back: 0, cash_left: None };
        assert_eq!(refund_on_bill(&b, 0, true, &[], &b, TaxMode::Exclusive, left).map(|r| (r.total, r.gst)), Ok((538, 26)));
    }

    #[test]
    fn nothing_bad_happens_on_empty_input() {
        assert_eq!(refund(&[], 500, true, &[], &[], TaxMode::Inclusive), Refund::default());
        for marked in [true, false] {
            assert_eq!(refund(&[], 500, marked, &[], &[l(9, 1000, "10", 0)], TaxMode::None).total, 1_000);
        }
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
