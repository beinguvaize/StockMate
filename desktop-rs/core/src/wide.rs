//! The server's bill rule ([`crate::bill::server_rule`]) for bills the till never has but
//! the web does. Used only by the browser binding (core-wasm), as a second opinion.
//!
//! What it adds to `server_rule`, nothing else:
//!
//! 1. **Prices with any number of decimals** (up to [`MAX_DP`]). A packet price is divided
//!    by the packet size on the web (₹100 a packet of 3 is 33.333333333333336 a piece) and
//!    the server stores that number exactly as sent (`sale_items.rate` is plain `numeric`).
//!    The rule is unchanged; it only works in a unit fine enough for every price on the
//!    bill: 10^-(3 + d) rupee, where d is the most decimals any price has (at least 4,
//!    which is `server_rule`'s own unit, 10^-7 rupee).
//! 2. **A delivery fee and a service charge**, which the server has no fields for (it
//!    stores only the total the device sends). They follow the web POS
//!    (`pages/sales/lib/posTotals.js`): the fee is an exact amount, the service charge is
//!    `subtotal × rate` on the exact subtotal before the bill discount; neither is taxed;
//!    both are added to the total BEFORE it is rounded (the total is still rounded once).
//!    NONE shops: the discount may take the charges too (capped at items + charges, as the
//!    web caps it). With no charges every figure is `server_rule`'s.
//! 3. **GST per rate**: per GST rate on the bill, `gst = ROUND(Σ exact GST at that rate, 2)`
//!    and `taxable = ROUND(Σ net at that rate, 2)` (EXCLUSIVE) or
//!    `ROUND(Σ net − Σ GST at that rate, 2)` (INCLUSIVE), each rounded once. No server
//!    function prints this split (GSTR-1 takes taxable as total minus GST); it is the
//!    exact-decimal version of the invoice's rate summary, for comparison only.
//!
//! Exact big integers throughout, so nothing can overflow; results are i64 paise.
//! With 4-decimal prices and no charges this gives exactly `server_rule`'s figures
//! (tested below on thousands of generated bills, line discounts included).

use crate::bill::{server_rule, RuleLine, TaxMode};
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::{Signed, ToPrimitive, Zero};

/// Most decimals a price or fee may have. A JavaScript number's shortest text has at most
/// 17 significant digits, so any price of ₹0.10 or more fits.
pub const MAX_DP: u32 = 18;

/// An exact non-negative decimal: `mant / 10^dp`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Dec {
    pub mant: BigInt,
    pub dp: u32,
}

impl Dec {
    pub fn zero() -> Dec {
        Dec { mant: BigInt::zero(), dp: 0 }
    }

    /// Plain decimal text only, as Postgres takes it into `sale_items.rate`
    /// (`^[0-9]+(\.[0-9]+)?$`): no sign, no exponent, no spaces, at most [`MAX_DP`]
    /// decimals and `max_int_digits` digits before the point.
    pub fn parse(s: &str, max_int_digits: usize) -> Option<Dec> {
        let (int, frac) = match s.split_once('.') {
            Some((i, f)) => (i, Some(f)),
            None => (s, None),
        };
        if int.is_empty() || !int.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let frac = frac.unwrap_or("");
        if s.contains('.') && frac.is_empty() {
            return None;
        }
        if !frac.bytes().all(|b| b.is_ascii_digit()) || frac.len() > MAX_DP as usize {
            return None;
        }
        if int.trim_start_matches('0').len() > max_int_digits {
            return None;
        }
        let mant: BigInt = format!("{int}{frac}").parse().ok()?;
        Some(Dec { mant, dp: frac.len() as u32 })
    }

    /// From `server_rule`'s unit: a price in 10^-4 rupee.
    pub fn from_e4(price_e4: i64) -> Dec {
        Dec { mant: BigInt::from(price_e4), dp: 4 }
    }

    /// This amount in units of 10^-e rupee (e >= dp).
    pub(crate) fn at(&self, e: u32) -> BigInt {
        &self.mant * pow10(e - self.dp)
    }

