//! The bill being rung up, and its totals. Pure data + arithmetic, no UI, no storage.
//!
//! Prices INCLUDE tax (as on the web app). The bill discount is shared across lines in
//! proportion to their amounts, then tax is taken out of each tax-rate group, so the
//! figures match the web bill rail: 9 items, ₹2,000.00 − ₹20.00 = ₹1,980.00,
//! taxable ₹1,874.57, CGST ₹52.72, SGST ₹52.71.

use crate::money::{allocate, halves, split_inclusive};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Line {
    pub product_id: u32,
    pub name: String,
    pub code: String,
    /// Whole units. (Loose/weighed items are a later slice.)
    pub qty: i64,
    /// Price per unit, tax included, minor units.
    pub rate: i64,
    /// Tax rate in basis points (5% = 500).
    pub tax_bp: u32,
    /// Cost per unit, minor units (rate below cost is refused without the owner).
    pub cost: i64,
}

impl Line {
    pub fn amount(&self) -> i64 {
        self.qty * self.rate
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Totals {
    pub items: usize,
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

    pub fn totals(&self) -> Totals {
        let gross: i64 = self.lines.iter().map(Line::amount).sum();
        let discount = self.discount.clamp(0, gross.max(0));
        let shares = allocate(discount, &self.lines.iter().map(Line::amount).collect::<Vec<_>>());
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
            units: self.lines.iter().map(|l| l.qty).sum(),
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
        Line { product_id: id, name: format!("p{id}"), code: String::new(), qty, rate, tax_bp: bp, cost: 0 }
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
        assert_eq!(b.lines[0].qty, 3);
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
}
