//! The totals of a quotation, proforma or delivery challan. For the browser binding
//! (core-wasm), as a second opinion on the web's `lib/documentTotals.js`.
//!
//! The server has NO rule for these: an estimate is stored with the figures the web sends.
//! So this follows the web's own rule (`documentGst` + `documentFinalTotal`), on exact
//! numbers instead of binary ones:
//!
//! - a price divided out of a pack comes as the pack's price and its size (926.50 per 3),
//!   never as the digits left after dividing, which fall a hair short of the sum;
//! - each line can have a discount in percent; GST is worked out after it;
//! - nothing is rounded per line; every figure is rounded once, from the exact sum;
//! - CGST and SGST are each half of the exact GST, rounded on their own, so on an odd
//!   paisa the two add up to one paisa more than the GST (the POS bill splits otherwise);
//! - the line total is rounded to the rupee (`grand`, with `round_off` the difference);
//! - extra charges go on and the bill discount comes off AFTER that, untaxed (`total`).

use crate::bill::TaxMode;
use crate::wide::{pow10, round_big, Dec};
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::{Signed, Zero};

#[derive(Clone, Debug)]
pub struct EstimateLine {
    /// Thousandths.
    pub qty_milli: i64,
    pub price: Dec,
    /// The price is for this many (at least 1).
    pub price_per: u32,
    /// 0 to 100.
    pub discount_pct: Dec,
    pub gst_bp: u32,
}

/// Paise. `grand` is whole rupees; `total` is what the document asks for.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EstimateTotals {
    pub subtotal: i64,
    pub discount: i64,
    pub taxable: i64,
    pub gst: i64,
    pub half: i64,
    pub grand: i64,
    pub round_off: i64,
    pub total: i64,
}