    /// Whether this price of `per` pieces is under 10^digits for one.
    pub fn under(&self, digits: u32, per: u32) -> bool {
        self.mant < pow10(digits + self.dp) * per
    }

    /// Rounded half away from zero to 4 decimals, in 10^-4 rupee (for `rate_e4` only).
    pub fn rounded_e4(&self) -> i64 {
        if self.dp <= 4 {
            return to_i64(&self.at(4));
        }
        round_big(&self.mant, &pow10(self.dp - 4))
    }
}

/// One line. `line_discount` (paise) works as in `server_rule` (rate ROUND(p − ld/q, 4))
/// and is only taken with a price of at most 4 decimals.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WideLine {
    pub qty_milli: i64,
    pub price: Dec,
    pub line_discount: i64,
    pub gst_bp: u32,
}

/// Charges outside the goods (none on a saved bill: the server has no field for them).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Charges {
    /// Delivery fee, exact rupees.
    pub delivery_fee: Dec,
    /// Service charge in basis points of the subtotal before discount (10% = 1000).
    pub service_charge_bp: u32,
}

impl Default for Charges {
    fn default() -> Self {
        Charges { delivery_fee: Dec::zero(), service_charge_bp: 0 }
    }
}

/// GST at one rate: what that rate's lines come to after their discount shares.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RateTotals {
    pub gst_bp: u32,
    pub taxable: i64,
    pub gst: i64,
}

/// Every figure in paise.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WideTotals {
    /// Rate on the bill per line, 10^-4 rupee (a longer price is shown rounded to 4).
    pub rate_e4: Vec<i64>,
    pub subtotal: i64,
    pub discount: i64,
    pub shares: Vec<i64>,
    pub taxable: i64,
    pub gst: i64,
    pub delivery: i64,
    pub service: i64,
    pub total: i64,
    /// One entry per GST rate on the bill, lowest rate first (empty for NONE).
    pub by_rate: Vec<RateTotals>,
}

pub(crate) fn pow10(n: u32) -> BigInt {
    num_traits::pow(BigInt::from(10), n as usize)
}

fn to_i64(n: &BigInt) -> i64 {
    n.to_i64().unwrap_or(if n.is_negative() { i64::MIN } else { i64::MAX })
}

/// `n / d` half away from zero (`d` > 0): the one rounding rule, as `money::round_div`.
pub(crate) fn round_big(n: &BigInt, d: &BigInt) -> i64 {
    let (q, r) = n.div_rem(d); // truncating, like i128 `/` and `%`
    let q = if r.abs() * 2 >= *d {
        if n.is_negative() {
            q - 1
        } else {
            q + 1
        }
    } else {
        q
    };
    to_i64(&q)
}

