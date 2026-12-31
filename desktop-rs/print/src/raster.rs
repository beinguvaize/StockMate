//! The receipt drawn as a 1-bit picture at the printer's 203 dpi, so Malayalam and
//! Hindi names print (a thermal printer's built-in fonts have no Indian scripts).
//!
//! Text goes through the SAME stack as the till's screens: parley 0.12 (Slint 1.19.1's
//! text layout; shaping by harfrust 0.12) with the till's bundled fonts and per-script
//! fallbacks (`fonts::collection`), and swash's outline scaler (what Slint's software
//! renderer rasterises glyphs with). So a name prints exactly as it shows on screen,
//! including the one known fault of that stack: Bengali ra-phala is shaped wrongly by
//! harfrust 0.12 (proof A1), and the till bundles no Bengali font at all, so Bengali
//! names would not print correctly. Malayalam and Devanagari are shaped correctly.

use crate::receipt::{cols_for, Paper, Row, Size};
use parley::style::OverflowWrap;
use parley::{Alignment, AlignmentOptions, FontContext, FontWeight, Layout, LayoutContext, PositionedLayoutItem, StyleProperty};
use swash::scale::{Render, ScaleContext, Source};
use swash::zeno::Format;

/// A 1-bit picture: true = a black dot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bitmap {
    pub w: usize,
    pub h: usize,
    pub px: Vec<bool>,
}

impl Bitmap {
    pub fn new(w: usize, h: usize) -> Bitmap {
        Bitmap { w, h, px: vec![false; w * h] }
    }
    pub fn get(&self, x: usize, y: usize) -> bool {
        self.px[y * self.w + x]
    }
    fn set(&mut self, x: i64, y: i64) {
        if x >= 0 && y >= 0 && (x as usize) < self.w && (y as usize) < self.h {
            self.px[y as usize * self.w + x as usize] = true;
        }
    }
    /// Greyscale PNG (black dots on white), one pixel per printer dot.
    pub fn to_png(&self) -> Vec<u8> {
        let mut out = Vec::new();
        {
            let mut e = png::Encoder::new(&mut out, self.w as u32, self.h as u32);
            e.set_color(png::ColorType::Grayscale);
            e.set_depth(png::BitDepth::Eight);
            let mut wr = e.write_header().expect("png header");
            let data: Vec<u8> = self.px.iter().map(|b| if *b { 0 } else { 255 }).collect();
            wr.write_image_data(&data).expect("png data");
        }
        out
    }
}

/// Body text height in dots (the printer's Font A is 24 dots tall).
const BODY: f32 = 22.0;
const TALL: f32 = 28.0;
const LARGE: f32 = 34.0;
/// Coverage at or above this is a black dot (thermal dots are on or off).
const INK: u8 = 100;

/// Fonts and scratch space; one per printing thread.
pub struct Typesetter {
    fcx: FontContext,
    lcx: LayoutContext<()>,
    scx: ScaleContext,
}

impl Default for Typesetter {
    fn default() -> Self {
        Typesetter::new()
    }
}

impl Typesetter {
    pub fn new() -> Typesetter {
        let collection = crate::fonts::collection(false);
        Typesetter { fcx: FontContext { collection, source_cache: Default::default() }, lcx: LayoutContext::new(), scx: ScaleContext::new() }
    }

    fn layout(&mut self, text: &str, px: f32, bold: bool, max: Option<f32>) -> Layout<()> {
        let mut b = self.lcx.ranged_builder(&mut self.fcx, text, 1.0, true);
        b.push_default(parley::style::FontFamily::Single(parley::style::FontFamilyName::Generic(parley::style::GenericFamily::SansSerif)));
        b.push_default(StyleProperty::FontSize(px));
        b.push_default(StyleProperty::FontWeight(if bold { FontWeight::BOLD } else { FontWeight::NORMAL }));
        b.push_default(StyleProperty::OverflowWrap(OverflowWrap::BreakWord)); // a word longer than the paper
        let mut l: Layout<()> = b.build(text);
        l.break_all_lines(max);
        l.align(Alignment::Start, AlignmentOptions::default());
        l
    }

    /// Width of one line of text, in dots.
    pub fn measure(&mut self, text: &str, px: f32, bold: bool) -> f32 {
        let l = self.layout(text, px, bold, None);
        l.lines().map(|ln| ln.metrics().advance - ln.metrics().hanging_advance).fold(0.0, f32::max)
    }

