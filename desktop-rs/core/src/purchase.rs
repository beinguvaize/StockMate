//! The figures of a purchase bill, as the web works them out and sends them.
//!
//! The server stores the split it is sent and checks it (`process_purchase`: total = taxable
//! + GST + round-off). So the reference is the web's `lib/purchaseGstBill.js`
//! (`buildPurchaseBill`, over `lib/purchaseLineTax.js`), on whole paise:
//!
//! - a line's amount is typed before GST or with GST, one choice for the bill;
//! - its GST is rounded once per line; CGST takes the odd paisa. With GST in the price, the
//!   taxable value is what is left, so the two always add up to the amount;
//! - a line without a rate records no GST. 0% is a rate;
//! - the round-off (Rs 1 at most) goes on the last line with an amount;
//! - the bill's figures are the sums of the lines'.
//!
//! `stock` is the server's own rule, `purchase_line_stock_amount` over
//! `purchase_line_input_gst` (20270163): what was paid, less the round-off, less the GST the
//! shop claims back (it goes to account 1250). It is a line's amount. The cost of a unit,
//! batches and profit are not worked out here (see CONVENTIONS.md, Frozen).

use crate::money::{halves, round_div};

pub const ROUND_OFF_MAX: i64 = 100;

#[derive(Clone, Copy, Debug)]
pub struct PurchaseLine {
    pub amount: i64,
    /// None: no GST recorded on this line.
    pub gst_bp: Option<u32>,
}

#[derive(Clone, Copy, Debug)]
pub struct PurchaseTerms {
    pub prices_include_gst: bool,
    /// The supplier's state is not the shop's: IGST.
    pub interstate: bool,
    /// A regular shop buying from a supplier with a valid GSTIN: the GST is claimed back.
    pub claimable: bool,
    pub round_off: i64,
}

/// Paise. `total` is what the supplier is owed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PurchaseFigures {
    pub taxable: i64,
    pub cgst: i64,
    pub sgst: i64,
    pub igst: i64,
    pub claimable: i64,
    pub round_off: i64,
    pub total: i64,
    pub stock: i64,
}

impl PurchaseFigures {
    pub fn gst(&self) -> i64 {
        self.cgst + self.sgst + self.igst
    }
}

/// The lines, and the bill.
pub fn purchase_bill(lines: &[PurchaseLine], t: PurchaseTerms) -> (Vec<PurchaseFigures>, PurchaseFigures) {
    let carrier = lines.iter().rposition(|l| l.amount > 0);
    let mut bill = PurchaseFigures::default();
    let mut out = Vec::with_capacity(lines.len());
    for (i, l) in lines.iter().enumerate() {
        let bp = l.gst_bp.unwrap_or(0) as i128;
        let gst = round_div(l.amount as i128 * bp, 10_000 + if t.prices_include_gst { bp } else { 0 });
        let taxable = if t.prices_include_gst { l.amount - gst } else { l.amount };
        let (cgst, sgst) = if t.interstate { (0, 0) } else { halves(gst) };
        let round_off = if carrier == Some(i) { t.round_off } else { 0 };
        let total = taxable + gst + round_off;
        let claimable = if t.claimable { gst } else { 0 };
        let f = PurchaseFigures {
            taxable,
            cgst,
            sgst,
            igst: if t.interstate { gst } else { 0 },
            claimable,
            round_off,
            total,
            stock: total - round_off - claimable.min(total.max(0)),
        };
        bill.taxable += f.taxable;
        bill.cgst += f.cgst;
        bill.sgst += f.sgst;
        bill.igst += f.igst;
        bill.claimable += f.claimable;
        bill.round_off += f.round_off;
        bill.total += f.total;
        bill.stock += f.stock;
        out.push(f);
    }
    (out, bill)
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: PurchaseTerms = PurchaseTerms { prices_include_gst: false, interstate: false, claimable: true, round_off: 0 };
    fn l(amount: i64, bp: u32) -> PurchaseLine {
        PurchaseLine { amount, gst_bp: Some(bp) }
    }
    fn f(taxable: i64, cgst: i64, sgst: i64, igst: i64, total: i64, stock: i64) -> PurchaseFigures {
        PurchaseFigures { taxable, cgst, sgst, igst, claimable: cgst + sgst + igst, round_off: 0, total, stock }
    }

    #[test]
    fn before_gst_and_with_gst_cost_the_same() {
        assert_eq!(purchase_bill(&[l(100_000, 1800)], T).0, [f(100_000, 9_000, 9_000, 0, 118_000, 100_000)]);
        let with = PurchaseTerms { prices_include_gst: true, interstate: true, ..T };
        assert_eq!(purchase_bill(&[l(118_000, 1800)], with).0, [f(100_000, 0, 0, 18_000, 118_000, 100_000)]);
    }

    #[test]
    fn gst_that_is_not_claimed_is_part_of_the_stock() {
        let (_, b) = purchase_bill(&[l(100_000, 1800)], PurchaseTerms { claimable: false, ..T });
        assert_eq!((b.gst(), b.claimable, b.total, b.stock), (18_000, 0, 118_000, 118_000));
    }

    #[test]
    fn half_a_paisa_and_the_odd_paisa() {
        // 0.10 at 5% = half a paisa: up; the one paisa is CGST
        assert_eq!(purchase_bill(&[l(10, 500)], T).0, [f(10, 1, 0, 0, 11, 10)]);
        // 1.00 with 18% in it holds 0.1525
        assert_eq!(purchase_bill(&[l(100, 1800)], PurchaseTerms { prices_include_gst: true, ..T }).0, [f(85, 8, 7, 0, 100, 85)]);
    }

    #[test]
    fn the_round_off_is_on_the_last_line_with_an_amount_and_never_in_the_stock() {
        let none = PurchaseLine { amount: 5_000, gst_bp: None };
        let (lines, b) = purchase_bill(&[l(10_000, 500), none, l(0, 500)], PurchaseTerms { round_off: -40, ..T });
        assert_eq!(lines.iter().map(|x| x.round_off).collect::<Vec<_>>(), [0, -40, 0]);
        assert_eq!((b.taxable, b.gst(), b.round_off, b.total, b.stock), (15_000, 500, -40, 15_460, 15_000));
        assert_eq!(purchase_bill(&[l(0, 500)], PurchaseTerms { round_off: 40, ..T }).1, PurchaseFigures::default());
    }

    #[test]
    fn a_round_off_larger_than_the_line() {
        // 0.10 + 0.02 - 1.00: nothing was paid, so no GST is claimed (purchase_line_input_gst)
        let (_, b) = purchase_bill(&[l(10, 1800)], PurchaseTerms { round_off: -100, ..T });
        assert_eq!((b.total, b.stock), (-88, 12));
    }
}
