//! What a return from a bill gives back, as the server records it. For the browser
//! binding (core-wasm), as a second opinion on the web's `lib/returnRefund.js`.
//!
//! The server's functions this follows (migrations 20270171 and 20270188):
//!   `sale_order_discount_shares`  each bill line's part of the bill discount
//!   `write_sales_return_lines`    a returned line's GST rate and part of the discount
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
}

struct Terms {
    product: u32,
    qty: i128,
    share: BigInt,
    gst_bp: u32,
}

/// The refund for returning `back` from `bill`. `after_discount` is the bill's
/// `gst_after_discount` mark; without it the refund is units × rate and nothing more.
pub fn refund(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, back: &[ReturnLine], mode: TaxMode) -> Refund {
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
            match terms.iter_mut().find(|t| t.product == l.product) {
                Some(t) => {
                    t.qty += l.qty_micro as i128;
                    t.share += share;
                }
                // The GST rate is the product's first line's.
                None => terms.push(Terms { product: l.product, qty: l.qty_micro as i128, share, gst_bp: l.gst_bp }),
            }
        }
    }

    // (what the customer paid for the line, before GST on top; its GST rate)
    let mut nets: Vec<(BigInt, u32)> = Vec::with_capacity(back.len());
    let mut shares = Vec::with_capacity(back.len());
    for l in back {
        let v = value(l);
        let t = terms.iter().find(|t| t.product == l.product);
        // The product's part of the discount per unit sold, times the units returned;
        // never more than the line is worth.
        let share = match t {
            Some(t) if t.qty > 0 && t.share.is_positive() => {
                let part = round_big(&(BigInt::from(l.qty_micro) * &t.share), &(BigInt::from(t.qty) * &paisa));
                (BigInt::from(part) * &paisa).min(v.clone())
            }
            _ => BigInt::zero(),
        };
        shares.push(round_big(&share, &paisa));
        nets.push((v - share, t.map_or(l.gst_bp, |t| t.gst_bp)));
    }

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
    Refund { total, gst: if gst > total { 0 } else { gst }, shares }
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
        let r = refund(&bill(), 10_000, true, &one, TaxMode::Exclusive);
        assert_eq!(r, Refund { total: 26_550, gst: 4_050, shares: vec![2_500] });
        let r = refund(&bill(), 10_000, true, &one, TaxMode::Inclusive);
        assert_eq!(r, Refund { total: 22_500, gst: 3_432, shares: vec![2_500] });
    }

    #[test]
    fn everything_back_is_the_whole_bill() {
        assert_eq!(refund(&bill(), 10_000, true, &bill(), TaxMode::Exclusive).total, 100_350);
        assert_eq!(refund(&bill(), 10_000, true, &bill(), TaxMode::Inclusive).total, 90_000);
    }

    #[test]
    fn an_unmarked_bill_gives_back_units_times_rate() {
        let one = [l(1, 1000, "250", 1800)];
        for mode in [TaxMode::Exclusive, TaxMode::Inclusive, TaxMode::None] {
            let r = refund(&bill(), 10_000, false, &one, mode);
            assert_eq!((r.total, r.shares), (25_000, vec![0]));
        }
    }

    #[test]
    fn a_product_on_two_lines_shares_over_both() {
        let b = [l(1, 1000, "100", 1800), l(1, 3000, "100", 500)];
        let r = refund(&b, 4_000, true, &[l(1, 1000, "100", 0)], TaxMode::Exclusive);
        assert_eq!(r, Refund { total: 10_620, gst: 1_620, shares: vec![1_000] }); // first line's 18%
    }

    #[test]
    fn two_roundings_on_a_price_before_gst() {
        // 0.125 × 41 = 5.125 -> 5.13; 5% of 5.125 = 0.25625 -> 0.26: 5.39 (a bill says 5.38)
        let b = [l(1, 125, "41", 500)];
        assert_eq!(refund(&b, 0, true, &b, TaxMode::Exclusive).total, 539);
    }

    #[test]
    fn nothing_bad_happens_on_empty_input() {
        assert_eq!(refund(&[], 500, true, &[], TaxMode::Inclusive), Refund::default());
        assert_eq!(refund(&[], 500, true, &[l(9, 1000, "10", 0)], TaxMode::None).total, 1_000);
    }

    #[test]
    fn a_quantity_with_more_than_three_decimals_is_not_rounded() {
        // As DEV stored it: 0.3335 sold at 100 + 18%, 0.1235 back -> 12.35 + 2.22.
        // Thousandths would give 0.124 (14.63) or 0.123 (14.51).
        let q = |qty_micro| ReturnLine { qty_micro, ..l(1, 0, "100", 1800) };
        let r = refund(&[q(333_500)], 0, true, &[q(123_500)], TaxMode::Exclusive);
        assert_eq!((r.total, r.gst), (1_457, 222));
        // One millionth is a quantity, worth nothing.
        assert_eq!(refund(&[q(333_500)], 0, true, &[q(1)], TaxMode::None).total, 0);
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
