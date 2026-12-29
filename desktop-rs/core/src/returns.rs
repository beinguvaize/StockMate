//! What a return from a bill gives back, as the server records it. For the browser
//! binding (core-wasm), as a second opinion on the web's `lib/returnRefund.js`.
//!
//! The server's functions this follows (migrations 20270171, 20270188, 20270294 and 20270295):
//!   `sale_order_discount_shares`  each bill line's part of the bill discount
//!   `write_sales_return_lines`    a returned line's GST rate and part of the discount
//!   `sales_return_refund_total`   the refund stored on the return; the last return of a
//!                                 bill closes on what was paid (`sales_return_figures`)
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
}

struct Terms {
    product: u32,
    qty: i128,
    share: BigInt,
    gst_bp: u32,
}

/// What is known of the bill besides its lines.
#[derive(Clone, Debug, Default)]
pub struct Before {
    /// Paid for its goods, in paise, without delivery or service charges.
    pub paid: i64,
    /// What its live returns gave back so far, in paise, and (product, millionths) of them.
    pub returned: i64,
    pub back: Vec<(u32, i64)>,
}

/// More than half a thousandth still sold is still sold.
const LEFT_MICRO: i128 = 500;

/// With `back`, is everything on the bill back?
fn all_back(bill: &[ReturnLine], back: &[ReturnLine], before: &Before) -> bool {
    let of = |product: u32, lines: &[ReturnLine]| lines.iter().filter(|l| l.product == product).map(|l| l.qty_micro as i128).sum::<i128>();
    !bill.is_empty()
        && !back.is_empty()
        && bill.iter().all(|l| {
            let gone: i128 = before.back.iter().filter(|b| b.0 == l.product).map(|b| b.1 as i128).sum();
            of(l.product, bill) <= LEFT_MICRO + of(l.product, back) + gone
        })
}

/// The refund for returning `back` from `bill`, when nothing is known of what was paid.
pub fn refund(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, back: &[ReturnLine], mode: TaxMode) -> Refund {
    refund_after(bill, bill_discount, after_discount, back, mode, None)
}

/// The refund for returning `back` from `bill`. `after_discount` is the bill's
/// `gst_after_discount` mark; without it the refund is units × rate, less their part by
/// value of the discount if the bill has no GST. With `before`, the return that brings back
/// the last of the bill closes on what is left of what was paid, if that is within a rupee of
/// its own figure: a rounding, and not a wrong price.
pub fn refund_after(bill: &[ReturnLine], bill_discount: i64, after_discount: bool, back: &[ReturnLine], mode: TaxMode, before: Option<&Before>) -> Refund {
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
    let sold: BigInt = bill.iter().map(value).sum();
    let goods = if !after_discount && mode == TaxMode::None && bill_discount > 0 && sold.is_positive() {
        // (net × (sold - discount)) / sold
        let paid = &sold - (BigInt::from(bill_discount) * &paisa).min(sold.clone());
        round_big(&(&net * paid), &(&sold * &paisa))
    } else {
        round_big(&net, &paisa)
    };
    let own = if after_discount && mode == TaxMode::Exclusive { goods + gst } else { goods };
    let total = match before {
        Some(b) if all_back(bill, back, b) => Some((b.paid - b.returned).max(0)).filter(|rest| (own - rest).abs() <= 100).unwrap_or(own),
        _ => own,
    };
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
        for mode in [TaxMode::Exclusive, TaxMode::Inclusive] {
            let r = refund(&bill(), 10_000, false, &one, mode);
            assert_eq!((r.total, r.shares), (25_000, vec![0]));
        }
    }

    /// 20270294: 1,000 of goods, 100 off, 900 paid.
    #[test]
    fn without_gst_the_bills_discount_goes_by_value() {
        let back = |b: &[ReturnLine], d, l: &[ReturnLine]| refund(b, d, false, l, TaxMode::None);
        assert_eq!(back(&bill(), 10_000, &[l(1, 1000, "250", 0)]), Refund { total: 22_500, gst: 0, shares: vec![0] });
        assert_eq!(back(&bill(), 10_000, &bill()).total, 90_000);
        // rounded once, at the end: 1/3 of 10.00 off 30.00, for one and for two of them
        let b = [l(1, 1000, "10", 0), l(2, 2000, "10", 0)];
        assert_eq!((back(&b, 1_000, &b[..1]).total, back(&b, 1_000, &[l(1, 1000, "10", 0), l(2, 1000, "10", 0)]).total), (667, 1_333));
        // more off than the goods are worth: they were free
        assert_eq!(back(&b, 9_999, &b).total, 0);
        // nothing off, nothing on the bill, nothing back: units x rate
        assert_eq!((back(&b, 0, &b[..1]).total, back(&[], 500, &b[..1]).total, back(&b, 500, &[]).total), (1_000, 1_000, 0));
        // a bill with the mark has its shares per line, also without GST
        assert_eq!(refund(&b, 1_000, true, &b[..1], TaxMode::None).shares, vec![333]);
    }

    /// 20270295: 0.25 kg at 45.50 with 5% on top was 11.94; half of it is 5.69 + 0.28 a time.
    #[test]
    fn the_last_return_closes_on_what_was_paid() {
        let b = [l(1, 250, "45.50", 500)];
        let half = [l(1, 125, "45.50", 500)];
        let ask = |paid, returned, back: &[(u32, i64)]| {
            refund_after(&b, 0, true, &half, TaxMode::Exclusive, Some(&Before { paid, returned, back: back.to_vec() }))
        };
        assert_eq!(ask(1_194, 0, &[]).total, 597, "half is still there");
        assert_eq!(ask(1_194, 597, &[(1, 125_000)]), Refund { total: 597, gst: 28, shares: vec![0] });
        assert_eq!((ask(1_195, 597, &[(1, 125_000)]).total, ask(1_193, 597, &[(1, 125_000)]).total), (598, 596));
        // up to a rupee is a rounding; more is a wrong price and stays
        assert_eq!((ask(1_294, 597, &[(1, 125_000)]).total, ask(1_295, 597, &[(1, 125_000)]).total), (697, 597));
        assert_eq!((ask(1_094, 597, &[(1, 125_000)]).total, ask(1_093, 597, &[(1, 125_000)]).total), (497, 597));
        // half a gram that is still there is nothing
        assert_eq!((ask(1_195, 597, &[(1, 124_500)]).total, ask(1_195, 597, &[(1, 124_499)]).total), (598, 597));
        // another product went back before: this one is not all back
        assert_eq!(ask(1_195, 597, &[(2, 125_000)]).total, 597);
        // more went back than was paid: nothing is left, and the GST is not above the refund
        let penny = [l(1, 1000, "0.50", 1800)];
        let r = refund_after(&penny, 0, true, &penny, TaxMode::Exclusive, Some(&Before { paid: 59, returned: 70, back: vec![] }));
        assert_eq!((r.total, r.gst), (0, 0));
        // nothing comes back, or the bill has no lines: nothing closes
        let none = Some(Before { paid: 50, returned: 0, back: vec![] });
        assert_eq!(refund_after(&b, 0, true, &[], TaxMode::Exclusive, none.as_ref()).total, 0);
        assert_eq!(refund_after(&[], 0, false, &[l(1, 1000, "1", 0)], TaxMode::None, none.as_ref()).total, 100);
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
