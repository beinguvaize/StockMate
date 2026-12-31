//! Price labels with a barcode, on a roll or on an A4 sheet of stickers, as a PDF at the exact size.
//!
//! The sizes are those of the web (`src/lib/labelPrint.js`). Different from there:
//! * The bars are a whole number of the printer's dots wide and begin on a dot. Otherwise a printer
//!   with few dots makes some bars thicker than others, and the scanner has trouble.
//! * What does not fit is told in `problems`, and a barcode that would be too fine to scan is left out.
//! * "MRP" is only printed for a price that the caller says IS the MRP.
//! * A price is never cut: it is made smaller, and if that is not enough the label is not printed.
//!
//! Who may see or print a price is not known here. The screen that calls this has to ask, and has to
//! be tested for it.

use crate::barcode::Barcode;
use crate::invoice::{letters, text_of, Pdf};
use crate::world::{width, Page};
use bookledger_core::money::INR;
use serde_json::{json, Value};
use typst_layout::PagedDocument;

/// One printed page: a piece of the roll, or a sheet. In thousandths of a millimetre.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Sheet {
    pub page: (i64, i64),
    pub label: (i64, i64),
    pub cols: usize,
    pub rows: usize,
    pub gap: (i64, i64),
    /// Left and above the first label.
    pub margin: (i64, i64),
}

