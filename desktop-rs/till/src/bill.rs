//! The bill being rung up, and its totals. Pure data + arithmetic, no UI, no storage.
//!
//! The shop's tax mode (from the server's `till_status.shop.tax_mode`) decides what a
//! line's price means; each bill keeps the mode it was rung up in.
//!
//! * INCLUSIVE (the till's own rule, used before a shop is linked): prices include tax.
//!   The bill discount is shared across lines in proportion to their amounts, then tax
//!   is taken out of each tax-rate group, so the figures match the web bill rail:
//!   9 items, ₹2,000.00 − ₹20.00 = ₹1,980.00, taxable ₹1,874.57, CGST ₹52.72, SGST ₹52.71.
//! * EXCLUSIVE and NONE: the server's own rule, copied from the till server contract
//!   (docs/till-server-contract.md, section 5, `till_bill_totals`), so the till prints
//!   the total the server books:
//!   `value = qty × rate` exact; `subtotal = Σ value`;
//!   `d = min(max(ROUND(disc,2),0), ROUND(subtotal,2))`, split over the lines by value,
//!   each share `ROUND(d × value / subtotal, 2)`, the LAST line takes `d − Σ others`;
//!   EXCLUSIVE: `GST = ROUND(Σ (value − share) × gst%, 2)` (rounded only as a whole),
//!   `total = ROUND(subtotal − d + GST, 2)`; NONE: GST 0, `total = ROUND(subtotal − d, 2)`.

use crate::money::{allocate, halves, round_div, split_inclusive};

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
    /// Sum of line amounts before the bill discount.
    pub gross: i64,
    pub discount: i64,
    /// What the customer pays.
    pub total: i64,
    pub taxable: i64,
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

/// qty (thousandths) × rate (minor units): exact value in thousandths of a minor unit.
fn value_milli(l: &Line) -> i128 {
    l.qty as i128 * l.rate as i128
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

    /// Each line's share of the bill discount, in line order (adds up to the discount).
    pub fn discount_shares(&self) -> Vec<i64> {
        match self.mode {
            TaxMode::Inclusive => {
                let gross: i64 = self.lines.iter().map(Line::amount).sum();
                let discount = self.discount.clamp(0, gross.max(0));
                allocate(discount, &self.lines.iter().map(Line::amount).collect::<Vec<_>>())
            }
            _ => self.server_split().1,
        }
    }

    /// The server's rule (contract section 5): the discount actually applied and its
    /// split over the lines by exact value, the last line taking what is left.
    fn server_split(&self) -> (i64, Vec<i64>) {
        let sub: i128 = self.lines.iter().map(value_milli).sum();
        let sub_rounded = round_div(sub, 1000);
        // NONE caps at the exact subtotal, the taxed modes at ROUND(subtotal, 2); in
        // whole paise both are the same cap.
        let d = self.discount.clamp(0, sub_rounded.max(0));
        let n = self.lines.len();
        let mut shares = vec![0i64; n];
        if n == 0 || d == 0 || sub <= 0 {
            return (d, shares);
        }
        let mut given = 0i64;
        for (i, l) in self.lines.iter().enumerate() {
            if i + 1 == n {
                shares[i] = d - given;
            } else {
                shares[i] = round_div(d as i128 * value_milli(l), sub);
                given += shares[i];
            }
        }
        (d, shares)
    }

    /// Each line's amount after its discount share, tax included, in line order: what a
    /// full return of the line refunds (the server works out its own refund).
    pub fn line_nets(&self) -> Vec<i64> {
        let shares = self.discount_shares();
        match self.mode {
            TaxMode::Exclusive => self
                .lines
                .iter()
                .zip(&shares)
                .map(|(l, s)| {
                    let net_milli = value_milli(l) - *s as i128 * 1000;
                    round_div(net_milli * (10_000 + l.tax_bp as i128), 1000 * 10_000)
                })
                .collect(),
            TaxMode::None => self.lines.iter().zip(&shares).map(|(l, s)| round_div(value_milli(l) - *s as i128 * 1000, 1000)).collect(),
            TaxMode::Inclusive => self.lines.iter().zip(&shares).map(|(l, s)| l.amount() - s).collect(),
        }
    }

    pub fn totals(&self) -> Totals {
        if self.mode != TaxMode::Inclusive {
            return self.server_totals();
        }
        let gross: i64 = self.lines.iter().map(Line::amount).sum();
        let discount = self.discount.clamp(0, gross.max(0));
        let shares = self.discount_shares();
        // Group the net (after discount share) amounts by tax rate, then split each group once.
        let mut groups: Vec<(u32, i64)> = Vec::new();
        for (l, s) in self.lines.iter().zip(shares.iter()) {
            let net = l.amount() - s;
            match groups.iter_mut().find(|g| g.0 == l.tax_bp) {
                Some(g) => g.1 += net,
                None => groups.push((l.tax_bp, net)),
            }
        }
        let (mut taxable, mut tax) = (0, 0);
        for (bp, net) in groups {
            let (t, x) = split_inclusive(net, bp);
            taxable += t;
            tax += x;
        }
        Totals {
            items: self.lines.len(),
            units: self.lines.iter().map(|l| if l.loose { 1 } else { l.qty / MILLI }).sum(),
            gross,
            discount,
            total: gross - discount,
            taxable,
            tax,
            tax_halves: halves(tax),
        }
    }

    /// EXCLUSIVE / NONE, exactly as the server books (see the module notes).
    fn server_totals(&self) -> Totals {
        let sub: i128 = self.lines.iter().map(value_milli).sum();
        let (d, shares) = self.server_split();
        let tax = match self.mode {
            TaxMode::Exclusive => {
                // Σ (value − share) × gst%, in thousandths of a paisa × 10,000; rounded once.
                let s: i128 = self.lines.iter().zip(&shares).map(|(l, sh)| (value_milli(l) - *sh as i128 * 1000) * l.tax_bp as i128).sum();
                round_div(s, 1000 * 10_000)
            }
            _ => 0,
        };
        let total = round_div(sub - d as i128 * 1000 + tax as i128 * 1000, 1000);
        Totals {
            items: self.lines.len(),
            units: self.lines.iter().map(|l| if l.loose { 1 } else { l.qty / MILLI }).sum(),
            gross: round_div(sub, 1000),
            discount: d,
            total,
            taxable: total - tax,
            tax,
            tax_halves: halves(tax),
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
    fn taxable_plus_tax_is_total_for_many_bills() {
        let mut seed = 7u64;
        for _ in 0..500 {
            let mut b = Bill::default();
            for i in 0..(seed % 9 + 1) {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let bp = [0, 500, 1200, 1800, 2800][(seed >> 33) as usize % 5];
                b.lines.push(l(i as u32, (seed >> 40) as i64 % 5 + 1, (seed >> 20) as i64 % 99_999 + 1, bp));
            }
            b.discount = (seed >> 50) as i64 % 5_000;
            let t = b.totals();
            assert_eq!(t.taxable + t.tax, t.total);
            assert_eq!(t.tax_halves.0 + t.tax_halves.1, t.tax);
        }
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
