//! Shape (rustybuzz = HarfBuzz port) + rasterise (tiny-skia) text to a 1-bit bitmap
//! at the printer's 203 dpi, so Indian scripts print correctly in raster mode.

use rustybuzz::{Face, UnicodeBuffer};
use tiny_skia::{FillRule, Paint, PathBuilder, Pixmap, Transform};

pub static LATIN: &[u8] = include_bytes!("../../fonts/NotoSans-Regular.ttf");
pub static LATIN_B: &[u8] = include_bytes!("../../fonts/NotoSans-Bold.ttf");
pub static ML: &[u8] = include_bytes!("../../fonts/NotoSansMalayalam-Regular.ttf");
pub static ML_B: &[u8] = include_bytes!("../../fonts/NotoSansMalayalam-Bold.ttf");
pub static HI: &[u8] = include_bytes!("../../fonts/NotoSansDevanagari-Regular.ttf");
pub static HI_B: &[u8] = include_bytes!("../../fonts/NotoSansDevanagari-Bold.ttf");
pub static TA: &[u8] = include_bytes!("../../fonts/NotoSansTamil-Regular.ttf");
pub static TA_B: &[u8] = include_bytes!("../../fonts/NotoSansTamil-Bold.ttf");

#[derive(Clone)]
pub struct Bitmap {
    pub w: usize,
    pub h: usize,
    pub px: Vec<bool>, // true = black dot
}

impl Bitmap {
    pub fn new(w: usize, h: usize) -> Bitmap {
        Bitmap { w, h, px: vec![false; w * h] }
    }
    pub fn get(&self, x: usize, y: usize) -> bool {
        self.px[y * self.w + x]
    }
    pub fn set(&mut self, x: usize, y: usize, v: bool) {
        if x < self.w && y < self.h { self.px[y * self.w + x] = v; }
    }
    pub fn blit(&mut self, o: &Bitmap, x0: usize, y0: usize) {
        for y in 0..o.h { for x in 0..o.w { if o.get(x, y) { self.set(x0 + x, y0 + y, true); } } }
    }
    pub fn vstack(parts: &[Bitmap], w: usize) -> Bitmap {
        let h = parts.iter().map(|p| p.h).sum();
        let mut b = Bitmap::new(w, h);
        let mut y = 0;
        for p in parts { b.blit(p, 0, y); y += p.h; }
        b
    }
    pub fn to_png(&self) -> Vec<u8> {
        let mut out = vec![];
        {
            let mut e = png::Encoder::new(&mut out, self.w as u32, self.h as u32);
            e.set_color(png::ColorType::Grayscale);
            e.set_depth(png::BitDepth::Eight);
            let mut wtr = e.write_header().unwrap();
            let data: Vec<u8> = self.px.iter().map(|b| if *b { 0 } else { 255 }).collect();
            wtr.write_image_data(&data).unwrap();
        }
        out
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Script { Latin, Malayalam, Devanagari, Tamil }

fn script_of(c: char) -> Option<Script> {
    match c as u32 {
        0x0D00..=0x0D7F => Some(Script::Malayalam),
        0x0900..=0x097F | 0xA8E0..=0xA8FF => Some(Script::Devanagari),
        0x0B80..=0x0BFF => Some(Script::Tamil),
        0x200C | 0x200D | 0x25CC => None, // ZWNJ/ZWJ/dotted circle stay with their neighbours
        _ if c.is_whitespace() => None,
        _ => Some(Script::Latin),
    }
}

fn font(s: Script, bold: bool) -> &'static [u8] {
    match (s, bold) {
        (Script::Latin, false) => LATIN, (Script::Latin, true) => LATIN_B,
        (Script::Malayalam, false) => ML, (Script::Malayalam, true) => ML_B,
        (Script::Devanagari, false) => HI, (Script::Devanagari, true) => HI_B,
        (Script::Tamil, false) => TA, (Script::Tamil, true) => TA_B,
    }
}

/// Split into runs of one script; neutral characters join the current run.
pub fn runs(text: &str) -> Vec<(Script, String)> {
    let mut out: Vec<(Script, String)> = vec![];
    let mut cur: Option<Script> = None;
    let mut buf = String::new();
    for c in text.chars() {
        match script_of(c) {
            Some(s) if Some(s) != cur && cur.is_some() => {
                out.push((cur.unwrap(), std::mem::take(&mut buf)));
                cur = Some(s);
            }
            Some(s) if cur.is_none() => cur = Some(s),
            _ => {}
        }
        buf.push(c);
    }
    if !buf.is_empty() { out.push((cur.unwrap_or(Script::Latin), buf)); }
    out
}

pub struct Shaped { pub script: Script, pub gids: Vec<u16> }

/// Shape and return glyph ids per run (for comparison with CoreText).
pub fn shape_ids(text: &str) -> Vec<Shaped> {
    runs(text).into_iter().map(|(s, t)| {
        let face = Face::from_slice(font(s, false), 0).unwrap();
        let mut b = UnicodeBuffer::new();
        b.push_str(&t);
        b.guess_segment_properties();
        let g = rustybuzz::shape(&face, &[], b);
        Shaped { script: s, gids: g.glyph_infos().iter().map(|i| i.glyph_id as u16).collect() }
    }).collect()
}

struct Pb<'a> { pb: &'a mut PathBuilder }
impl rustybuzz::ttf_parser::OutlineBuilder for Pb<'_> {
    fn move_to(&mut self, x: f32, y: f32) { self.pb.move_to(x, y) }
    fn line_to(&mut self, x: f32, y: f32) { self.pb.line_to(x, y) }
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) { self.pb.quad_to(x1, y1, x, y) }
    fn curve_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) { self.pb.cubic_to(x1, y1, x2, y2, x, y) }
    fn close(&mut self) { self.pb.close() }
}

