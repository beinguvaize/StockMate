//! Figures over a period, from rows the server has already saved: profit and loss, and the
//! Dashboard's day. For the desktop's copy of a shop, to show them without the internet.
//!
//! The server's functions this follows:
//!   `sale_order_discount_shares`  (20270170)  [`discount_shares`]
//!   `sale_gst_amount`             (20270171)  [`gst`] with those shares
//!   `sales_return_gst_amount`     (20270171)  [`gst`] with the shares saved on the return
//!   `sale_void_for_books`         (20270167)  [`counts`]
//!   `get_pl_ranged`               (20270167)  [`Period`], days by [`written_day`]
//!   `get_dashboard_kpis`          (20261230)  the day by [`india_day`], stock by [`level`] and
//!                                             [`needs_restock`]
//!
//! Profit and COGS are frozen. The cost of a bill is the `totalCogs` the server saved, that of a
//! return is quantity x `cost_price` as saved on its lines. Nothing here works out a cost, so there
//! is no profit for a bill that the server does not have yet.
//!
//! Kept as the server has it, though the two do not agree: a time with a zone counts for the day
//! it is WRITTEN with in the P&L, and for the day in India on the Dashboard.
//!
//! Amounts come in as millionths of a rupee, as the copy keeps them (`_micro`); results are paise.

use crate::bill::TaxMode;
use crate::clock::Stamp;
use crate::money::round_div;
use crate::wide::round_big;
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::Zero;

/// Millionths in a paisa.
const PAISA: i128 = 10_000;

/// The mode as these functions read it: what is missing or unknown is EXCLUSIVE.
/// ([`TaxMode::parse`], for the till, takes that for INCLUSIVE.)
pub fn tax_mode(saved: Option<&str>) -> TaxMode {
    match saved.unwrap_or("").to_uppercase().as_str() {
        "NONE" => TaxMode::None,
        "INCLUSIVE" => TaxMode::Inclusive,
        _ => TaxMode::Exclusive,
    }
}

/// A saved GST rate (percent, in millionths) in basis points. None: it does not fit exactly.
/// Below zero counts as no GST, as on the server.
pub fn rate_bp(percent_micro: i64) -> Option<u32> {
    match percent_micro {
        ..=0 => Some(0),
        r if r % 10_000 == 0 => u32::try_from(r / 10_000).ok(),
        _ => None,
    }
}

/// Is this bill in the books? A deleted one is not either: leave it out before. A return counts
/// if it is not deleted, and its bill, if it names one that is there, counts by this.
pub fn counts(voided_at: Option<&str>, status: Option<&str>, payment_status: Option<&str>) -> bool {
    let out = |s: Option<&str>| matches!(s.unwrap_or("").to_uppercase().as_str(), "VOIDED" | "VOID" | "CANCELLED" | "FAILED" | "REFUNDED");
    voided_at.is_none() && !out(status) && !out(payment_status)
}

/// Each line's part of the bill's discount, in millionths, for a bill with the
/// `gst_after_discount` mark. (Without the mark: no shares.) `values`: the saved `line_total`s in
/// the order of `line_no`.
pub fn discount_shares(values_micro: &[i64], discount_micro: i64) -> Vec<i64> {
    let total: i128 = values_micro.iter().map(|v| *v as i128).sum();
    let d = round_div(discount_micro as i128, PAISA).max(0) as i128 * PAISA;
    if d == 0 || total <= 0 {
        return vec![0; values_micro.len()];
    }
    let d = d.min(total);
    let mut left = d;
    let last = values_micro.len() - 1;
    values_micro
        .iter()
        .enumerate()
        .map(|(i, v)| {
            if i == last {
                return left as i64;
            }
            let part = round_big(&(BigInt::from(d) * *v), &BigInt::from(total * PAISA)) as i128 * PAISA;
            left -= part;
            part as i64
        })
        .collect()
}

/// A line of a bill or of a return.
#[derive(Clone, Copy, Debug)]
pub struct GstLine {
    pub value_micro: i64,
    /// Its part of the bill's discount: [`discount_shares`], or on a return the saved one.
    pub share_micro: i64,
    pub gst_bp: u32,
}