/// The rule. See the module notes.
pub fn wide_rule(lines: &[WideLine], bill_discount: i64, mode: TaxMode, charges: &Charges) -> WideTotals {
    let n = lines.len();
    // Line discounts take the server's 4-decimal rate step first, exactly as server_rule.
    let rates: Vec<Dec> = lines
        .iter()
        .map(|l| {
            if l.line_discount == 0 {
                l.price.clone()
            } else {
                let r = server_rule(&[RuleLine { qty_milli: l.qty_milli, price_e4: l.price.rounded_e4(), line_discount: l.line_discount, gst_bp: 0 }], 0, TaxMode::None);
                Dec::from_e4(r.rate_e4[0])
            }
        })
        .collect();
    let dp = rates.iter().map(|r| r.dp).chain([4, charges.delivery_fee.dp.saturating_sub(3)]).max().unwrap_or(4);
    let e = dp + 3; // a value is qty (3 decimals) × rate (dp decimals)
    let paisa = pow10(e - 2);
    let ten4 = BigInt::from(10_000);

    let value: Vec<BigInt> = lines.iter().zip(&rates).map(|(l, r)| BigInt::from(l.qty_milli.max(1)) * r.at(dp)).collect();
    let sub: BigInt = value.iter().sum();
    let fee = charges.delivery_fee.at(e);
    let svc4 = &sub * BigInt::from(charges.service_charge_bp); // service charge × 10^4
    let charges4 = &fee * &ten4 + &svc4; // both charges × 10^4

    let mut out = WideTotals {
        rate_e4: rates.iter().map(Dec::rounded_e4).collect(),
        shares: vec![0; n],
        subtotal: round_big(&sub, &paisa),
        delivery: round_big(&fee, &paisa),
        service: round_big(&svc4, &(&paisa * &ten4)),
        ..Default::default()
    };
    let disc = BigInt::from(bill_discount.max(0)) * &paisa;

    if mode == TaxMode::None {
        // d := LEAST(GREATEST(ROUND(disc, 2), 0), v_sub [+ charges]); total := ROUND(v_sub [+ charges] - d, 2)
        let cap4 = &sub * &ten4 + &charges4;
        let d4 = (&disc * &ten4).min(cap4.clone());
        let p4 = &paisa * &ten4;
        out.discount = round_big(&d4, &p4);
        out.total = round_big(&(&cap4 - &d4), &p4);
        out.taxable = round_big(&(&sub * &ten4 - &d4), &p4);
        out.gst = 0;
        return out;
    }

    // d := LEAST(..., ROUND(v_sub, 2)); IF d <= 0 OR v_sub <= 0 THEN d := 0;  (whole paise)
    let mut d = BigInt::from(bill_discount.max(0)).min(BigInt::from(out.subtotal));
    if d <= BigInt::zero() || sub <= BigInt::zero() {
        d = BigInt::zero();
    }
    out.discount = to_i64(&d);
    // Shares: ROUND(d × v[i] / v_sub, 2), the last line takes the rest.
    if n > 0 && out.discount != 0 {
        let mut given = 0i64;
        for (i, v) in value.iter().enumerate() {
            out.shares[i] = if i + 1 == n { out.discount - given } else { round_big(&(&d * v), &sub) };
            given += if i + 1 == n { 0 } else { out.shares[i] };
        }
    }
    let net: Vec<BigInt> = value.iter().zip(&out.shares).map(|(v, s)| v - BigInt::from(*s) * &paisa).collect();
    let after = &sub - &d * &paisa;

    // Per rate, lowest first: Σ net at that rate.
    let mut groups: Vec<(u32, BigInt)> = Vec::new();
    for (l, x) in lines.iter().zip(&net) {
        match groups.iter_mut().find(|g| g.0 == l.gst_bp) {
            Some(g) => g.1 += x,
            None => groups.push((l.gst_bp, x.clone())),
        }
    }
    groups.sort_by_key(|g| g.0);

    match mode {
        TaxMode::Exclusive => {
            let tn: BigInt = groups.iter().map(|(bp, x)| x * BigInt::from(*bp)).sum();
            let p4 = &paisa * &ten4;
            out.gst = round_big(&tn, &p4);
            out.total = round_big(&(&after * &ten4 + &tn + &charges4), &p4);
            out.taxable = round_big(&after, &paisa);
            out.by_rate = groups
                .iter()
                .map(|(bp, x)| RateTotals { gst_bp: *bp, taxable: round_big(x, &paisa), gst: round_big(&(x * BigInt::from(*bp)), &p4) })
                .collect();
        }
        _ => {
            // net - net / (1 + bp/10^4) = net × bp / (10^4 + bp), summed over the lcm.
            let den = groups.iter().filter(|g| g.0 > 0).fold(BigInt::from(1), |acc, g| acc.lcm(&BigInt::from(10_000 + g.0 as i64)));
            let mut num = BigInt::zero();
            for (bp, x) in groups.iter().filter(|g| g.0 > 0) {
                num += x * BigInt::from(*bp) * (&den / BigInt::from(10_000 + *bp as i64));
            }
            let scale = &den * &paisa;
            out.gst = round_big(&num, &scale);
            out.total = round_big(&(&after * &ten4 + &charges4), &(&paisa * &ten4));
            out.taxable = round_big(&(&after * &den - &num), &scale);
            out.by_rate = groups
                .iter()
                .map(|(bp, x)| {
                    let d = BigInt::from(10_000 + *bp as i64) * &paisa;
                    let g = x * BigInt::from(*bp);
                    RateTotals { gst_bp: *bp, taxable: round_big(&(x * &ten4), &d), gst: round_big(&g, &d) }
                })
                .collect();
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wl(qty_milli: i64, price: &str, gst_bp: u32) -> WideLine {
        WideLine { qty_milli, price: Dec::parse(price, 13).unwrap(), line_discount: 0, gst_bp }
    }
    fn none() -> Charges {
        Charges::default()
    }

    #[test]
    fn parses_plain_decimals_only() {
        assert_eq!(Dec::parse("33.333333333333336", 13), Some(Dec { mant: BigInt::from(33_333_333_333_333_336i64), dp: 15 }));
        assert_eq!(Dec::parse("0", 13).unwrap().dp, 0);
        assert_eq!(Dec::parse("007.50", 13).unwrap(), Dec { mant: BigInt::from(750), dp: 2 });
        for bad in ["", ".", "1.", ".5", "-1", "+1", "1e5", "1.2.3", " 1", "1,000", "0.1234567890123456789", "12345678901234"] {
            assert_eq!(Dec::parse(bad, 13), None, "{bad}");
        }
        assert_eq!(Dec::parse("0.123456789012345678", 13).unwrap().dp, 18);
    }

    #[test]
    fn a_packet_price_is_taken_exactly() {
        // ₹100 a packet of 3: 3 × 33.333333333333336 = 100.000000000000008 -> ₹100.00;
        // at 5% EXCLUSIVE, GST 5.0000000000000004 -> ₹5.00, total ₹105.00
        let r = wide_rule(&[wl(3000, "33.333333333333336", 500)], 0, TaxMode::Exclusive, &none());
        assert_eq!((r.subtotal, r.gst, r.total, r.rate_e4[0]), (10_000, 500, 10_500, 333_333));
        // 1 piece: 33.333333333333336 -> 33.33 and GST 1.6666666666666668 -> 1.67, total 35.00
        let r = wide_rule(&[wl(1000, "33.333333333333336", 500)], 0, TaxMode::Exclusive, &none());
        assert_eq!((r.subtotal, r.gst, r.total), (3_333, 167, 3_500));
    }

    #[test]
    fn charges_are_added_before_the_total_is_rounded() {
        // EXCLUSIVE ₹0.99 at 5% = 1.0395, + fee 0.005 + 10% service on 0.99 (0.099)
        // = 1.1435 -> 1.14; delivery shows 0.01, service 0.10
        let ch = Charges { delivery_fee: Dec::parse("0.005", 13).unwrap(), service_charge_bp: 1000 };
        let r = wide_rule(&[wl(1000, "0.99", 500)], 0, TaxMode::Exclusive, &ch);
        assert_eq!((r.total, r.delivery, r.service, r.gst, r.taxable), (114, 1, 10, 5, 99));
        // INCLUSIVE ₹100 + ₹40 fee + 5% service (5.00) - ₹10 off = 135.00
        let ch = Charges { delivery_fee: Dec::parse("40", 13).unwrap(), service_charge_bp: 500 };
        let r = wide_rule(&[wl(1000, "100", 1800)], 1_000, TaxMode::Inclusive, &ch);
        assert_eq!((r.total, r.discount, r.delivery, r.service), (13_500, 1_000, 4_000, 500));
        // NONE: the discount may take the charges too, never more
        let ch = Charges { delivery_fee: Dec::parse("20", 13).unwrap(), service_charge_bp: 0 };
        let r = wide_rule(&[wl(1000, "100", 0)], 11_000, TaxMode::None, &ch);
        assert_eq!((r.total, r.discount), (1_000, 11_000));
        let r = wide_rule(&[wl(1000, "100", 0)], 99_999, TaxMode::None, &ch);
        assert_eq!((r.total, r.discount), (0, 12_000));
    }

    #[test]
    fn gst_per_rate() {
        // contract example: ₹100 at 18% + ₹50 at 5%, ₹10 off: shares 6.67 / 3.33
        let r = wide_rule(&[wl(1000, "100", 1800), wl(1000, "50", 500)], 1_000, TaxMode::Exclusive, &none());
        assert_eq!(r.by_rate, vec![RateTotals { gst_bp: 500, taxable: 4_667, gst: 233 }, RateTotals { gst_bp: 1800, taxable: 9_333, gst: 1_680 }]);
        assert_eq!((r.gst, r.total), (1_913, 15_913));
        // INCLUSIVE ₹118 at 18%: taxable 100, GST 18; plus a 0% line
        let r = wide_rule(&[wl(1000, "118", 1800), wl(2000, "5", 0)], 0, TaxMode::Inclusive, &none());
        assert_eq!(r.by_rate, vec![RateTotals { gst_bp: 0, taxable: 1_000, gst: 0 }, RateTotals { gst_bp: 1800, taxable: 10_000, gst: 1_800 }]);
        assert!(wide_rule(&[wl(1000, "118", 1800)], 0, TaxMode::None, &none()).by_rate.is_empty());
    }

    // Seeded generator (xorshift): the same bills every run.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn int(&mut self, lo: i64, hi: i64) -> i64 {
            lo + (self.next() % (hi - lo + 1) as u64) as i64
        }
    }

    /// With 4-decimal prices and no charges, every figure is server_rule's.
    #[test]
    fn same_as_server_rule_on_its_own_bills() {
        let mut r = Rng(0x2026_1213);
        let modes = [TaxMode::Inclusive, TaxMode::Exclusive, TaxMode::None];
        let rates = [0u32, 500, 1200, 1800, 2800, 25, 300];
        for k in 0..20_000 {
            let n = r.int(1, 8) as usize;
            let lines: Vec<RuleLine> = (0..n)
                .map(|_| {
                    let qty_milli = if r.int(0, 2) == 0 { r.int(1, 9_999) } else { r.int(1, 24) * 1000 };
                    let price_e4 = match r.int(0, 3) {
                        0 => r.int(0, 999_999),
                        1 => r.int(1, 99_999) * 10,
                        _ => r.int(1, 99_999) * 100,
                    };
                    let ld = if r.int(0, 9) == 0 { r.int(0, (qty_milli as i128 * price_e4 as i128 / 100_000) as i64) } else { 0 };
                    RuleLine { qty_milli, price_e4, line_discount: ld, gst_bp: rates[r.int(0, 6) as usize] }
                })
                .collect();
            let disc = match r.int(0, 3) {
                0 => 0,
                1 => r.int(1, 99),
                2 => r.int(1, 2_000_000),
                _ => r.int(1, 50_000),
            };
            let mode = modes[k % 3];
            let a = server_rule(&lines, disc, mode);
            let wide: Vec<WideLine> = lines.iter().map(|l| WideLine { qty_milli: l.qty_milli, price: Dec::from_e4(l.price_e4), line_discount: l.line_discount, gst_bp: l.gst_bp }).collect();
            let b = wide_rule(&wide, disc, mode, &none());
            let a_disc = crate::money::round_div(a.discount_exact, crate::bill::PAISA);
            assert_eq!(
                (a.subtotal, a_disc, a.taxable, a.gst, a.total, &a.shares, &a.rate_e4),
                (b.subtotal, b.discount, b.taxable, b.gst, b.total, &b.shares, &b.rate_e4),
                "bill {k}: {lines:?} disc {disc} {mode:?}"
            );
            assert_eq!((b.delivery, b.service), (0, 0));
            if mode != TaxMode::None {
                // the per-rate GST adds up to within a paisa per rate of the bill's GST
                let s: i64 = b.by_rate.iter().map(|x| x.gst).sum();
                assert!((s - b.gst).abs() <= b.by_rate.len() as i64, "bill {k}");
            }
        }
    }
}