impl Sheet {
    /// The web's sizes, by their names there.
    pub fn named(id: &str) -> Option<Sheet> {
        let s = |page, label, cols, rows, gap, margin| Some(Sheet { page, label, cols, rows, gap, margin });
        match id {
            "T38x2" => s((78_000, 25_000), (38_000, 25_000), 2, 1, (2_000, 0), (0, 0)),
            "T38" => s((38_000, 25_000), (38_000, 25_000), 1, 1, (0, 0), (0, 0)),
            "T50" => s((50_000, 25_000), (50_000, 25_000), 1, 1, (0, 0), (0, 0)),
            "A4_65" => s((210_000, 297_000), (38_100, 21_200), 5, 13, (2_500, 0), (4_700, 10_700)),
            "A4_40" => s((210_000, 297_000), (52_500, 29_700), 4, 10, (0, 0), (0, 0)),
            "A4_24" => s((210_000, 297_000), (70_000, 37_100), 3, 8, (0, 0), (0, 0)),
            _ => None,
        }
    }
    pub const NAMES: [&'static str; 6] = ["T38x2", "T38", "T50", "A4_65", "A4_40", "A4_24"];

    /// Why labels of this size cannot be printed, for one that was typed in.
    pub fn fault(&self) -> Option<String> {
        let all = |n: usize, label: i64, gap: i64, margin: i64| margin + label * n as i64 + gap * (n as i64 - 1);
        let sizes = [self.page.0, self.page.1, self.label.0, self.label.1];
        if sizes.iter().any(|s| !(1..=1_000_000).contains(s)) || !(1..=100).contains(&self.cols) || !(1..=100).contains(&self.rows) || [self.gap.0, self.gap.1, self.margin.0, self.margin.1].iter().any(|s| !(0..=1_000_000).contains(s)) {
            return Some("One of the sizes is missing or not possible.".into());
        }
        if self.label.0 < 15_000 || self.label.1 < 8_000 {
            return Some("A label must be at least 15 mm wide and 8 mm high.".into());
        }
        let (w, h) = (all(self.cols, self.label.0, self.gap.0, self.margin.0), all(self.rows, self.label.1, self.gap.1, self.margin.1));
        // the web's own A4_24 is 0.2 mm short of the page, its A4_65 fills it; half a millimetre is nothing
        if w > self.page.0 + 500 || h > self.page.1 + 500 {
            return Some(format!("The labels need {} x {} mm, the page has {} x {} mm.", mm(w), mm(h), mm(self.page.0), mm(self.page.1)));
        }
        None
    }

    pub fn per_page(&self) -> usize {
        self.cols * self.rows
    }
}

fn mm(um: i64) -> String {
    format!("{:.1}", um as f64 / 1000.0)
}

/// How one line of a label looks.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Look {
    pub on: bool,
    /// Points, [`SIZES`] at most.
    pub size: f64,
    pub bold: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Looks {
    pub shop: Look,
    pub name: Look,
    pub code: Look,
    pub price: Look,
    /// "Incl. of all taxes": only under a price that includes them.
    pub tax: Look,
}

impl Default for Looks {
    /// As the web begins.
    fn default() -> Looks {
        let look = |on, size, bold| Look { on, size, bold };
        Looks { shop: look(true, 6.0, true), name: look(true, 7.0, true), code: look(false, 5.0, false), price: look(true, 8.0, true), tax: look(true, 4.5, false) }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Price {
    /// The maximum retail price as the maker or importer declares it: a legal figure.
    Mrp(i64),
    /// What the shop asks. Printed without the word MRP.
    Ours { paise: i64, with_tax: bool },
}

#[derive(Clone, Debug, Default)]
pub struct Label {
    pub name: String,
    /// The shop's own code (SKU).
    pub code: String,
    /// "" = none.
    pub barcode: String,
    pub price: Option<Price>,
    pub copies: usize,
}

#[derive(Clone, Debug)]
pub struct Job {
    pub shop: String,
    pub sheet: Sheet,
    pub looks: Looks,
    /// Dots per inch: 203 or 300 for a label printer, 600 for a laser printer.
    pub dpi: u32,
    /// Moves everything to the right and down (or, below 0, to the left and up), in thousandths of a
    /// millimetre: for a printer that does not begin at the edge.
    pub shift: (i64, i64),
    /// Labels already used on the first sheet.
    pub skip: usize,
}

/// The smallest and the biggest letters, as the web offers them.
pub const SIZES: (f64, f64) = (3.0, 14.0);
/// A price that is too wide gets smaller, down to this. Below it nobody reads it at the shelf.
const PRICE_FLOOR: f64 = 5.0;
/// More would be a slip of the finger, and minutes of work.
pub const MOST: usize = 10_000;
/// Of one module. Finer ones do not scan well from paper; thicker ones than the standard's 0.33 are not needed.
const FINEST: f64 = 190.0;
const THICKEST: f64 = 340.0;
/// A point, in thousandths of a millimetre.
const POINT: f64 = 25_400.0 / 72.0;

/// How high a line of this text is. Malayalam and Hindi letters reach further down.
fn high(text: &str, size: f64) -> f64 {
    size * POINT * if text.chars().any(|c| ('\u{900}'..'\u{e00}').contains(&c)) { 1.5 } else { 1.3 }
}

const PAD: (f64, f64) = (1_000.0, 800.0);
const LOWEST_BARS: f64 = 4_000.0;
const HIGHEST_BARS: f64 = 14_000.0;
const DIGITS_PT: f64 = 6.0;

struct Line {
    text: String,
    size: f64,
    bold: bool,
    /// Never cut with "…": half a price or half a number is a wrong one.
    whole: bool,
}

impl Line {
    fn high(&self) -> f64 {
        high(&self.text, self.size)
    }
    /// At most, in thousandths of a millimetre.
    fn wide(&self) -> f64 {
        self.text.chars().map(width).sum::<f64>() * self.size * POINT
    }
}

/// A name with a line break would run over what is below it.
fn one_line(text: &str) -> String {
    text.split_whitespace().map(|w| w.chars().filter(|c| !c.is_control()).collect::<String>()).filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" ")
}

fn has_break(text: &str) -> bool {
    text.trim().chars().any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
}

/// One label, laid out.
struct Drawn {
    json: Value,
    /// What is printed, from the label's left and top: (left, top, right, bottom).
    ink: (f64, f64, f64, f64),
    price: Option<(f64, f64, f64, f64)>,
}

/// Where things go in one label, from its left and top, in thousandths of a millimetre.
/// None: it cannot be printed, and `problems` says why.
fn arrange(l: &Label, job: &Job, problems: &mut Vec<String>) -> Option<Drawn> {
    let looks = &job.looks;
    let name = one_line(&l.name);
    for (what, text) in [("name", &l.name), ("code", &l.code)] {
        if has_break(text) {
            problems.push(format!("{name}: the {what} has a line break in it. It is printed in one line."));
        }
    }
    let (w, h) = (job.sheet.label.0 as f64, job.sheet.label.1 as f64);
    let (price, tax) = match l.price {
        Some(Price::Mrp(p)) => (format!("MRP ₹{}", INR.format_number(p)), true),
        Some(Price::Ours { paise, with_tax }) => (format!("₹{}", INR.format_number(paise)), with_tax),
        None => (String::new(), false),
    };
    let line = |look: Look, text: &str| Some(Line { text: one_line(text), size: look.size.clamp(SIZES.0, SIZES.1), bold: look.bold, whole: false }).filter(|t| look.on && !t.text.is_empty());
    let above = [line(looks.shop, &job.shop), line(looks.name, &l.name), line(looks.code, &l.code)];
    let mut price = line(looks.price, &price);
    if let Some(p) = &mut price {
        p.whole = true;
        let fits = p.size * ((w - 2.0 * PAD.0) / p.wide()).min(1.0);
        if fits < PRICE_FLOOR.min(p.size) {
            problems.push(format!("{name}: the price {} is too wide for this label. The label is not printed.", p.text));
            return None;
        }
        p.size = fits;
    }
    let below = [price, line(looks.tax, if tax { "Incl. of all taxes" } else { "" })];
    let height = |lines: &[Option<Line>]| lines.iter().flatten().map(Line::high).sum::<f64>();
    let texts = height(&above) + height(&below);
    let mut free = h - 2.0 * PAD.1 - texts;
    if texts > h {
        problems.push(format!("{name}: the lines are too high for the label. The label is not printed."));
        return None;
    }
    if free < 0.0 {
        problems.push(format!("{name}: the lines are too high for the label, they come very near to its edge."));
        free = 0.0;
    }

    let mut bars = None;
    if !l.barcode.is_empty() {
        let digits = high("", DIGITS_PT);
        match Barcode::new(&l.barcode) {
            None => problems.push(format!("{name}: {:?} cannot be a barcode, only plain letters and digits can.", l.barcode)),
            Some(_) if free < LOWEST_BARS + digits => problems.push(format!("{name}: no room for the barcode. Switch a line off or make it smaller.")),
            Some(b) => {
                let dot = 25_400.0 / f64::from(job.dpi.clamp(100, 2_400));
                let (left, right) = b.quiet();
                let room = w / f64::from(b.modules() + left + right);
                let dots = (room.min(THICKEST) / dot).floor();
                if dots * dot < FINEST {
                    problems.push(format!("{name}: the barcode {} is too long for this label and is left out.", l.barcode));
                } else {
                    let tall = (free - digits).min(HIGHEST_BARS);
                    // the empty space counts too, or the bars could come too near to the edge
                    let x = (w - f64::from(b.modules() + left + right) * dots * dot) / 2.0 + f64::from(left) * dots * dot;
                    bars = Some((b, dots * dot, dot, x, tall, digits));
                }
            }
        }
    }

    // all of it in the middle of the label
    let used = texts + bars.as_ref().map_or(0.0, |b| b.4 + b.5);
    let mut y = (h - used) / 2.0;
    let mut lines = Vec::new();
    let mut ink = (w, y, 0.0_f64, y + used);
    let room = w - 2.0 * PAD.0;
    let mut put = |t: &Line, y: &mut f64| {
        lines.push(json!({"text": t.text, "size": t.size, "bold": t.bold, "whole": t.whole, "y": *y}));
        let from = (w - t.wide().min(room)) / 2.0;
        // the figures themselves are not as high as their line
        let em = t.size * POINT;
        let at = (from, *y + 0.2 * em, w - from, *y + 1.1 * em);
        ink = (ink.0.min(at.0), ink.1, ink.2.max(at.2), ink.3);
        *y += t.high();
        at
    };
    above.iter().flatten().for_each(|t| {
        put(t, &mut y);
    });
    let mut code = Value::Null;
    if let Some((b, module, dot, x, tall, _)) = &bars {
        let mut at = 0u32;
        let mut runs = Vec::new();
        for (i, width) in b.widths.iter().enumerate() {
            if i % 2 == 0 {
                runs.push(json!([at, width]));
            }
            at += u32::from(*width);
        }
        code = json!({"runs": runs, "module": module, "dot": dot, "x": x, "y": y, "high": tall});
        y += tall;
        put(&Line { text: b.value.clone(), size: DIGITS_PT, bold: false, whole: true }, &mut y);
    }
    let price = below[0].as_ref().map(|t| put(t, &mut y));
    below[1].iter().for_each(|t| {
        put(t, &mut y);
    });
    if let Some((b, module, _, x, ..)) = &bars {
        ink = (ink.0.min(*x), ink.1, ink.2.max(x + f64::from(b.modules()) * module), ink.3);
    }
    Some(Drawn { json: json!({"lines": lines, "bars": code}), ink, price })
}

/// Does the shift for the printer push something over the edge of the paper? Err: a price.
fn shifted_off(labels: &[Label], drawn: &[Option<Drawn>], order: &[Option<usize>], job: &Job, problems: &mut Vec<String>) -> Result<(), String> {
    if job.shift == (0, 0) {
        return Ok(());
    }
    let s = &job.sheet;
    let mut told = vec![false; labels.len()];
    for (i, which) in order.iter().enumerate().filter_map(|(i, w)| Some((i % s.per_page(), (*w)?))) {
        let Some(d) = &drawn[which] else { continue };
        let x = (s.margin.0 + job.shift.0 + (i % s.cols) as i64 * (s.label.0 + s.gap.0)) as f64;
        let y = (s.margin.1 + job.shift.1 + (i / s.cols) as i64 * (s.label.1 + s.gap.1)) as f64;
        let off = |b: (f64, f64, f64, f64)| x + b.0 < 0.0 || y + b.1 < 0.0 || x + b.2 > s.page.0 as f64 || y + b.3 > s.page.1 as f64;
        let name = one_line(&labels[which].name);
        if d.price.is_some_and(off) {
            return Err(format!("{name}: the shift for the printer pushes the price over the edge of the paper. Nothing was made. Choose a smaller shift."));
        }
        if off(d.ink) && !std::mem::replace(&mut told[which], true) {
            problems.push(format!("{name}: the shift for the printer pushes a part of the label over the edge of the paper."));
        }
    }
    Ok(())
}

/// All labels, page by page, each as often as its `copies`. One that cannot be printed as it should be
/// is left out and named in `problems`; Err if none is left.
pub fn pdf(labels: &[Label], job: &Job) -> Result<Pdf, String> {
    if let Some(why) = job.sheet.fault() {
        return Err(why);
    }
    let count = labels.iter().fold(0usize, |n, l| n.saturating_add(l.copies));
    if count == 0 {
        return Err("There is no label to print.".into());
    }
    if count > MOST {
        return Err(format!("{count} labels are too many at once, {MOST} is the most."));
    }
    let mut problems = Vec::new();
    if has_break(&job.shop) {
        problems.push("The shop's name has a line break in it. It is printed in one line.".into());
    }
    let drawn: Vec<Option<Drawn>> = labels.iter().map(|l| if l.copies == 0 { None } else { arrange(l, job, &mut problems) }).collect();
    if drawn.iter().all(Option::is_none) {
        return Err(problems.join(" "));
    }
    let used = job.skip % job.sheet.per_page();
    let order: Vec<Option<usize>> = std::iter::repeat_n(None, used).chain(labels.iter().enumerate().filter(|(i, _)| drawn[*i].is_some()).flat_map(|(i, l)| std::iter::repeat_n(Some(i), l.copies))).collect();
    shifted_off(labels, &drawn, &order, job, &mut problems)?;
    let s = &job.sheet;
    let d = json!({
        "page": [s.page.0, s.page.1], "label": [s.label.0, s.label.1], "cols": s.cols, "gap": [s.gap.0, s.gap.1],
        "margin": [s.margin.0 + job.shift.0, s.margin.1 + job.shift.1], "labels": drawn.into_iter().map(|d| d.map_or(Value::Null, |d| d.json)).collect::<Vec<_>>(),
        "pages": order.chunks(s.per_page()).collect::<Vec<_>>(), "pad": PAD.0,
    });
    make(d, problems)
}

/// One label (or sheet) with a frame at the edge of each and a cross in the middle, to see how far
/// the printer is off.
pub fn test_page(job: &Job) -> Result<Pdf, String> {
    if let Some(why) = job.sheet.fault() {
        return Err(why);
    }
    let s = &job.sheet;
    let d = json!({
        "page": [s.page.0, s.page.1], "label": [s.label.0, s.label.1], "cols": s.cols, "gap": [s.gap.0, s.gap.1],
        "margin": [s.margin.0 + job.shift.0, s.margin.1 + job.shift.1], "labels": [Value::Null],
        "pages": [vec![0; s.per_page()]], "pad": PAD.0, "test": format!("{} x {} mm", mm(s.label.0), mm(s.label.1)),
    });
    make(d, Vec::new())
}

fn make(d: Value, mut problems: Vec<String>) -> Result<Pdf, String> {
    let mut unknown = Vec::new();
    letters(&d, &mut unknown);
    unknown.sort();
    unknown.dedup();
    if !unknown.is_empty() {
        problems.push(format!("No font here has these letters: {}", unknown.iter().take(20).map(char::to_string).collect::<Vec<_>>().join(" ")));
    }
    let page = Page::new(include_str!("labels.typ"), vec![("/d.json", d.to_string().into_bytes())]);
    let made = typst::compile::<PagedDocument>(&page);
    typst::comemo::evict(4);
    let words = |e: &[typst::diag::SourceDiagnostic]| e.iter().map(|e| e.message.to_string()).collect::<Vec<_>>().join("; ");
    let doc = made.output.map_err(|e| words(&e))?;
    let bytes = typst_pdf::pdf(&doc, &typst_pdf::PdfOptions::default()).map_err(|e| words(&e))?;
    Ok(Pdf { bytes, pages: doc.pages().len(), text: doc.pages().iter().map(|p| text_of(&p.frame)).collect(), problems, doc })
}