/// The GST in a bill or return, in paise. `total`: its saved total. GST below zero or above the
/// total means that the lines are wrong; the server then books none.
pub fn gst(lines: &[GstLine], mode: TaxMode, total_micro: i64) -> i64 {
    let taxed = || lines.iter().filter(|l| l.gst_bp > 0).map(|l| (BigInt::from(l.value_micro) - l.share_micro, l.gst_bp));
    let (n, d) = match mode {
        TaxMode::None => return 0,
        TaxMode::Exclusive => (taxed().map(|(net, bp)| net * bp).sum::<BigInt>(), BigInt::from(10_000)),
        // net - net / (1 + bp / 10^4) = net x bp / (10^4 + bp), over one denominator
        TaxMode::Inclusive => {
            let d = taxed().fold(BigInt::from(1), |d, (_, bp)| d.lcm(&BigInt::from(10_000 + bp as i64)));
            (taxed().map(|(net, bp)| net * bp * (&d / (10_000 + bp as i64))).fold(BigInt::zero(), |a, b| a + b), d)
        }
    };
    let g = round_big(&n, &(d * PAISA));
    if g < 0 || g as i128 * PAISA > total_micro as i128 { 0 } else { g }
}

/// The rows of a period, added up exactly. Add those of the days wanted that count ([`counts`]).
#[derive(Clone, Debug, Default)]
pub struct Period {
    sales: i128,
    sales_gst: i128,
    /// Costs in 10^-12 rupee: quantity x price.
    cost: i128,
    returns: i128,
    returns_gst: i128,
    returns_cost: i128,
    expenses: i128,
}

/// Paise, each rounded once from the exact sums. So `gross_profit` can be a paisa off
/// `revenue_net - cogs`, as on the server.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Pl {
    pub revenue_net: i64,
    pub output_gst: i64,
    pub cogs: i64,
    pub returns_total: i64,
    pub expenses: i64,
    pub gross_profit: i64,
    pub net_profit: i64,
}

impl Period {
    /// `cogs_micro`: the saved `totalCogs`, nothing else. `gst`: from [`gst`], paise.
    pub fn sale(&mut self, total_micro: i64, cogs_micro: i64, gst: i64) {
        self.sales += total_micro as i128;
        self.cost += cogs_micro as i128 * 1_000_000;
        self.sales_gst += gst as i128 * PAISA;
    }

    /// `cost_lines`: quantity and saved `cost_price` of each line, both in millionths.
    pub fn returned(&mut self, total_micro: i64, cost_lines: impl IntoIterator<Item = (i64, i64)>, gst: i64) {
        self.returns += total_micro as i128;
        self.returns_cost += cost_lines.into_iter().map(|(q, c)| q as i128 * c as i128).sum::<i128>();
        self.returns_gst += gst as i128 * PAISA;
    }

    /// Not one with `exclude_from_pl`.
    pub fn expense(&mut self, amount_micro: i64) {
        self.expenses += amount_micro as i128;
    }

    pub fn pl(&self) -> Pl {
        const E6: i128 = 1_000_000;
        let paise = |e12: i128| round_div(e12, PAISA * E6);
        let revenue = (self.sales - self.sales_gst - (self.returns - self.returns_gst)) * E6;
        let cost = self.cost - self.returns_cost;
        let expenses = self.expenses * E6;
        Pl {
            revenue_net: paise(revenue),
            output_gst: paise((self.sales_gst - self.returns_gst) * E6),
            cogs: paise(cost),
            returns_total: paise(self.returns * E6),
            expenses: paise(expenses),
            gross_profit: paise(revenue - cost),
            net_profit: paise(revenue - cost - expenses),
        }
    }
}

/// (year, month, day)
pub type Date = (i32, u32, u32);

fn number(s: &str) -> Option<u32> {
    (!s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse().ok())?
}

