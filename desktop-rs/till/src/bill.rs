//! The bill being rung up, and its totals. Pure data + arithmetic, no UI, no storage.
//!
//! The shop's tax mode (from the server's `till_status.shop.tax_mode`) decides what a
//! line's price means; each bill keeps the mode it was rung up in.
//!
//! ONE rule for every mode: the server's. [`server_rule`] is `public.till_bill_totals`
//! (supabase/migrations/20270184_till_sales.sql; contract section 5) done step by step
//! in exact integers, so the figures on screen, on the saved bill and in `client_total`
//! are the figures the server books:
//!
//! 1. Per line: `rate = unit_price`, or with a line discount
//!    `ROUND(unit_price − line_discount / qty, 4)`; `value = qty × rate`, EXACT (a loose
//!    line keeps its fraction of a paisa). `subtotal = Σ value`, exact.
//! 2. Bill discount: EXCLUSIVE / INCLUSIVE `d = min(max(disc, 0), ROUND(subtotal, 2))`
//!    (0 if either is 0), shared over the lines by value: each share
//!    `ROUND(d × value / subtotal, 2)`, the LAST line takes `d − Σ other shares`.
//!    NONE: `d = min(max(disc, 0), subtotal)` (exact), no shares.
//! 3. GST per line on `net = value − share`: EXCLUSIVE `net × gst%`, INCLUSIVE
//!    `net − net / (1 + gst%)`; summed EXACTLY, never rounded per line.
//! 4. Rounded once each, half away from zero at the paisa:
//!    `gst = ROUND(Σ GST, 2)`;
//!    EXCLUSIVE `total = ROUND(subtotal − d + Σ GST, 2)`, `taxable = ROUND(subtotal − d, 2)`;
//!    INCLUSIVE `total = ROUND(subtotal − d, 2)`, `taxable = ROUND(subtotal − d − Σ GST, 2)`;
//!    NONE `total = taxable = ROUND(subtotal − d, 2)`, `gst = 0`.
//! 5. The GST is shown as two halves (CGST, SGST), the first taking the odd paisa (the
//!    server's function does not split it; this is the web bill's split).
//!
//! Because taxable and GST are each rounded on their own, `taxable + gst` can differ
//! from `total` by one paisa (a loose line's fraction of a paisa, or a GST of exactly
//! half a paisa). The till shows the server's three figures as they are.

use crate::money::{halves, round_div};
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::{Signed, ToPrimitive, Zero};


/// What a line's price means (the shop's setting on the server).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum TaxMode {
    /// Price includes GST (the till's rule before a shop is linked).
    #[default]
    Inclusive,
    /// GST is added on top of the price.
    Exclusive,
    /// No GST on the bill.
    None,
}

impl TaxMode {
    pub fn parse(s: &str) -> TaxMode {
        match s.trim().to_ascii_uppercase().as_str() {
            "EXCLUSIVE" => TaxMode::Exclusive,
            "NONE" => TaxMode::None,
            _ => TaxMode::Inclusive,
        }
    }
    pub fn code(self) -> &'static str {
        match self {
            TaxMode::Inclusive => "INCLUSIVE",
            TaxMode::Exclusive => "EXCLUSIVE",
            TaxMode::None => "NONE",
        }
    }
}

/// Quantities are integer thousandths ("milli-units"): 1 packet = 1000, 0.5 kg = 500,
/// 1.250 kg = 1250. No floats.
pub const MILLI: i64 = 1000;

/// Parses a typed quantity. Whole-unit items take whole numbers only; loose (weighed)
/// items take up to 3 decimals. Returns thousandths, or None if it is not a quantity
/// this item can have (including zero).
pub fn parse_qty(s: &str, loose: bool) -> Option<i64> {
    let s = s.trim();
    let (w, f) = match s.split_once('.') {
        Some((w, f)) => (w, f),
        None => (s, ""),
    };
    if s.is_empty() || f.len() > 3 || w.len() > 6 || !w.chars().all(|c| c.is_ascii_digit()) || !f.chars().all(|c| c.is_ascii_digit()) || (w.is_empty() && f.is_empty()) {
        return None;
    }
    let whole: i64 = if w.is_empty() { 0 } else { w.parse().ok()? };
    let mut frac: i64 = if f.is_empty() { 0 } else { f.parse().ok()? };
    for _ in f.len()..3 {
        frac *= 10;
    }
    let q = whole * MILLI + frac;
    if q <= 0 || (!loose && q % MILLI != 0) {
        return None;
    }
    Some(q)
}

/// True if `typed` can still grow into a quantity for this item (to refuse a key press).
pub fn accepts_qty_typing(typed: &str, loose: bool) -> bool {
    let (w, f) = match typed.split_once('.') {
        Some((w, f)) => (w, Some(f)),
        None => (typed, None),
    };
    if !w.chars().all(|c| c.is_ascii_digit()) || w.len() > 6 {
        return false;
    }
    match f {
        None => true,
        Some(f) => loose && f.len() <= 3 && f.chars().all(|c| c.is_ascii_digit()),
    }
}

