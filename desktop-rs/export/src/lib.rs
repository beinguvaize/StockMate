//! Files for other programs: a report for Excel ([`sheet`]), the books for Tally ([`tally`]).
//!
//! No figure is worked out here: the caller hands over settled ones, in paise and millionths. Tally
//! is the one exception, where the parts of a bill are added up, to refuse a bill whose parts and
//! total do not agree.
//!
//! Who may see what is not known here: everything handed over is written. The screen that calls this
//! has to ask for the right to the report (cost, profit, other people's sales), and has to be tested
//! for it.

pub mod sheet;
pub mod tally;

/// A plain day, checked by whoever makes it and once more here.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Day {
    pub year: i32,
    pub month: u32,
    pub day: u32,
}

impl Day {
    pub fn exists(self) -> bool {
        let leap = self.year % 4 == 0 && (self.year % 100 != 0 || self.year % 400 == 0);
        let last = match self.month {
            4 | 6 | 9 | 11 => 30,
            2 if leap => 29,
            2 => 28,
            _ => 31,
        };
        (1900..=9999).contains(&self.year) && (1..=12).contains(&self.month) && (1..=last).contains(&self.day)
    }

    /// "2026-12-24"
    pub fn text(self) -> String {
        format!("{:04}-{:02}-{:02}", self.year, self.month, self.day)
    }
}

/// `n` with `places` decimals, from a whole number of the smallest part: 123456, 2 = "1234.56".
pub(crate) fn decimal(n: i64, places: u32) -> String {
    let unit = 10u64.pow(places);
    let a = n.unsigned_abs();
    format!("{}{}.{:0w$}", if n < 0 { "-" } else { "" }, a / unit, a % unit, w = places as usize)
}

/// A part of a file name: small letters, digits and "-".
pub(crate) fn slug(name: &str) -> String {
    let mut s = String::new();
    for c in name.to_lowercase().chars() {
        if c.is_ascii_alphanumeric() {
            s.push(c);
        } else if !s.is_empty() && !s.ends_with('-') {
            s.push('-');
        }
    }
    let s = s.trim_end_matches('-');
    if s.is_empty() { "shop".into() } else { s.into() }
}