/// The day that a saved `date` text begins with. None: it is no day, and the server's P&L fails
/// for every range (it casts the text), so no figure may be shown either.
pub fn written_day(s: &str) -> Option<Date> {
    let (day, rest) = (s.get(..10)?, s.get(10..)?);
    let b = day.as_bytes();
    let (y, m, d) = (number(&day[..4])?, number(day.get(5..7)?)?, number(day.get(8..)?)?);
    let last = match m {
        4 | 6 | 9 | 11 => 30,
        2 if y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) => 29,
        2 => 28,
        _ => 31,
    };
    let real = b[4] == b'-' && b[7] == b'-' && y > 0 && (1..=12).contains(&m) && (1..=last).contains(&d);
    (real && (rest.is_empty() || rest.starts_with(['T', ' ']))).then_some((y as i32, m, d))
}

/// The Dashboard's day of a saved `date` text: with a zone (`Z`, `+05:30`, `+0530`, `-08`) the day
/// it was in India at that moment, else the day as written. None: no day.
pub fn india_day(s: &str) -> Option<Date> {
    let written = written_day(s)?;
    let Some(time) = s.get(11..) else { return Some(written) };
    let hm = |t: &str| Some((number(t.get(..2)?)?, number(t.get(3..5)?)?)).filter(|_| t.as_bytes()[2] == b':');
    let Some((h, min)) = hm(time) else { return Some(written) };
    let after = &time[5..];
    // where the zone begins
    let (clock, east) = if let Some(c) = after.strip_suffix('Z') {
        (c, 0)
    } else if let Some(i) = after.rfind(['+', '-']) {
        let zone = after[i + 1..].replacen(':', "", 1);
        let n = number(&zone).filter(|_| (zone.len() == 2 && after.len() == i + 3) || zone.len() == 4);
        let Some(n) = n else { return Some(written) };
        let minutes = if zone.len() == 2 { n * 60 } else { n / 100 * 60 + n % 100 } as i64;
        (&after[..i], if after.as_bytes()[i] == b'-' { -minutes } else { minutes })
    } else {
        return Some(written);
    };
    // ":ss" and a fraction; the seconds do not move the minute
    let clock = clock.trim_end();
    let seconds = clock.is_empty() || (clock.starts_with(':') && number(clock.get(1..3)?).is_some_and(|s| s < 60) && (clock.len() == 3 || clock[3..].strip_prefix('.').is_some_and(|f| number(f).is_some())));
    if h > 23 || min > 59 || !seconds {
        return None; // the server cannot read it
    }
    let at = Stamp::from_unix(Stamp::civil(written.0, written.1, written.2, h, min, east).unix, 330);
    Some((at.year, at.month, at.day))
}

/// Is this a product that is kept in stock?
pub fn stocked(product_type: Option<&str>) -> bool {
    !matches!(product_type.unwrap_or("").to_uppercase().as_str(), "RAW" | "SERVICE")
}

/// At or under this many (millionths) it is to be bought again.
pub fn level(low_stock_threshold: Option<i64>, min_stock: Option<i64>) -> i64 {
    low_stock_threshold.or(min_stock).unwrap_or(10_000_000)
}

/// The Dashboard's "low stock": low or out. `places`: the quantity at each of its places (rows of
/// `inventory_balances`, whatever their `deleted_at`); if there are none, `own` counts.
pub fn needs_restock(places: &[i64], own: i64, level: i64) -> bool {
    let q = if places.is_empty() { own as i128 } else { places.iter().map(|q| *q as i128).sum() };
    q <= level as i128
}

/// The Inventory page's "low stock": low, and still on the shelf.
pub fn low_on_shelf(own: i64, level: i64) -> bool {
    own > 0 && own <= level
}

#[cfg(test)]
mod tests {
    use super::*;

    const R: i64 = 1_000_000;

    fn line(value_micro: i64, share_micro: i64, gst_bp: u32) -> GstLine {
        GstLine { value_micro, share_micro, gst_bp }
    }

    #[test]
    fn shares_of_the_discount() {
        // 100 on 200 + 100: 66.67 and the rest
        assert_eq!(discount_shares(&[200 * R, 100 * R], 100 * R), [66_670_000, 33_330_000]);
        assert_eq!(discount_shares(&[200 * R, 100 * R], 500 * R), [200 * R, 100 * R], "never more than the goods");
        assert_eq!(discount_shares(&[200 * R, 100 * R], -5), [0, 0]);
        assert_eq!(discount_shares(&[200 * R], 4_999), [0], "less than half a paisa");
        assert_eq!(discount_shares(&[0, 0], R), [0, 0]);
        assert_eq!(discount_shares(&[], R), Vec::<i64>::new());
    }