/// Refund for returning `now` more of a line whose sold quantity is `sold` and whose
/// net amount (after its share of the bill discount) is `net`, when `before` was
/// already returned. Worked out on the running total, so any number of part returns
/// adds up to exactly `net` once everything is back.
pub fn refund_share(net: i64, sold: i64, before: i64, now: i64) -> i64 {
    let cum = |q: i64| round_div(net as i128 * q as i128, sold.max(1) as i128);
    cum(before + now) - cum(before)
}

/// 3000 -> "3", 500 -> "0.5", 1250 -> "1.25", -500 -> "-0.5".
pub fn format_qty(milli: i64) -> String {
    let sign = if milli < 0 { "-" } else { "" };
    let m = milli.unsigned_abs();
    let (w, f) = (m / 1000, m % 1000);
    if f == 0 {
        format!("{sign}{w}")
    } else {
        let frac = format!("{f:03}");
        format!("{sign}{w}.{}", frac.trim_end_matches('0'))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Line {
    pub product_id: u32,
    pub name: String,
    pub code: String,
    /// Quantity in thousandths (see [`MILLI`]). Whole-unit items are multiples of 1000.
    pub qty: i64,
    /// Loose / weighed item: fractional quantities allowed.
    pub loose: bool,
    /// Price per unit, tax included, minor units. Stored on the line when it is added
    /// and never re-read from the product (a bill keeps the price it was sold at).
    pub rate: i64,
    /// Tax rate in basis points (5% = 500).
    pub tax_bp: u32,
    /// Cost per unit, minor units (rate below cost is refused without the owner).
    pub cost: i64,
}

impl Line {
    /// qty x rate, rounded once to the minor unit (only loose items can have a part).
    pub fn amount(&self) -> i64 {
        round_div(self.qty as i128 * self.rate as i128, MILLI as i128)
    }
}


#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Totals {
    pub items: usize,
    /// Packets counted whole; each loose (weighed) line counts as 1.
    pub units: i64,
    /// The server's `subtotal`: ROUND(Σ qty × rate, 2), before the bill discount.
    pub gross: i64,
    /// The server's bill discount `d` (to the paisa).
    pub discount: i64,
    /// What the customer pays (the server's `total`).
    pub total: i64,
    /// The server's `taxable`.
    pub taxable: i64,
    /// The server's `gst`.
    pub tax: i64,
    /// tax split in two (CGST, SGST); the first takes the odd minor unit.
    pub tax_halves: (i64, i64),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Bill {
    pub lines: Vec<Line>,
    /// Flat bill discount, minor units. Never more than the gross.
    pub discount: i64,
    pub customer_id: Option<u32>,
    /// What the prices mean on this bill (set when its first line is added).
    pub mode: TaxMode,
}

// ---------------------------------------------------------------------------- the rule

/// Exact line values are kept in units of 10^-7 rupee (10^-5 paisa): a quantity has 3
/// decimals and a rate on the bill at most 4, so qty × rate is always a whole number of
/// these. One paisa = `PAISA` units.
pub const PAISA: i128 = 100_000;

/// One line as the server's rule reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RuleLine {
    /// Quantity in thousandths, > 0.
    pub qty_milli: i64,
    /// Unit price in 10^-4 rupee (₹62.00 = 620_000). The till's prices are whole paise
    /// (`rate × 100`); the finer unit lets the server's own test cases (₹0.335) run here.
    pub price_e4: i64,
    /// Rupees off the line, in paise (0 = none). At most qty × price.
    pub line_discount: i64,
    /// GST rate in basis points (5% = 500), 0 to 10,000.
    pub gst_bp: u32,
}

impl RuleLine {
    pub fn of(l: &Line) -> RuleLine {
        RuleLine { qty_milli: l.qty, price_e4: l.rate * 100, line_discount: 0, gst_bp: l.tax_bp }
    }
}

/// What `till_bill_totals` answers, in integers.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RuleTotals {
    /// Rate on the bill per line, 10^-4 rupee.
    pub rate_e4: Vec<i64>,
    /// qty × rate per line, exact, in [`PAISA`] units.
    pub value: Vec<i128>,
    /// ROUND(subtotal, 2), paise.
    pub subtotal: i64,
    /// The discount `d` exactly, in [`PAISA`] units (whole paise except a NONE bill
    /// whose discount is capped at a subtotal with a fraction of a paisa).
    pub discount_exact: i128,
    /// Each line's share of the discount, paise (all 0 in NONE: the SQL does not split).
    pub shares: Vec<i64>,
    pub taxable: i64,
    pub gst: i64,
    pub total: i64,
}

/// Half away from zero, on big integers (`d` > 0). Same rule as `money::round_div`.
fn round_big(n: &BigInt, d: &BigInt) -> i64 {
    let (q, r) = (n / d, n % d);
    let twice: BigInt = r.abs() * 2;
    let q = if &twice >= d {
        if n.is_negative() {
            q - 1
        } else {
            q + 1
        }
    } else {
        q
    };
    // A bill's figures are i64 paise; anything outside is not a bill.
    q.to_i64().unwrap_or(if q.is_negative() { i64::MIN } else { i64::MAX })
}

