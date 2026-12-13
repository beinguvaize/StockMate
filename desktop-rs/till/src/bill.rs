//! The bill being rung up, and its totals. Pure data + arithmetic, no UI, no storage.
//!
//! Prices INCLUDE tax (as on the web app). The bill discount is shared across lines in
//! proportion to their amounts, then tax is taken out of each tax-rate group, so the
//! figures match the web bill rail: 9 items, ₹2,000.00 − ₹20.00 = ₹1,980.00,
//! taxable ₹1,874.57, CGST ₹52.72, SGST ₹52.71.

use crate::money::{allocate, halves, round_div, split_inclusive};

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
        let gross: i64 = self.lines.iter().map(Line::amount).sum();
        let discount = self.discount.clamp(0, gross.max(0));
        allocate(discount, &self.lines.iter().map(Line::amount).collect::<Vec<_>>())
    }

    pub fn totals(&self) -> Totals {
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
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let b = Bill { lines: vec![l(1, 3, 10_500, 500)], discount: 0, customer_id: None };
        let t = b.totals();
        assert_eq!((t.total, t.taxable, t.tax), (31_500, 30_000, 1_500));
    }

    #[test]
    fn discount_never_exceeds_gross() {
        let b = Bill { lines: vec![l(1, 1, 1_000, 0)], discount: 5_000, customer_id: None };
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
        let b = Bill { lines: vec![line, l(2, 2, 100, 0)], discount: 0, customer_id: None };
        let t = b.totals();
        assert_eq!((t.units, t.gross), (3, 2_463));
    }
}