    /// Draws `text` wrapped to `max` dots, each line placed by `align` inside
    /// [x0, x0 + max), top at `y`. Returns the height used.
    fn draw(&mut self, bm: &mut Bitmap, text: &str, px: f32, bold: bool, x0: f32, max: f32, y: f32, align: Alignment) -> f32 {
        let layout = self.layout(text, px, bold, Some(max));
        let mut glyphs: Vec<(parley::FontData, f32, u32, f32, f32)> = Vec::new();
        for line in layout.lines() {
            let m = line.metrics();
            let used = m.advance - m.hanging_advance;
            let dx = match align {
                Alignment::Center => ((max - used) / 2.0).max(0.0),
                Alignment::End | Alignment::Right => (max - used).max(0.0),
                _ => 0.0,
            };
            for item in line.items() {
                if let PositionedLayoutItem::GlyphRun(run) = item {
                    let font = run.run().font().clone();
                    let size = run.run().font_size();
                    for g in run.positioned_glyphs() {
                        glyphs.push((font.clone(), size, g.id, x0 + dx + g.x, y + g.y));
                    }
                }
            }
        }
        for (font, size, id, gx, gy) in glyphs {
            let Some(fref) = swash::FontRef::from_index(font.data.data(), font.index as usize) else { continue };
            let mut scaler = self.scx.builder(fref).size(size).hint(false).build();
            let (fx, fy) = (gx.floor(), gy.floor());
            let Some(img) = Render::new(&[Source::Outline])
                .format(Format::Alpha)
                .offset(swash::zeno::Vector::new(gx - fx, gy - fy))
                .render(&mut scaler, id as u16)
            else {
                continue;
            };
            let p = img.placement;
            for row in 0..p.height as usize {
                for col in 0..p.width as usize {
                    if img.data[row * p.width as usize + col] >= INK {
                        bm.set(fx as i64 + p.left as i64 + col as i64, fy as i64 - p.top as i64 + row as i64);
                    }
                }
            }
        }
        layout.height()
    }
}

fn px_of(size: Size) -> f32 {
    match size {
        Size::Normal => BODY,
        Size::Tall => TALL,
        Size::Large => LARGE,
    }
}