/// `public.till_bill_totals(lines, bill_discount, tax_mode)` in exact integers. See the
/// module notes for the steps; the comments name the SQL statement each step mirrors.
pub fn server_rule(lines: &[RuleLine], bill_discount: i64, mode: TaxMode) -> RuleTotals {
    let n = lines.len();
    let mut out = RuleTotals { rate_e4: Vec::with_capacity(n), value: Vec::with_capacity(n), shares: vec![0; n], ..Default::default() };
    // r[i] := CASE WHEN ld = 0 THEN p ELSE ROUND(p - ld / q, 4) END;  v[i] := q * r[i];
    // In 10^-4 rupee: p − ld/q = (P4·Q − 10^5·L) / Q  (P4 price, L paise, Q thousandths).
    let mut sub: i128 = 0;
    for l in lines {
        let q = (l.qty_milli as i128).max(1); // the till never has qty <= 0 (parse_qty)
        let r = if l.line_discount == 0 { l.price_e4 as i128 } else { round_div(l.price_e4 as i128 * q - PAISA * l.line_discount as i128, q) as i128 };
        let v = q * r; // (Q/10^3)·(R/10^4) rupee = Q·R units of 10^-7 rupee
        out.rate_e4.push(r as i64);
        out.value.push(v);
        sub += v;
    }
    out.subtotal = round_div(sub, PAISA);
    let disc = bill_discount.max(0) as i128 * PAISA; // GREATEST(ROUND(disc, 2), 0): paise already
    if mode == TaxMode::None {
        // d := LEAST(..., v_sub);  v_total := ROUND(v_sub - d, 2);
        let d = disc.min(sub);
        out.discount_exact = d;
        out.total = round_div(sub - d, PAISA);
        out.taxable = out.total; // ROUND(v_sub - d, 2)
        out.gst = 0;
        return out;
    }
    // d := LEAST(..., ROUND(v_sub, 2)); IF d <= 0 OR v_sub <= 0 THEN d := 0;
    let mut d = (disc / PAISA).min(out.subtotal as i128);
    if d <= 0 || sub <= 0 {
        d = 0;
    }
    out.discount_exact = d * PAISA;
    out.shares = split(d as i64, &out.value, sub);
    let net: Vec<i128> = out.value.iter().zip(&out.shares).map(|(v, s)| v - *s as i128 * PAISA).collect();
    let after = sub - d * PAISA; // v_sub - d, exact
    match mode {
        TaxMode::Exclusive => {
            // t[i] := (v[i] - s[i]) * (gr[i] / 100.0)  =  net · bp / 10^4
            let tn: i128 = lines.iter().zip(&net).filter(|(l, _)| l.gst_bp > 0).map(|(l, x)| x * l.gst_bp as i128).sum();
            out.gst = round_div(tn, 10_000 * PAISA);
            out.total = round_div(after * 10_000 + tn, 10_000 * PAISA); // ROUND(v_sub - d + v_tax, 2)
            out.taxable = round_div(after, PAISA); // ROUND(v_sub - d, 2)
        }
        _ => {
            // t[i] := net - net / (1 + gr[i] / 100.0)  =  net · bp / (10^4 + bp), summed
            // exactly: over the least common multiple of the (10^4 + bp) in use.
            let mut groups: Vec<(u32, i128)> = Vec::new();
            for (l, x) in lines.iter().zip(&net) {
                if l.gst_bp == 0 {
                    continue;
                }
                match groups.iter_mut().find(|g| g.0 == l.gst_bp) {
                    Some(g) => g.1 += x,
                    None => groups.push((l.gst_bp, *x)),
                }
            }
            let den = groups.iter().fold(BigInt::from(1), |acc, g| acc.lcm(&BigInt::from(10_000 + g.0 as i64)));
            let mut num = BigInt::zero();
            for (bp, x) in &groups {
                let part = &den / BigInt::from(10_000 + *bp as i64);
                num += BigInt::from(*x) * BigInt::from(*bp) * part;
            }
            let scale = &den * BigInt::from(PAISA);
            out.gst = round_big(&num, &scale); // ROUND(v_tax, 2)
            out.total = round_div(after, PAISA); // ROUND(v_sub - d, 2)
            out.taxable = round_big(&(BigInt::from(after) * &den - &num), &scale); // ROUND(v_sub - d - v_tax, 2)
        }
    }
    out
}

