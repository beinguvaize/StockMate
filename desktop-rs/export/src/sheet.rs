//! Tables for Excel (.xlsx) and as CSV.

use crate::{decimal, Day};
use rust_xlsxwriter::{ExcelDateTime, Format, Workbook, Worksheet, XlsxError};

#[derive(Clone, Debug, PartialEq)]
pub enum Cell {
    Empty,
    Text(String),
    Count(i64),
    /// Paise.
    Money(i64),
    /// Millionths: a quantity, a rate, a percentage. Shown with as many places as it has.
    Micro(i64),
    Day(Day),
}

#[derive(Clone, Debug)]
pub struct Column {
    pub title: String,
    /// In letters; 0 = by the title.
    pub width: u16,
}

#[derive(Clone, Debug, Default)]
pub struct Sheet {
    pub name: String,
    pub columns: Vec<Column>,
    pub rows: Vec<Vec<Cell>>,
    /// The last row, in bold. As settled by the caller.
    pub total: Option<Vec<Cell>>,
}

/// Rows of an .xlsx sheet, and letters in a cell.
const ROWS: usize = 1_048_576;
const LETTERS: usize = 32_767;
/// Excel keeps 15 digits of a number. Beyond that it would change it without a word.
const DIGITS: u64 = 999_999_999_999_999;

/// The rupee way: 12,34,567.00. Below zero Excel has no more room for rules: -1,234,567.00.
const MONEY: &str = "[>=10000000]##\\,##\\,##\\,##0.00;[>=100000]##\\,##\\,##0.00;##,##0.00";

fn check(s: &Sheet) -> Result<(), String> {
    let wide = |r: &Vec<Cell>| r.len() != s.columns.len();
    if s.columns.is_empty() || s.columns.len() > 16_384 || s.rows.iter().chain(&s.total).any(wide) {
        return Err(format!("{}: the rows and the columns do not agree.", s.name));
    }
    if s.rows.len() + 2 > ROWS {
        return Err(format!("{}: {} rows are too many for one Excel sheet. Choose a shorter time.", s.name, s.rows.len()));
    }
    for (n, c) in s.rows.iter().chain(&s.total).enumerate().flat_map(|(n, r)| r.iter().map(move |c| (n, c))) {
        let why = match c {
            Cell::Text(t) if t.chars().map(char::len_utf16).sum::<usize>() > LETTERS => "a text is too long for Excel",
            Cell::Count(i) | Cell::Money(i) | Cell::Micro(i) if i.unsigned_abs() > DIGITS => "a number has more digits than Excel keeps",
            Cell::Day(d) if !d.exists() => "a date does not exist",
            _ => continue,
        };
        return Err(format!("{}, row {}: {why}.", s.name, n + 2));
    }
    Ok(())
}

/// Excel takes neither every name nor the same one twice.
fn names(sheets: &[Sheet]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for (i, s) in sheets.iter().enumerate() {
        let clean: String = s.name.chars().map(|c| if "[]:*?/\\".contains(c) || c.is_control() { ' ' } else { c }).collect();
        let clean = clean.trim().trim_matches('\'').trim();
        let base = if clean.is_empty() || clean.eq_ignore_ascii_case("history") { format!("Sheet{}", i + 1) } else { clean.to_string() };
        let mut name = cut(&base, 31);
        let mut n = 2;
        while out.iter().any(|o| o.to_lowercase() == name.to_lowercase()) {
            let end = format!(" ({n})");
            name = cut(&base, 31 - end.len()) + &end;
            n += 1;
        }
        out.push(name);
    }
    out
}

/// The first `most` letters, as Excel counts them.
fn cut(s: &str, most: usize) -> String {
    let mut n = 0;
    let out: String = s.chars().take_while(|c| { n += c.len_utf16(); n <= most }).collect();
    out.trim_end().trim_end_matches('\'').to_string()
}

/// One file with all the sheets.
pub fn xlsx(sheets: &[Sheet]) -> Result<Vec<u8>, String> {
    if sheets.is_empty() {
        return Err("There is nothing to export.".into());
    }
    sheets.iter().try_for_each(check)?;
    let mut book = Workbook::new();
    for (s, name) in sheets.iter().zip(names(sheets)) {
        write(book.add_worksheet(), s, &name).map_err(|e| format!("{name}: {e}"))?;
    }
    book.save_to_buffer().map_err(|e| e.to_string())
}