pub fn estimate_totals(lines: &[EstimateLine], charges: &Dec, bill_discount: &Dec, mode: TaxMode) -> EstimateTotals {
    let dp = lines.iter().map(|l| l.price.dp).max().unwrap_or(0);
    let pd = lines.iter().map(|l| l.discount_pct.dp).max().unwrap_or(0) + 2; // percent as a fraction
    let whole = pow10(pd);
    let bp = |l: &EstimateLine| if mode == TaxMode::None { 0 } else { l.gst_bp as i64 };

    // Everything over one denominator: `den` (GST × pack sizes) × 10^(3 + dp + pd) (qty × price × percent).
    let packs = lines.iter().fold(BigInt::from(1), |a, l| a.lcm(&BigInt::from(l.price_per.max(1))));
    let gst_den = match mode {
        TaxMode::None => BigInt::from(1),
        TaxMode::Exclusive => BigInt::from(10_000),
        TaxMode::Inclusive => lines.iter().fold(BigInt::from(1), |a, l| a.lcm(&BigInt::from(10_000 + bp(l)))),
    };
    let den = &gst_den * &packs;
    let rupee = pow10(3 + dp + pd) * &den;
    let paisa = &rupee / 100;

    let (mut sub, mut disc, mut gst) = (BigInt::zero(), BigInt::zero(), BigInt::zero());
    for l in lines {
        let goods = BigInt::from(l.qty_milli) * l.price.at(dp) * (&packs / l.price_per.max(1));
        let off = &goods * l.discount_pct.at(pd - 2);
        let goods = goods * &whole;
        let inside = if mode == TaxMode::Inclusive { bp(l) } else { 0 };
        gst += (&goods - &off) * bp(l) * (&gst_den / BigInt::from(if mode == TaxMode::None { 1 } else { 10_000 + inside }));
        sub += goods * &gst_den;
        disc += off * &gst_den;
    }
    let net = &sub - &disc;
    let (taxable, raw) = if mode == TaxMode::Inclusive { (&net - &gst, net) } else { (net.clone(), &net + &gst) };
    let grand = BigInt::from(round_big(&raw, &rupee));

    // Charges and discount can have more decimals than the lines.
    let e = charges.dp.max(bill_discount.dp).max(2);
    let total = &grand * pow10(e) + charges.at(e) - bill_discount.at(e);
    EstimateTotals {
        subtotal: round_big(&sub, &paisa),
        discount: round_big(&disc, &paisa),
        taxable: round_big(&taxable, &paisa),
        gst: round_big(&gst, &paisa),
        half: round_big(&gst, &(&paisa * 2)),
        round_off: round_big(&(&grand * &rupee - raw), &paisa),
        grand: round_big(&(grand * 100), &BigInt::from(1)),
        total: if total.is_negative() { 0 } else { round_big(&total, &pow10(e - 2)) },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn d(s: &str) -> Dec {
        Dec::parse(s, 11).unwrap()
    }
    fn l(qty_milli: i64, price: &str, pct: &str, gst_bp: u32) -> EstimateLine {
        EstimateLine { qty_milli, price: d(price), price_per: 1, discount_pct: d(pct), gst_bp }
    }
    fn t(lines: &[EstimateLine], charges: &str, off: &str, mode: TaxMode) -> [i64; 8] {
        let r = estimate_totals(lines, &d(charges), &d(off), mode);
        [r.subtotal, r.discount, r.taxable, r.gst, r.half, r.grand, r.round_off, r.total]
    }

    #[test]
    fn a_price_out_of_a_pack() {
        // 30 of 8909 per 6 and 3 of 926.50 per 3: 44,545 + 926.50 = 45,471.50, up to 45,472
        let pack = |qty_milli, price: &str, price_per| EstimateLine { price_per, ..l(qty_milli, price, "0", 0) };
        let lines = [pack(30_000, "8909", 6), pack(3_000, "926.50", 3)];
        assert_eq!(t(&lines, "0", "0", TaxMode::Inclusive), [4_547_150, 0, 4_547_150, 0, 0, 4_547_200, 50, 4_547_200]);
        // the digits alone are a hair short
        let digits = [l(30_000, "1484.8333333333333", "0", 0), l(3_000, "308.8333333333333", "0", 0)];
        assert_eq!(t(&digits, "0", "0", TaxMode::Inclusive)[5], 4_547_100);
        // 1 of 100 per 3 less 10%, 18% GST: 33.33, 3.33 off, 30 + 5.40; and with the GST in it
        let one = [EstimateLine { price_per: 3, ..l(1_000, "100", "10", 1800) }];
        assert_eq!(t(&one, "0", "0", TaxMode::Exclusive), [3_333, 333, 3_000, 540, 270, 3_500, -40, 3_500]);
        assert_eq!(t(&one, "0", "0", TaxMode::Inclusive)[2..5], [2_542, 458, 229]);
        assert_eq!(t(&one, "0", "0", TaxMode::None)[2..6], [3_000, 0, 0, 3_000]);
    }

    #[test]
    fn worked_by_hand() {
        // 2 × 99.99 less 10% = 179.982; GST 18% 32.39676; 212.37876 -> 212
        let one = [l(2000, "99.99", "10", 1800)];
        assert_eq!(t(&one, "0", "0", TaxMode::Exclusive), [19998, 2000, 17998, 3240, 1620, 21200, -38, 21200]);
        // INCLUSIVE: 179.982 holds 27.4549..; NONE: no GST
        assert_eq!(t(&one, "0", "0", TaxMode::Inclusive), [19998, 2000, 15253, 2745, 1373, 18000, 2, 18000]);
        assert_eq!(t(&one, "0", "0", TaxMode::None), [19998, 2000, 17998, 0, 0, 18000, 2, 18000]);
        // charges on, discount off, after the rupee rounding, to the paisa
        assert_eq!(t(&one, "50.25", "10.5", TaxMode::Exclusive)[7], 25175);
        assert_eq!(t(&one, "0", "5000", TaxMode::Exclusive)[7], 0);
    }

    #[test]
    fn half_a_rupee_goes_up() {
        assert_eq!(t(&[l(1000, "10.5", "0", 0)], "0", "0", TaxMode::Exclusive)[5..], [1100, 50, 1100]);
        assert_eq!(t(&[l(1000, "10.4999", "0", 0)], "0", "0", TaxMode::Exclusive)[5..], [1000, -50, 1000]);
    }

    #[test]
    fn two_rates_inclusive_and_nothing_at_all() {
        // 105 at 5% holds 5; 118 at 18% holds 18
        assert_eq!(t(&[l(1000, "105", "0", 500), l(1000, "118", "0", 1800)], "0", "0", TaxMode::Inclusive), [22300, 0, 20000, 2300, 1150, 22300, 0, 22300]);
        assert_eq!(t(&[], "0", "0", TaxMode::Exclusive), [0; 8]);
        assert_eq!(t(&[l(1000, "50", "100", 1800)], "0", "0", TaxMode::Exclusive), [5000, 5000, 0, 0, 0, 0, 0, 0]);
    }
}