/// Draws the rows on paper `paper.dots()` wide. Columns line up with the text layout
/// (the paper split into `paper.cols()` equal cells).
pub fn render(ts: &mut Typesetter, rows: &[Row], paper: Paper) -> Bitmap {
    let w = paper.dots();
    let wf = w as f32;
    let cell = wf / paper.cols() as f32;
    let c = cols_for(paper.cols());
    let amt_l = wf - c.amt as f32 * cell;
    let rate_l = amt_l - c.rate as f32 * cell;
    let qty_l = rate_l - c.qty as f32 * cell;
    // generous height; cut to what was used at the end
    let letters = |r: &Row| match r {
        Row::Center { text, .. } | Row::Item { name: text, .. } => text.len(),
        Row::Pair { left, right, .. } => left.len() + right.len(),
        _ => 0,
    };
    let mut bm = Bitmap::new(w, 40 * 24 + rows.len() * 80 + rows.iter().map(letters).sum::<usize>() * 4);
    let mut y = 6.0f32;
    let gap = 4.0;
    for row in rows {
        match row {
            Row::Center { text, bold, size } => {
                y += ts.draw(&mut bm, text, px_of(*size), *bold, 0.0, wf, y, Alignment::Center) + gap;
            }
            Row::Pair { left, right, bold, size } => {
                let px = px_of(*size);
                let rw = if right.is_empty() { 0.0 } else { ts.measure(right, px, *bold) };
                let lw = ts.measure(left, px, *bold);
                if rw == 0.0 {
                    y += ts.draw(&mut bm, left, px, *bold, 0.0, wf, y, Alignment::Start) + gap;
                } else if lw + rw + cell <= wf {
                    let h = ts.draw(&mut bm, left, px, *bold, 0.0, wf - rw - cell, y, Alignment::Start);
                    let h2 = ts.draw(&mut bm, right, px, *bold, 0.0, wf, y, Alignment::End);
                    y += h.max(h2) + gap;
                } else {
                    if !left.trim().is_empty() {
                        y += ts.draw(&mut bm, left, px, *bold, 0.0, wf, y, Alignment::Start);
                    }
                    y += ts.draw(&mut bm, right, px, *bold, 0.0, wf, y, Alignment::End) + gap;
                }
            }
            Row::Head { item, qty, rate, amt } => {
                let h = ts.draw(&mut bm, item, BODY, true, 0.0, qty_l, y, Alignment::Start);
                ts.draw(&mut bm, qty, BODY, true, qty_l, c.qty as f32 * cell, y, Alignment::End);
                ts.draw(&mut bm, rate, BODY, true, rate_l, c.rate as f32 * cell, y, Alignment::End);
                ts.draw(&mut bm, amt, BODY, true, amt_l, c.amt as f32 * cell, y, Alignment::End);
                y += h + gap;
            }
            Row::Item { name, qty, rate, amount } => {
                y += ts.draw(&mut bm, name, BODY, false, 0.0, wf, y, Alignment::Start);
                let fits = |s: &str, ts: &mut Typesetter, cols: usize| ts.measure(s, BODY, false) + cell * 0.5 <= cols as f32 * cell;
                if fits(qty, ts, c.qty) && fits(rate, ts, c.rate) && fits(amount, ts, c.amt) {
                    let h = ts.draw(&mut bm, qty, BODY, false, qty_l, c.qty as f32 * cell, y, Alignment::End);
                    ts.draw(&mut bm, rate, BODY, false, rate_l, c.rate as f32 * cell, y, Alignment::End);
                    ts.draw(&mut bm, amount, BODY, false, amt_l, c.amt as f32 * cell, y, Alignment::End);
                    y += h + gap;
                } else {
                    let left = format!("{qty} x {rate}");
                    let lw = ts.measure(&left, BODY, false);
                    let rw = ts.measure(amount, BODY, false);
                    if lw + rw + cell <= wf {
                        let h = ts.draw(&mut bm, &left, BODY, false, 0.0, wf - rw - cell, y, Alignment::Start);
                        ts.draw(&mut bm, amount, BODY, false, 0.0, wf, y, Alignment::End);
                        y += h + gap;
                    } else {
                        y += ts.draw(&mut bm, &left, BODY, false, 0.0, wf, y, Alignment::Start);
                        y += ts.draw(&mut bm, amount, BODY, false, 0.0, wf, y, Alignment::End) + gap;
                    }
                }
            }
            Row::Rule => {
                let yy = (y + 5.0) as i64;
                for x in 0..w as i64 {
                    if x % 10 < 6 {
                        bm.set(x, yy);
                        bm.set(x, yy + 1);
                    }
                }
                y += 12.0;
            }
            Row::Feed(n) => y += *n as f32 * 24.0,
        }
    }
    let used = ((y + 8.0).ceil() as usize).min(bm.h);
    bm.h = used;
    bm.px.truncate(used * w);
    bm
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Indic text really produces ink, at the width the screens would give it.
    #[test]
    fn indic_names_draw() {
        let mut ts = Typesetter::new();
        for t in ["വെളിച്ചെണ്ണ 1L", "बासमती चावल 5 kg", "Wheat atta 5 kg"] {
            let mut bm = Bitmap::new(576, 60);
            let h = ts.draw(&mut bm, t, BODY, false, 0.0, 576.0, 0.0, Alignment::Start);
            let ink = bm.px.iter().filter(|b| **b).count();
            assert!(h > 20.0 && ink > 200, "{t}: height {h}, {ink} dots");
            assert!(ts.measure(t, BODY, false) > 60.0);
        }
    }

    /// One word that is longer than the paper goes on in the next line, as on the web; nothing is cut off at
    /// the edge or at the end of the picture. Words that fit are not broken.
    #[test]
    fn a_very_long_word_is_broken() {
        let mut ts = Typesetter::new();
        let ink = |b: &Bitmap| b.px.iter().filter(|d| **d).count() as f32;
        let row = |t: &str, size| Row::Center { text: t.into(), bold: false, size };
        for paper in [Paper::Mm58, Paper::Mm80] {
            for (text, size) in [
                ("malabarfreshmartkozhikode.main.branch.9000000000@okhdfcbank".to_string(), Size::Normal),
                ("accounts.malabarfreshmart@example.co.in".repeat(40), Size::Normal),
                ("MALABARFRESHMART".repeat(20), Size::Large),
            ] {
                let whole = ink(&render(&mut ts, &[row(&text, size)], paper));
                let parts: Vec<Row> = text.as_bytes().chunks(8).map(|c| row(std::str::from_utf8(c).unwrap(), size)).collect();
                let all = ink(&render(&mut ts, &parts, paper));
                assert!((whole / all - 1.0).abs() < 0.03, "{paper:?} {}: {whole} dots of {all}", &text[..16]);
            }
            for r in [
                Row::Pair { left: "GSTIN:".to_string() + &"X".repeat(60), right: String::new(), bold: false, size: Size::Normal },
                Row::Item { name: "X".repeat(60), qty: "1".into(), rate: "1.00".into(), amount: "1.00".into() },
            ] {
                assert!(render(&mut ts, &[r], paper).h > 60, "{paper:?}: more than one line");
            }
        }
        let lines = |ts: &mut Typesetter, t: &str| ts.layout(t, BODY, false, Some(300.0)).lines().map(|l| t[l.text_range()].trim().to_string()).collect::<Vec<_>>();
        assert_eq!(lines(&mut ts, "Goods once sold are not taken back."), ["Goods once sold are not", "taken back."]);
    }

    /// A Malayalam conjunct shapes to fewer glyphs than code points (ണ്ണ is one glyph
    /// cluster), so the shaper ran: not one box per code point.
    #[test]
    fn malayalam_is_shaped_not_boxed() {
        let mut ts = Typesetter::new();
        let l = ts.layout("ണ്ണ", BODY, false, None);
        let mut n = 0;
        for line in l.lines() {
            for item in line.items() {
                if let PositionedLayoutItem::GlyphRun(r) = item {
                    n += r.glyphs().count();
                    assert!(r.glyphs().all(|g| g.id != 0), "no .notdef");
                }
            }
        }
        assert!(n >= 1 && n < 3, "{n} glyphs for 3 code points");
    }
}