/// The SQL's discount split: line i < last gets ROUND(d × v[i] / v_sub, 2), the last line
/// `d − Σ others` (which can be a paisa or more off its proportion, even below zero when
/// many shares round up; that is the server's rule and is kept).
fn split(d: i64, value: &[i128], sub: i128) -> Vec<i64> {
    let n = value.len();
    let mut shares = vec![0i64; n];
    if n == 0 || d == 0 || sub <= 0 {
        return shares;
    }
    let mut given = 0i64;
    for (i, v) in value.iter().enumerate() {
        if i + 1 == n {
            shares[i] = d - given;
        } else {
            shares[i] = round_div(d as i128 * v, sub);
            given += shares[i];
        }
    }
    shares
}

impl Bill {
    pub fn is_empty(&self) -> bool {
        self.lines.is_empty()
    }

    /// Adds `qty` of a product. Scanning the same product again adds to its line
    /// (same product and same rate), like the web POS.
    /// Returns the index of the line that changed.
    pub fn add(&mut self, line: Line) -> usize {
        if let Some(i) = self.lines.iter().position(|l| l.product_id == line.product_id && l.rate == line.rate) {
            self.lines[i].qty += line.qty;
            i
        } else {
            self.lines.push(line);
            self.lines.len() - 1
        }
    }

    /// This bill through the server's rule.
    pub fn rule(&self) -> RuleTotals {
        let lines: Vec<RuleLine> = self.lines.iter().map(RuleLine::of).collect();
        server_rule(&lines, self.discount, self.mode)
    }

    /// Each line's share of the bill discount, in line order (adds up to the discount).
    /// EXCLUSIVE / INCLUSIVE: the server's split. NONE: the server's totals do not split
    /// the discount, but a return needs each line's part of it, so the same split is
    /// used on the discount the server applied.
    pub fn discount_shares(&self) -> Vec<i64> {
        let r = self.rule();
        match self.mode {
            TaxMode::None => split(round_div(r.discount_exact, PAISA), &r.value, r.value.iter().sum()),
            _ => r.shares,
        }
    }

    /// Each line's amount after its discount share, tax included, in line order: what a
    /// full return of the line refunds (the server works out its own refund).
    pub fn line_nets(&self) -> Vec<i64> {
        let r = self.rule();
        let shares = match self.mode {
            TaxMode::None => split(round_div(r.discount_exact, PAISA), &r.value, r.value.iter().sum()),
            _ => r.shares.clone(),
        };
        self.lines
            .iter()
            .zip(r.value.iter().zip(&shares))
            .map(|(l, (v, s))| {
                let net = v - *s as i128 * PAISA;
                match self.mode {
                    TaxMode::Exclusive => round_div(net * (10_000 + l.tax_bp as i128), 10_000 * PAISA),
                    _ => round_div(net, PAISA),
                }
            })
            .collect()
    }