    #[test]
    fn gst_in_a_bill() {
        use TaxMode::*;
        assert_eq!(gst(&[line(200 * R, 66_670_000, 1800), line(100 * R, 33_330_000, 500)], Exclusive, 300 * R), 2400 + 333, "133.33 x 18% + 66.67 x 5% = 27.3329");
        assert_eq!(gst(&[line(118 * R, 0, 1800)], Inclusive, 118 * R), 1800);
        assert_eq!(gst(&[line(118 * R, 0, 1800)], None, 118 * R), 0);
        assert_eq!(gst(&[line(100 * R, 0, 1800)], Exclusive, 17 * R), 0, "more GST than the bill: none");
        assert_eq!(gst(&[line(-100 * R, 0, 1800)], Exclusive, 100 * R), 0);
        assert_eq!((tax_mode(Option::None), tax_mode(Some("inclusive")), tax_mode(Some("x"))), (Exclusive, Inclusive, Exclusive));
        assert_eq!((rate_bp(18 * R), rate_bp(250_000), rate_bp(-1), rate_bp(1)), (Some(1800), Some(25), Some(0), Option::None));
    }

    #[test]
    fn profit_and_loss() {
        let mut p = Period::default();
        p.sale(1180 * R, 700 * R, 18_000);
        p.sale(500 * R, 0, 0);
        p.returned(118 * R, [(R, 70 * R)], 1_800);
        p.expense(50 * R + 5_000);
        assert_eq!(p.pl(), Pl { revenue_net: 140_000, output_gst: 16_200, cogs: 63_000, returns_total: 11_800, expenses: 5_001, gross_profit: 77_000, net_profit: 72_000 }, "719.995 is 720.00");
        assert_eq!(Period::default().pl(), Pl::default());
    }

    #[test]
    fn what_counts() {
        assert!(counts(None, Some("COMPLETED"), Some("PAID")) && counts(None, None, None));
        assert!(!counts(Some("2026-12-01"), None, None) && !counts(None, Some("Voided"), None) && !counts(None, None, Some("refunded")));
    }

    #[test]
    fn the_day_of_a_row() {
        let d = Some((2026, 12, 24));
        for (s, written, india) in [
            ("2026-12-24", d, d),
            ("2026-12-24T19:00:00.000Z", d, Some((2026, 12, 25))),
            ("2026-12-24 18:29:59.9+00", d, d),
            ("2026-12-24T18:30Z", d, Some((2026, 12, 25))),
            ("2026-12-24T00:10:00+05:30", d, d),
            ("2026-12-24T00:10:00+0800", d, Some((2026, 12, 23))),
            ("2026-12-31T20:00:00-04:00", Some((2026, 12, 31)), Some((2027, 1, 1))),
            ("2026-12-24T23:59:00", d, d),
            ("2026-12-24T25:00:00Z", d, None),
            ("2026-02-29", None, None),
            ("2028-02-29", Some((2028, 2, 29)), Some((2028, 2, 29))),
            ("24/12/2026", None, None),
            ("", None, None),
            ("ഇന്ന് 2026-12-24", None, None),
        ] {
            assert_eq!((written_day(s), india_day(s)), (written, india), "{s}");
        }
    }

    #[test]
    fn stock_that_is_low() {
        assert_eq!((level(Some(0), Some(5)), level(None, Some(5)), level(None, None)), (0, 5, 10 * R));
        assert!(needs_restock(&[], 10 * R, 10 * R) && needs_restock(&[0], 50 * R, 10 * R) && !needs_restock(&[6 * R, 5 * R], 0, 10 * R));
        assert!(low_on_shelf(1, 10) && !low_on_shelf(0, 10) && !low_on_shelf(11, 10));
        assert!(stocked(None) && stocked(Some("")) && !stocked(Some("service")));
    }
}
