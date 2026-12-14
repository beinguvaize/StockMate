//! Money: integer minor units only (paise for INR, fils for KWD). No floats anywhere.
//!
//! One `Currency` config decides the symbol, the number of decimals, the digit grouping
//! and the cash notes. One `TaxConfig` decides the tax name and whether the tax is shown
//! split in two (India: CGST + SGST). Default: INR + GST.
//!
//! All rounding goes through [`round_div`]. Nothing else in the till rounds.

/// How digits are grouped left of the decimal point.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Grouping {
    /// 1,23,45,678 (India)
    Indian,
    /// 12,345,678
    Western,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Currency {
    pub code: &'static str,
    pub symbol: &'static str,
    /// Digits after the decimal point: 2 for INR/AED/SAR, 3 for KWD/BHD/OMR.
    pub decimals: u8,
    pub grouping: Grouping,
    /// Cash notes counted at open/close shift, largest first, in minor units.
    /// Anything smaller is counted as one "coins" amount.
    pub notes: &'static [i64],
}

pub const INR: Currency = Currency {
    code: "INR",
    symbol: "₹",
    decimals: 2,
    grouping: Grouping::Indian,
    notes: &[50_000, 20_000, 10_000, 5_000, 2_000, 1_000],
};

pub const AED: Currency = Currency {
    code: "AED",
    symbol: "AED ",
    decimals: 2,
    grouping: Grouping::Western,
    notes: &[100_000, 50_000, 20_000, 10_000, 5_000, 2_000, 1_000, 500],
};

pub const KWD: Currency = Currency {
    code: "KWD",
    symbol: "KD ",
    decimals: 3,
    grouping: Grouping::Western,
    notes: &[20_000, 10_000, 5_000, 1_000, 500, 250],
};

/// How tax is labelled and shown on the bill.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TaxConfig {
    /// "GST" or "VAT". Shown as data inside translated strings.
    pub label: &'static str,
    /// true: show the tax as two equal halves (CGST + SGST, intra-state India).
    pub split_in_two: bool,
}

pub const GST: TaxConfig = TaxConfig { label: "GST", split_in_two: true };
pub const VAT: TaxConfig = TaxConfig { label: "VAT", split_in_two: false };

/// THE rounding rule of the till: `n / d` rounded to the nearest integer, a half
/// rounded away from zero (so 0.5 paise -> 1 paisa, -0.5 -> -1).
///
/// RULE CHOSEN (owner, offline design decision 6, 12 Dec 2026): follow the database.
/// Postgres `ROUND(numeric, 2)` rounds a half away from zero at the paisa, on exact
/// decimals, so the till does the same on exact integers: 149.985 -> 149.99,
/// -0.315 -> -0.32. (The web rounds some x.xx5 values down because of binary floats;
/// that is a web fault, not a rule to copy.) Every line amount, tax split, discount
/// share, tax half and refund share in this crate calls this function and nothing else.
pub fn round_div(n: i128, d: i128) -> i64 {
    assert!(d > 0, "round_div needs a positive divisor");
    let q = n / d;
    let r = n % d;
    let adj = if 2 * r.abs() >= d { n.signum() } else { 0 };
    (q + adj) as i64
}

impl Currency {
    /// 10^decimals: minor units in one major unit (100 paise, 1000 fils).
    pub fn unit(&self) -> i64 {
        10i64.pow(self.decimals as u32)
    }

    /// "₹1,23,456.50", "-₹20.00", "KD 1,234.500".
    pub fn format(&self, minor: i64) -> String {
        let neg = minor < 0;
        let v = minor.unsigned_abs();
        let unit = self.unit() as u64;
        let whole = group(v / unit, self.grouping);
        let s = if self.decimals == 0 {
            format!("{}{}", self.symbol, whole)
        } else {
            format!("{}{}.{:0w$}", self.symbol, whole, v % unit, w = self.decimals as usize)
        };
        if neg {
            format!("\u{2212}{s}")
        } else {
            s
        }
    }