    /// The bill's figures: the server's rule, every mode.
    pub fn totals(&self) -> Totals {
        if self.lines.is_empty() {
            return Totals::default();
        }
        let r = self.rule();
        Totals {
            items: self.lines.len(),
            units: self.lines.iter().map(|l| if l.loose { 1 } else { l.qty / MILLI }).sum(),
            gross: r.subtotal,
            discount: round_div(r.discount_exact, PAISA),
            total: r.total,
            taxable: r.taxable,
            tax: r.gst,
            tax_halves: halves(r.gst),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The contract's worked example (section 5): EXCLUSIVE, ₹100 at 18% + ₹50 at 5%,
    /// ₹10 off the bill -> shares 6.67 / 3.33, GST 19.13, total 159.13.
    #[test]
    fn exclusive_matches_the_server_example() {
        let mut b = Bill { lines: vec![l(1, 1, 10_000, 1800), l(2, 1, 5_000, 500)], discount: 1_000, customer_id: None, mode: TaxMode::Exclusive };
        assert_eq!(b.discount_shares(), vec![667, 333]);
        let t = b.totals();
        assert_eq!((t.gross, t.discount, t.tax, t.total), (15_000, 1_000, 1_913, 15_913));
        assert_eq!(t.taxable + t.tax, t.total);
        // NONE: no GST, discount capped at the subtotal
        b.mode = TaxMode::None;
        assert_eq!((b.totals().tax, b.totals().total), (0, 14_000));
        b.discount = 99_999;
        assert_eq!(b.totals().total, 0);
        // contract line 1 of the sale example: 2 × 62 at 5% = 124 + 6.20
        let b = Bill { lines: vec![l(1, 2, 6_200, 500)], discount: 0, customer_id: None, mode: TaxMode::Exclusive };
        assert_eq!((b.totals().tax, b.totals().total), (620, 13_020));
        // a full return of an EXCLUSIVE line refunds its value less its share, plus GST
        let b = Bill { lines: vec![l(1, 1, 10_000, 1800), l(2, 1, 5_000, 500)], discount: 1_000, customer_id: None, mode: TaxMode::Exclusive };
        assert_eq!(b.line_nets(), vec![11_013, 4_900]); // 93.33 × 1.18 = 110.1294; 46.67 × 1.05 = 49.0035
    }

    /// Weighed lines: the value is exact (0.75 × 113.3333) and only the total is rounded.
    #[test]
    fn exclusive_rounds_only_the_total() {
        let loose = Line { product_id: 9, name: "dal".into(), code: String::new(), qty: 750, loose: true, rate: 11_333, tax_bp: 0, cost: 0 };
        let b = Bill { lines: vec![l(1, 2, 6_200, 500), loose], discount: 0, customer_id: None, mode: TaxMode::Exclusive };
        // 124 + 6.20 + 0.75 × 113.33 (= 84.9975) = 215.1975 -> 215.20
        assert_eq!(b.totals().total, 21_520);
    }

    fn l(id: u32, qty: i64, rate: i64, bp: u32) -> Line {
        Line { product_id: id, name: format!("p{id}"), code: String::new(), qty: qty * MILLI, loose: false, rate, tax_bp: bp, cost: 0 }
    }

    /// The approved mockup's mid-bill (frame 4).
    fn mockup_bill() -> Bill {
        Bill {
            lines: vec![
                l(1, 1, 28_500, 500),
                l(2, 1, 64_500, 500),
                l(3, 2, 21_000, 500),
                l(4, 1, 16_500, 500),
                l(5, 2, 4_600, 500),
                l(6, 1, 2_800, 0),
                l(7, 1, 14_500, 500),
                l(8, 4, 2_500, 500),
                l(9, 1, 12_000, 1800),
            ],
            discount: 2_000,
            customer_id: None,
            mode: TaxMode::Inclusive,
        }
    }

    #[test]
    fn matches_the_approved_mockup() {
        let t = mockup_bill().totals();
        assert_eq!(t.items, 9);
        assert_eq!(t.units, 14);
        assert_eq!(t.gross, 200_000);
        assert_eq!(t.discount, 2_000);
        assert_eq!(t.total, 198_000);
        assert_eq!(t.taxable, 187_457);
        assert_eq!(t.tax, 10_543);
        assert_eq!(t.tax_halves, (5_272, 5_271));
        assert_eq!(t.taxable + t.tax, t.total);
    }

    #[test]
    fn no_discount_no_lines() {
        let t = Bill::default().totals();
        assert_eq!(t, Totals::default());
        let b = Bill { lines: vec![l(1, 3, 10_500, 500)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let t = b.totals();
        assert_eq!((t.total, t.taxable, t.tax), (31_500, 30_000, 1_500));
    }

    #[test]
    fn discount_never_exceeds_gross() {
        let b = Bill { lines: vec![l(1, 1, 1_000, 0)], discount: 5_000, customer_id: None, mode: TaxMode::Inclusive };
        assert_eq!(b.totals().total, 0);
    }

    #[test]
    fn rescanning_adds_to_the_line() {
        let mut b = Bill::default();
        assert_eq!(b.add(l(7, 1, 100, 0)), 0);
        assert_eq!(b.add(l(8, 1, 100, 0)), 1);
        assert_eq!(b.add(l(7, 2, 100, 0)), 0);
        assert_eq!(b.lines[0].qty, 3 * MILLI);
        // a changed rate is a separate line
        assert_eq!(b.add(l(7, 1, 90, 0)), 2);
    }

    #[test]
    fn taxable_plus_tax_is_within_a_paisa_of_total() {
        // The server rounds taxable and GST separately: when the exact GST ends in
        // exactly half a paisa (possible even on whole packets at one rate, e.g. 12%:
        // net × 12/112), taxable + GST is the total plus one paisa. Never more.
        let mut seed = 7u64;
        let mut off = 0;
        for k in 0..1500 {
            let mut b = Bill { mode: [TaxMode::Inclusive, TaxMode::Exclusive, TaxMode::None][k % 3], ..Bill::default() };
            for i in 0..(seed % 9 + 1) {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let bp = [0, 500, 1200, 1800, 2800][(seed >> 33) as usize % 5];
                b.lines.push(l(i as u32, (seed >> 40) as i64 % 5 + 1, (seed >> 20) as i64 % 99_999 + 1, bp));
            }
            b.discount = (seed >> 50) as i64 % 5_000;
            let t = b.totals();
            assert!((t.taxable + t.tax - t.total).abs() <= 1, "{b:?}");
            off += (t.taxable + t.tax != t.total) as usize;
            assert_eq!(t.tax_halves.0 + t.tax_halves.1, t.tax);
            assert_eq!(t.gross - t.discount, if b.mode == TaxMode::Exclusive { t.total - t.tax } else { t.total });
        }
        assert!(off < 30, "{off} bills a paisa off");
    }

    fn rl(qty_milli: i64, price_e4: i64, line_discount: i64, gst_bp: u32) -> RuleLine {
        RuleLine { qty_milli, price_e4, line_discount, gst_bp }
    }

    /// supabase/tests/till_sales_test.sql, part a, as fixed vectors on the till's rule.
    #[test]
    fn the_servers_own_test_cases() {
        // a1 EXCLUSIVE 0.90 + 5% = 0.945 -> 0.95
        assert_eq!(server_rule(&[rl(1000, 9_000, 0, 500)], 0, TaxMode::Exclusive).total, 95);
        // a2 INCLUSIVE 3 × 0.335 = 1.005 -> 1.01
        let a2 = server_rule(&[rl(3000, 3_350, 0, 1200)], 0, TaxMode::Inclusive);
        assert_eq!(a2.total, 101);
        // a3 NONE 2.675 -> 2.68
        assert_eq!(server_rule(&[rl(1000, 26_750, 0, 0)], 0, TaxMode::None).total, 268);
        // a4 shares 6.67 / 3.33, GST 19.13, total 159.13
        let a4 = server_rule(&[rl(1000, 1_000_000, 0, 1800), rl(1000, 500_000, 0, 500)], 1_000, TaxMode::Exclusive);
        assert_eq!((a4.shares.clone(), a4.gst, a4.total, a4.subtotal, a4.taxable), (vec![667, 333], 1_913, 15_913, 15_000, 14_000));
        // a5 line discount: rate ROUND(10 − 1/3, 4) = 9.6667, total 29.0001 -> 29.00
        let a5 = server_rule(&[rl(3000, 100_000, 100, 0)], 0, TaxMode::None);
        assert_eq!((a5.rate_e4[0], a5.total), (96_667, 2_900));
        // a6 the discount is capped at the goods
        assert_eq!(server_rule(&[rl(1000, 1_000_000, 0, 1800)], 50_000, TaxMode::Exclusive).total, 0);
        // a7 0.125 × 41 = 5.125 + 5% = 5.38125 -> 5.38
        assert_eq!(server_rule(&[rl(125, 410_000, 0, 500)], 0, TaxMode::Exclusive).total, 538);
        // contract s6: 2 × 62 at 5% + 0.75 × ROUND(120 − 5/0.75, 4) = 215.20
        let c = server_rule(&[rl(2000, 620_000, 0, 500), rl(750, 1_200_000, 500, 0)], 0, TaxMode::Exclusive);
        assert_eq!((c.rate_e4[1], c.value[1], c.total, c.gst), (1_133_333, 849_999_750, 21_520, 620));
    }

    /// The case this rule exists for: several loose lines on an INCLUSIVE bill. Rounding
    /// each line first gives 22.63 + 16.58 = 39.21; the server rounds the exact
    /// 22.625 + 16.575 = 39.200 once.
    #[test]
    fn inclusive_loose_lines_round_once() {
        let loose = |id: u32, qty: i64, rate: i64, bp: u32| Line { product_id: id, name: format!("p{id}"), code: String::new(), qty, loose: true, rate, tax_bp: bp, cost: 0 };
        let b = Bill { lines: vec![loose(1, 500, 4_525, 500), loose(2, 500, 3_315, 500)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        assert_eq!(b.lines.iter().map(Line::amount).sum::<i64>(), 3_921, "per line, the old way");
        let t = b.totals();
        assert_eq!((t.gross, t.total), (3_920, 3_920));
        // GST 39.20 × 5/105 = 1.8666.. -> 1.87; taxable 37.333.. -> 37.33
        assert_eq!((t.tax, t.taxable), (187, 3_733));
        // three loose lines at mixed rates with a bill discount
        let b = Bill {
            lines: vec![loose(1, 1_250, 4_599, 500), loose(2, 333, 12_345, 1200), loose(3, 2_005, 2_999, 1800), l(4, 2, 6_200, 500)],
            discount: 1_111,
            customer_id: None,
            mode: TaxMode::Inclusive,
        };
        let r = b.rule();
        // values: 57.4875, 41.10885, 60.12995, 124.00 -> subtotal 282.7263 -> 282.73
        assert_eq!(r.subtotal, 28_273);
        assert_eq!(r.total, 27_162); // ROUND(282.7263 − 11.11, 2) = 271.6163 -> 271.62
        assert_eq!(r.shares.iter().sum::<i64>(), 1_111);
        let reference = crate::mock::reference::till_bill_totals(
            &serde_json::json!([
                {"qty":"1.25","unit_price":"45.99","gst_rate":5},
                {"qty":"0.333","unit_price":"123.45","gst_rate":12},
                {"qty":"2.005","unit_price":"29.99","gst_rate":18},
                {"qty":"2","unit_price":"62.00","gst_rate":5}
            ]),
            crate::mock::reference::decimal("11.11").as_ref(),
            "INCLUSIVE",
        )
        .unwrap();
        let p = |x: &num_rational::BigRational| crate::mock::reference::paise(x).unwrap();
        assert_eq!((p(&reference.total), p(&reference.gst), p(&reference.taxable)), (r.total, r.gst, r.taxable));
    }

    /// NONE caps the discount at the EXACT subtotal: 2.675 with ₹2.68 off is 0, not −0.01.
    #[test]
    fn none_caps_at_the_exact_subtotal() {
        let r = server_rule(&[rl(1000, 26_750, 0, 0)], 268, TaxMode::None);
        assert_eq!((r.total, r.discount_exact, r.subtotal), (0, 26_750_000, 268)); // 267.5 paise
    }

    /// Optional, not run by default: compares the till's rule with answers a REAL Postgres
    /// gave for `till_bill_totals` (the migration's own SQL). Set TILL_PG_CARTS (one JSON
    /// cart per line: {"id","mode","disc","lines":[[qty_milli, price_e4, line_disc, bp]]})
    /// and TILL_PG_OUT (tab-separated: id, subtotal, discount, taxable, gst, total,
    /// "rate|value|share;..." as Postgres printed them), then
    /// `cargo test --release -p bookledger-till -- --ignored real_postgres`.
    #[test]
    #[ignore]
    fn real_postgres_agrees() {
        use crate::mock::reference::decimal;
        use num_rational::BigRational;
        let (Ok(carts), Ok(out)) = (std::env::var("TILL_PG_CARTS"), std::env::var("TILL_PG_OUT")) else { panic!("set TILL_PG_CARTS and TILL_PG_OUT") };
        let carts = std::fs::read_to_string(carts).unwrap();
        let out = std::fs::read_to_string(out).unwrap();
        let e7 = |x: i128| BigRational::new(x.into(), (PAISA * 100).into());
        let pz = |x: i64| BigRational::new(x.into(), 100.into());
        let (mut n, mut bad) = (0, 0);
        for (c, o) in carts.lines().zip(out.lines()) {
            let v: serde_json::Value = serde_json::from_str(c).unwrap();
            let f: Vec<&str> = o.split('\t').collect();
            assert_eq!(v["id"].as_i64().unwrap().to_string(), f[0]);
            let lines: Vec<RuleLine> = v["lines"].as_array().unwrap().iter().map(|l| rl(l[0].as_i64().unwrap(), l[1].as_i64().unwrap(), l[2].as_i64().unwrap(), l[3].as_u64().unwrap() as u32)).collect();
            let mode = TaxMode::parse(v["mode"].as_str().unwrap());
            let r = server_rule(&lines, v["disc"].as_i64().unwrap(), mode);
            let d = |s: &str| decimal(s).unwrap();
            let mut ok = d(f[1]) == pz(r.subtotal) && d(f[2]) == e7(r.discount_exact) && d(f[3]) == pz(r.taxable) && d(f[4]) == pz(r.gst) && d(f[5]) == pz(r.total);
            for (i, part) in f[6].split(';').enumerate() {
                let x: Vec<&str> = part.split('|').collect();
                ok &= d(x[0]) == BigRational::new(r.rate_e4[i].into(), 10_000.into()) && d(x[1]) == e7(r.value[i]) && d(x[2]) == pz(r.shares[i]);
            }
            n += 1;
            if !ok {
                bad += 1;
                if bad <= 3 {
                    eprintln!("MISMATCH {o}\n  till {r:?}");
                }
            }
        }
        println!("real postgres: {n} carts, {bad} mismatches");
        assert!(n > 0 && bad == 0);
    }

    // ------------------------------------------------------------------ property test

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n.max(1)
        }
    }

    fn dec(v: i128, places: u32) -> String {
        let neg = v < 0;
        let a = v.unsigned_abs();
        let p = 10u128.pow(places);
        let s = if places == 0 { format!("{a}") } else { format!("{}.{:0w$}", a / p, a % p, w = places as usize) };
        if neg {
            format!("-{s}")
        } else {
            s
        }
    }

    /// Random carts through the till's rule and through the independent big-rational
    /// reference of the SQL (tests/mock/reference.rs): every figure must be equal.
    #[test]
    fn property_matches_the_independent_reference() {
        use crate::mock::reference::{paise, till_bill_totals, decimal};
        use num_rational::BigRational;
        const CASES: usize = 20_000;
        const RATES: [u32; 13] = [0, 10, 25, 100, 150, 300, 500, 600, 750, 1200, 1800, 2800, 4000];
        let mut g = Rng(0x00C0_FFEE_D00D_F00D);
        let (mut mismatches, mut loose_inclusive, mut capped, mut line_disc) = (0usize, 0usize, 0usize, 0usize);
        for case in 0..CASES {
            let mode = [TaxMode::Inclusive, TaxMode::Exclusive, TaxMode::None][case % 3];
            let n = 1 + g.below(12) as usize;
            let mut lines = Vec::new();
            let mut json = Vec::new();
            let mut loose_n = 0;
            for _ in 0..n {
                let loose = g.below(2) == 0;
                let qty = if loose { 1 + g.below(20_000) as i64 } else { 1000 * (1 + g.below(12) as i64) };
                loose_n += loose as usize;
                // whole paise mostly (the till's prices), sometimes 3-4 decimals (the SQL allows them)
                let price_e4 = match g.below(10) {
                    0 => g.below(10_000_000) as i64,
                    1 => 0,
                    _ => 100 * g.below(200_000) as i64,
                };
                let bp = RATES[g.below(RATES.len() as u64) as usize];
                // line discount: at most qty × price (in paise: 1000·L ≤ Q·P4/100)
                let max_ld = (qty as i128 * price_e4 as i128 / 100_000) as i64;
                let ld = if g.below(4) == 0 && max_ld > 0 { 1 + g.below(max_ld as u64) as i64 } else { 0 };
                line_disc += (ld > 0) as usize;
                lines.push(rl(qty, price_e4, ld, bp));
                let mut o = serde_json::json!({"qty": dec(qty as i128, 3), "unit_price": dec(price_e4 as i128, 4), "gst_rate": dec(bp as i128, 2)});
                if ld > 0 {
                    o["line_discount"] = serde_json::Value::String(dec(ld as i128, 2));
                }
                json.push(o);
            }
            let sub_paise: i128 = lines.iter().map(|l| l.qty_milli as i128 * l.price_e4 as i128).sum::<i128>() / PAISA;
            let disc = match g.below(5) {
                0 => 0,
                1 => (sub_paise + 1 + g.below(1000) as i128) as i64, // above the subtotal: capped
                _ => g.below(sub_paise.max(1) as u64 + 1) as i64,
            };
            capped += (disc as i128 > sub_paise) as usize;
            loose_inclusive += (mode == TaxMode::Inclusive && loose_n >= 2) as usize;
            let mine = server_rule(&lines, disc, mode);
            let want = till_bill_totals(&serde_json::Value::Array(json), decimal(&dec(disc as i128, 2)).as_ref(), mode.code()).expect("a valid cart");
            let e7 = |x: i128| BigRational::new(x.into(), (PAISA * 100).into());
            let ok = paise(&want.subtotal) == Some(mine.subtotal)
                && paise(&want.total) == Some(mine.total)
                && paise(&want.gst) == Some(mine.gst)
                && paise(&want.taxable) == Some(mine.taxable)
                && want.discount == e7(mine.discount_exact)
                && want.lines.iter().zip(0..).all(|(w, i)| {
                    w.rate == BigRational::new(mine.rate_e4[i].into(), 10_000.into()) && w.value == e7(mine.value[i]) && paise(&w.discount_share) == Some(mine.shares[i])
                });
            if !ok {
                mismatches += 1;
                if mismatches <= 3 {
                    eprintln!("MISMATCH case {case} mode {mode:?} disc {disc} lines {lines:?}\n  till {mine:?}\n  reference total {} gst {} taxable {}", want.total, want.gst, want.taxable);
                }
            }
        }
        println!("property: {CASES} carts, {mismatches} mismatches ({loose_inclusive} INCLUSIVE with 2+ loose lines, {capped} discount above the subtotal, {line_disc} line discounts)");
        assert_eq!(mismatches, 0);
        assert!(loose_inclusive > 2_000 && capped > 1_000 && line_disc > 10_000);
    }

    #[test]
    fn part_returns_add_up_to_the_line() {
        // ₹100.00 net over 3 units: 33.33 + 33.34 + 33.33, never 99.99 or 100.01
        let parts: Vec<i64> = (0..3).map(|i| refund_share(10_000, 3000, i * 1000, 1000)).collect();
        assert_eq!(parts.iter().sum::<i64>(), 10_000);
        assert_eq!(refund_share(10_000, 3000, 0, 3000), 10_000);
        // weighed: 1.25 kg sold, 0.5 back
        assert_eq!(refund_share(5_000, 1250, 0, 500), 2_000);
    }

    #[test]
    fn loose_quantities() {
        assert_eq!(parse_qty("0.5", true), Some(500));
        assert_eq!(parse_qty("1.250", true), Some(1250));
        assert_eq!(parse_qty(".75", true), Some(750));
        assert_eq!(parse_qty("2", true), Some(2000));
        assert_eq!(parse_qty("0.5", false), None, "a packet cannot be halved");
        assert_eq!(parse_qty("2.000", false), Some(2000));
        assert_eq!(parse_qty("1.2345", true), None);
        assert_eq!(parse_qty("0", true), None);
        assert_eq!(parse_qty("0.000", true), None);
        assert_eq!(parse_qty("-1", true), None);
        assert_eq!(parse_qty("", true), None);
        assert!(accepts_qty_typing("0.", true));
        assert!(!accepts_qty_typing("0.", false));
        assert!(!accepts_qty_typing("1.2345", true));
        assert_eq!(format_qty(500), "0.5");
        assert_eq!(format_qty(1250), "1.25");
        assert_eq!(format_qty(3000), "3");
        assert_eq!(format_qty(1), "0.001");
        // 0.5 kg at ₹45.25 = ₹22.625 -> ₹22.63 (half away from zero)
        let line = Line { product_id: 1, name: "onion".into(), code: String::new(), qty: 500, loose: true, rate: 4_525, tax_bp: 0, cost: 0 };
        assert_eq!(line.amount(), 2_263);
        let b = Bill { lines: vec![line, l(2, 2, 100, 0)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let t = b.totals();
        assert_eq!((t.units, t.gross), (3, 2_463));
    }
}