fn write(w: &mut Worksheet, s: &Sheet, name: &str) -> Result<(), XlsxError> {
    w.set_name(name)?;
    let head = Format::new().set_bold();
    for (c, col) in s.columns.iter().enumerate() {
        w.write_string_with_format(0, c as u16, &col.title, &head)?;
        let width = if col.width > 0 { usize::from(col.width) } else { (col.title.chars().count() + 2).max(12) };
        w.set_column_width(c as u16, width.min(255) as f64)?;
    }
    w.set_freeze_panes(1, 0)?;
    let looks = |bold: bool| {
        let f = |code: &str| if bold { Format::new().set_num_format(code).set_bold() } else { Format::new().set_num_format(code) };
        // text as text: a barcode keeps its zeros, "=1+1" is no formula, and it stays so if it is edited
        [f("@"), f("0"), f(MONEY), f("0.######"), f("dd-mm-yyyy"), f("General")]
    };
    let (plain, bold) = (looks(false), looks(true));
    let rows = s.rows.iter().map(|r| (r, &plain)).chain(s.total.iter().map(|r| (r, &bold)));
    for (n, (row, look)) in rows.enumerate() {
        let r = n as u32 + 1;
        for (c, cell) in row.iter().enumerate() {
            let c = c as u16;
            match cell {
                Cell::Empty => continue,
                Cell::Text(t) if t.is_empty() => continue,
                Cell::Text(t) => w.write_string_with_format(r, c, t, &look[0])?,
                Cell::Count(i) => w.write_number_with_format(r, c, *i as f64, &look[1])?,
                Cell::Money(p) => w.write_number_with_format(r, c, *p as f64 / 100.0, &look[2])?,
                // a whole number would show as "5." with places in the format
                Cell::Micro(m) => w.write_number_with_format(r, c, *m as f64 / 1e6, &look[if m % 1_000_000 == 0 { 5 } else { 3 }])?,
                Cell::Day(d) => w.write_datetime_with_format(r, c, ExcelDateTime::from_ymd(d.year as u16, d.month as u8, d.day as u8)?, &look[4])?,
            };
        }
    }
    Ok(())
}

/// One sheet as CSV, as the web writes it: with the mark that makes Excel read it as UTF-8. Different
/// from there: every text that could be a formula is made harmless, and control signs are left out.
pub fn csv(s: &Sheet) -> Result<Vec<u8>, String> {
    check(s)?;
    let line = |cells: Vec<String>| cells.join(",") + "\n";
    let mut out = String::from("\u{feff}");
    out += &line(s.columns.iter().map(|c| quoted(&c.title)).collect());
    for r in s.rows.iter().chain(&s.total) {
        out += &line(r.iter().map(csv_cell).collect());
    }
    Ok(out.into_bytes())
}

fn csv_cell(c: &Cell) -> String {
    match c {
        Cell::Empty => String::new(),
        Cell::Text(t) => quoted(t),
        Cell::Count(i) => i.to_string(),
        Cell::Money(p) => decimal(*p, 2),
        Cell::Micro(m) => decimal(*m, 6).trim_end_matches('0').trim_end_matches('.').to_string(),
        Cell::Day(d) => d.text(),
    }
}

/// Excel runs a text in a CSV that begins like a formula. A customer can call themselves that, so it
/// gets a ' in front. So does a phone number (+91 ...), which Excel would make a sum or a number of;
/// a "-" alone stays. Only texts: a figure below zero comes from a number cell and stays a number.
fn quoted(t: &str) -> String {
    let t: String = t.replace("\r\n", "\n").replace('\r', "\n").chars().filter(|c| !c.is_control() || matches!(c, '\n' | '\t')).collect();
    // signs that nobody sees do not hide the first one
    let seen = t.trim_matches(|c: char| c.is_whitespace() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{2060}' | '\u{feff}'));
    let formula = match seen.chars().next() {
        Some('=' | '@' | '＝' | '＠') => true,
        Some('+' | '-' | '＋' | '－') => seen.chars().nth(1).is_some(),
        _ => false,
    };
    let t = if formula { format!("'{t}") } else { t };
    if t.contains([',', '"', '\n', '\r']) || t.trim() != t { format!("\"{}\"", t.replace('"', "\"\"")) } else { t }
}

/// "sales-register-2026-12-24"
pub fn file_name(title: &str, made: Day) -> String {
    format!("{}-{}", crate::slug(title), made.text())
}