    /// `format` without the symbol: "1,23,456.50", "−20.00" (receipt rate and amount
    /// columns, where the web prints bare figures).
    pub fn format_number(&self, minor: i64) -> String {
        let s = self.format(minor);
        s.replacen(self.symbol, "", 1)
    }

    /// Like `format`, but drops the decimals when they are all zero ("₹500" for a note).
    pub fn format_short(&self, minor: i64) -> String {
        if minor % self.unit() == 0 {
            let whole = group(minor.unsigned_abs() / self.unit() as u64, self.grouping);
            format!("{}{}{}", if minor < 0 { "\u{2212}" } else { "" }, self.symbol, whole)
        } else {
            self.format(minor)
        }
    }

    /// Plain number without symbol, for an input box: "1,000" / "210.00" style is NOT used
    /// there; inputs show exactly what was typed. This gives the digits for a prefilled value.
    pub fn plain(&self, minor: i64) -> String {
        let unit = self.unit();
        if self.decimals == 0 {
            return format!("{}", minor);
        }
        format!("{}.{:0w$}", minor / unit, (minor % unit).abs(), w = self.decimals as usize)
    }

    /// Parses what a cashier typed ("1000", "210.5", "1,000.25") into minor units.
    /// Rejects more decimals than the currency has, signs and junk.
    pub fn parse(&self, s: &str) -> Option<i64> {
        let s: String = s.chars().filter(|c| *c != ',' && *c != ' ').collect();
        if s.is_empty() {
            return None;
        }
        let (w, f) = match s.split_once('.') {
            Some((w, f)) => (w, f),
            None => (s.as_str(), ""),
        };
        if f.len() > self.decimals as usize || !w.chars().all(|c| c.is_ascii_digit()) || !f.chars().all(|c| c.is_ascii_digit()) {
            return None;
        }
        if w.is_empty() && f.is_empty() {
            return None;
        }
        let whole: i64 = if w.is_empty() { 0 } else { w.parse().ok()? };
        let mut frac: i64 = if f.is_empty() { 0 } else { f.parse().ok()? };
        for _ in f.len()..self.decimals as usize {
            frac *= 10;
        }
        whole.checked_mul(self.unit())?.checked_add(frac)
    }

    /// True if `typed` can still grow into a valid amount (used to refuse a key press).
    pub fn accepts_typing(&self, typed: &str) -> bool {
        let mut dots = 0;
        for c in typed.chars() {
            if c == '.' {
                dots += 1;
            } else if !c.is_ascii_digit() {
                return false;
            }
        }
        if dots > 1 || (dots == 1 && self.decimals == 0) {
            return false;
        }
        match typed.split_once('.') {
            Some((w, f)) => f.len() <= self.decimals as usize && w.len() <= 9,
            None => typed.len() <= 9,
        }
    }
}

fn group(mut n: u64, g: Grouping) -> String {
    let s = n.to_string();
    if s.len() <= 3 {
        return s;
    }
    let mut parts: Vec<String> = Vec::new();
    let last3 = n % 1000;
    n /= 1000;
    parts.push(format!("{:03}", last3));
    let size = match g {
        Grouping::Indian => 100,
        Grouping::Western => 1000,
    };
    while n > 0 {
        let p = n % size;
        n /= size;
        if n > 0 {
            parts.push(format!("{:0w$}", p, w = if size == 100 { 2 } else { 3 }));
        } else {
            parts.push(p.to_string());
        }
    }
    parts.reverse();
    parts.join(",")
}

/// Splits a tax-INCLUSIVE amount into (taxable value, tax). `rate_bp` is the tax rate in
/// basis points (5% = 500). taxable = gross * 10000 / (10000 + rate), rounded once by
/// [`round_div`]; tax is the remainder, so taxable + tax == gross always.
pub fn split_inclusive(gross: i64, rate_bp: u32) -> (i64, i64) {
    let taxable = round_div(gross as i128 * 10_000, 10_000 + rate_bp as i128);
    (taxable, gross - taxable)
}