#[derive(Clone, Copy)]
pub enum Align { Left, Center, Right }

/// Render one line of text, `px` = font size in dots, into a strip `width` dots wide.
pub fn line(text: &str, px: f32, width: usize, align: Align, bold: bool) -> Bitmap {
    // Shrink to fit: a long Indian-script name is drawn smaller rather than cut off.
    let natural = measure(text, px, bold);
    let px = if natural > width as f32 { px * width as f32 / natural * 0.98 } else { px };
    let h = (px * 1.45).ceil() as usize;
    let baseline = px * 1.08;
    // shape all runs first to measure
    let mut items = vec![]; // (face data, glyph id, x, y)
    let mut pen = 0f32;
    for (s, t) in runs(text) {
        let data = font(s, bold);
        let face = Face::from_slice(data, 0).unwrap();
        let scale = px / face.units_per_em() as f32;
        let mut b = UnicodeBuffer::new();
        b.push_str(&t);
        b.guess_segment_properties();
        let g = rustybuzz::shape(&face, &[], b);
        for (i, p) in g.glyph_infos().iter().zip(g.glyph_positions()) {
            items.push((data, i.glyph_id as u16, pen + p.x_offset as f32 * scale, p.y_offset as f32 * scale, scale));
            pen += p.x_advance as f32 * scale;
        }
    }
    let x0 = match align { Align::Left => 0.0, Align::Center => ((width as f32 - pen) / 2.0).max(0.0), Align::Right => (width as f32 - pen).max(0.0) };
    let mut pm = Pixmap::new(width as u32, h as u32).unwrap();
    let mut paint = Paint::default();
    paint.set_color_rgba8(0, 0, 0, 255);
    paint.anti_alias = true;
    for (data, gid, x, yoff, scale) in items {
        let face = Face::from_slice(data, 0).unwrap();
        let mut pb = PathBuilder::new();
        if face.outline_glyph(rustybuzz::ttf_parser::GlyphId(gid), &mut Pb { pb: &mut pb }).is_none() { continue; }
        let Some(path) = pb.finish() else { continue };
        let tf = Transform::from_row(scale, 0.0, 0.0, -scale, x0 + x, baseline - yoff);
        pm.fill_path(&path, &paint, FillRule::Winding, tf, None);
    }
    let mut bm = Bitmap::new(width, h);
    for (i, p) in pm.pixels().iter().enumerate() {
        bm.px[i] = p.alpha() >= 110; // threshold: thermal dots are on/off
    }
    bm
}

/// Two columns on one line (left text, right text), e.g. "2 x 20.00" / "40.00".
pub fn line2(left: &str, right: &str, px: f32, width: usize, bold: bool) -> Bitmap {
    let mut a = line(left, px, width, Align::Left, bold);
    let b = line(right, px, width, Align::Right, bold);
    for i in 0..a.px.len() { a.px[i] |= b.px[i]; }
    a
}

pub fn rule(width: usize, h: usize) -> Bitmap {
    let mut b = Bitmap::new(width, h);
    for x in (0..width).step_by(1) { b.set(x, h / 2, true); }
    b
}

pub fn measure(text: &str, px: f32, bold: bool) -> f32 {
    let mut pen = 0f32;
    for (s, t) in runs(text) {
        let face = Face::from_slice(font(s, bold), 0).unwrap();
        let scale = px / face.units_per_em() as f32;
        let mut b = UnicodeBuffer::new();
        b.push_str(&t);
        b.guess_segment_properties();
        let g = rustybuzz::shape(&face, &[], b);
        pen += g.glyph_positions().iter().map(|p| p.x_advance as f32 * scale).sum::<f32>();
    }
    pen
}