/// Shares `total` across `weights` in proportion, each share rounded by [`round_div`];
/// whatever rounding leaves over (a paisa or two) goes to the largest weight, so the
/// shares always add up to `total` exactly.
pub fn allocate(total: i64, weights: &[i64]) -> Vec<i64> {
    let sum: i128 = weights.iter().map(|w| *w as i128).sum();
    if weights.is_empty() {
        return vec![];
    }
    if sum <= 0 {
        let mut v = vec![0; weights.len()];
        v[0] = total;
        return v;
    }
    let mut shares: Vec<i64> = weights.iter().map(|w| round_div(total as i128 * *w as i128, sum)).collect();
    let diff = total - shares.iter().sum::<i64>();
    if diff != 0 {
        let (imax, _) = weights.iter().enumerate().max_by_key(|(i, w)| (**w, std::cmp::Reverse(*i))).unwrap();
        shares[imax] += diff;
    }
    shares
}

/// Splits one tax amount into two halves (CGST, SGST). The first half takes the odd
/// minor unit, as the web app does (₹105.43 -> ₹52.72 + ₹52.71).
pub fn halves(tax: i64) -> (i64, i64) {
    let a = round_div(tax as i128, 2);
    (a, tax - a)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inr_indian_grouping() {
        assert_eq!(INR.format(0), "₹0.00");
        assert_eq!(INR.format(5), "₹0.05");
        assert_eq!(INR.format(100_000), "₹1,000.00");
        assert_eq!(INR.format(12_345_650), "₹1,23,456.50");
        assert_eq!(INR.format(1_234_567_800), "₹1,23,45,678.00");
        assert_eq!(INR.format(123_456_789_00), "₹12,34,56,789.00");
        assert_eq!(INR.format(-2_000), "\u{2212}₹20.00");
        assert_eq!(INR.format_short(50_000), "₹500");
        assert_eq!(INR.format_short(50_050), "₹500.50");
        assert_eq!(INR.format_number(12_345_650), "1,23,456.50");
        assert_eq!(INR.format_number(-2_000), "\u{2212}20.00");
        assert_eq!(KWD.format_number(1_234_500), "1,234.500");
    }

    #[test]
    fn kwd_three_decimals_western_grouping() {
        assert_eq!(KWD.unit(), 1000);
        assert_eq!(KWD.format(1_234_500), "KD 1,234.500");
        assert_eq!(KWD.format(12_345_678_901), "KD 12,345,678.901");
        assert_eq!(KWD.format(5), "KD 0.005");
        assert_eq!(KWD.parse("1.25"), Some(1_250));
        assert_eq!(KWD.parse("0.005"), Some(5));
        assert_eq!(KWD.parse("0.0051"), None);
        assert!(KWD.accepts_typing("12.345"));
        assert!(!KWD.accepts_typing("12.3456"));
        assert_eq!(KWD.plain(1_250), "1.250");
    }

    #[test]
    fn aed_western() {
        assert_eq!(AED.format(123_456_789), "AED 1,234,567.89");
    }

    #[test]
    fn inr_parse() {
        assert_eq!(INR.parse("1000"), Some(100_000));
        assert_eq!(INR.parse("210.5"), Some(21_050));
        assert_eq!(INR.parse("1,000.25"), Some(100_025));
        assert_eq!(INR.parse(".5"), Some(50));
        assert_eq!(INR.parse("1.234"), None);
        assert_eq!(INR.parse("-5"), None);
        assert_eq!(INR.parse(""), None);
        assert_eq!(INR.parse("."), None);
        assert!(INR.accepts_typing("12."));
        assert!(!INR.accepts_typing("1.2.3"));
        assert!(!INR.accepts_typing("1a"));
        assert_eq!(INR.plain(21_000), "210.00");
    }

    #[test]
    fn rounding_rule_is_half_away_from_zero() {
        assert_eq!(round_div(5, 10), 1);
        assert_eq!(round_div(4, 10), 0);
        assert_eq!(round_div(15, 10), 2);
        assert_eq!(round_div(-5, 10), -1);
        assert_eq!(round_div(-4, 10), 0);
        assert_eq!(round_div(7, 2), 4);
    }

    /// The half-paisa cases from the proof's web comparison (RESULTS.md, B3): the true
    /// value ends in exactly 5 at the third decimal; the database rounds it up in size.
    #[test]
    fn half_paisa_follows_the_database() {
        // values in tenths of a paisa, divided by 10 -> paise
        assert_eq!(round_div(149_985, 10), 14_999); // 149.985 -> 149.99 (web shows 149.98)
        assert_eq!(round_div(9_225, 10), 923); // 9.225 -> 9.23
        assert_eq!(round_div(99_375, 10), 9_938); // 99.375 -> 99.38
        assert_eq!(round_div(818_962_5, 10), 818_963); // 8,189.625 -> 8,189.63
        assert_eq!(round_div(115, 10), 12); // round off 0.115 -> 0.12
        assert_eq!(round_div(15, 10), 2); // 0.015 -> 0.02
        assert_eq!(round_div(-315, 10), -32); // -0.315 -> -0.32 (away from zero)
        assert_eq!(round_div(-5, 10), -1);
        // one tenth either side of a half is ordinary rounding
        assert_eq!(round_div(149_984, 10), 14_998);
        assert_eq!(round_div(149_986, 10), 14_999);
        // 0.5 kg at ₹45.25 = ₹22.625 -> ₹22.63 (qty in thousandths x rate / 1000)
        assert_eq!(round_div(500 * 4_525, 1000), 2_263);
        // 0.333 kg at ₹10.15 = 3.37995 -> 3.38
        assert_eq!(round_div(333 * 1_015, 1000), 338);
        // big values do not overflow (i128 inside)
        assert_eq!(round_div(i64::MAX as i128 * 3, 3), i64::MAX);
    }

    #[test]
    fn inclusive_split_adds_back_up() {
        // ₹1,833.48 at 5%: taxable 1746.171.. -> 1,746.17, tax 87.31
        assert_eq!(split_inclusive(183_348, 500), (174_617, 8_731));
        // ₹118.80 at 18%: 100.678 -> 100.68
        assert_eq!(split_inclusive(11_880, 1800), (10_068, 1_812));
        assert_eq!(split_inclusive(2_772, 0), (2_772, 0));
        // ₹105 at 5% is exactly 100 + 5
        assert_eq!(split_inclusive(10_500, 500), (10_000, 500));
        for g in [1, 2, 3, 99, 101, 12_345, 99_999] {
            for r in [0, 250, 500, 1200, 1800, 2800] {
                let (t, x) = split_inclusive(g, r);
                assert_eq!(t + x, g);
            }
        }
    }

    #[test]
    fn allocation_is_exact() {
        assert_eq!(allocate(2_000, &[28_500, 64_500, 42_000]), vec![422, 956, 622]);
        assert_eq!(allocate(2_000, &[28_500, 64_500, 42_000]).iter().sum::<i64>(), 2_000);
        assert_eq!(allocate(1, &[1, 1, 1]), vec![1, 0, 0]);
        assert_eq!(allocate(100, &[1, 1, 1]).iter().sum::<i64>(), 100);
        assert_eq!(allocate(0, &[5, 5]), vec![0, 0]);
    }

    #[test]
    fn halves_give_odd_paisa_to_first() {
        assert_eq!(halves(10_543), (5_272, 5_271));
        assert_eq!(halves(10_542), (5_271, 5_271));
        assert_eq!(halves(1), (1, 0));
    }
}
