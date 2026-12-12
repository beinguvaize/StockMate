//! Build ESC/POS byte streams for a GST receipt with the `escpos` crate.
//!   Mode::Hybrid  English/numbers in printer text mode, Indian-script lines as raster images
//!   Mode::Raster  the whole receipt body as raster images (QR/barcode stay native)
//!   Mode::NaiveText  everything in text mode (shows what happens to Indian scripts)

use crate::render::{self, Align, Bitmap};
use escpos::driver::FileDriver;
use escpos::printer::Printer;
use escpos::printer_options::PrinterOptions;
use escpos::utils::*;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode { Hybrid, Raster, NaiveText }

pub struct Paper { pub name: &'static str, pub dots: usize, pub cols: u8 }
pub const P80: Paper = Paper { name: "80mm", dots: 576, cols: 48 };
pub const P58: Paper = Paper { name: "58mm", dots: 384, cols: 32 };

pub struct Item { pub name: &'static str, pub qty: i64, pub rate: i64, pub gst: i64 }

/// Cash-drawer kick, ESC/POS "ESC p m t1 t2" (Generate pulse):
///   1B 70  m=00 (drawer connector pin 2)  t1=19h (25 x 2 ms = 50 ms on)  t2=FAh (250 x 2 ms = 500 ms off)
/// Spec: Epson ESC/POS Command Reference, "ESC p":
///   https://download4.epson.biz/sec_pubs/pos/reference_en/escpos/esc_lp.html
/// (that page refuses automated fetches; the 5-byte form is the documented one.)
/// escpos 0.20.2 (latest on crates.io and upstream main as of 12 Dec 2026) emits only
/// `1B 70 m` from cash_drawer(), so a printer would read the next two bytes (here the start
/// of the cut command) as t1 t2. We send these bytes ourselves instead.
pub const DRAWER_KICK_PIN2: [u8; 5] = [0x1B, 0x70, 0x00, 0x19, 0xFA];

pub fn items() -> Vec<Item> {
    vec![
        Item { name: "വെള്ളം കുപ്പി 1L", qty: 2, rate: 2000, gst: 18 },
        Item { name: "ക്ഷീരസാഗർ നെയ്യ്", qty: 1, rate: 32500, gst: 12 },
        Item { name: "കൺമഷി / പയറുകൾ / നൂൽ", qty: 3, rate: 4500, gst: 18 },
        Item { name: "श्री गणेश क्षीर चावल", qty: 1, rate: 54000, gst: 5 },
        Item { name: "त्रिफला / अर्क / किशमिश", qty: 2, rate: 12000, gst: 12 },
        Item { name: "ஸ்ரீ கொத்தமல்லி தூள்", qty: 4, rate: 4000, gst: 5 },
        Item { name: "கைத்தறி துண்டு", qty: 1, rate: 18000, gst: 5 },
        Item { name: "Parle-G Biscuit 250g", qty: 5, rate: 2500, gst: 18 },
    ]
}

pub fn inr(p: i64) -> String {
    let r = (p / 100).to_string();
    let g = if r.len() <= 3 { r } else {
        let (h, t) = r.split_at(r.len() - 3);
        let mut parts = vec![]; let mut i = h.len();
        while i > 0 { let s = i.saturating_sub(2); parts.push(&h[s..i]); i = s; }
        parts.reverse(); format!("{},{t}", parts.join(","))
    };
    format!("{g}.{:02}", p % 100)
}
fn half(taxable: i64, gst: i64) -> i64 { let n = taxable * gst; (n + 100) / 200 } // round half up, positive

fn is_indic(s: &str) -> bool { s.chars().any(|c| matches!(c as u32, 0x0900..=0x0DFF)) }

/// GS v 0 raster, sent in bands of <=240 rows (cheap printers have small buffers).
pub fn raster_cmd(b: &Bitmap) -> Vec<u8> {
    let wb = b.w.div_ceil(8);
    let mut out = vec![];
    let mut y0 = 0;
    while y0 < b.h {
        let hh = (b.h - y0).min(240);
        out.extend_from_slice(&[0x1D, 0x76, 0x30, 0x00, (wb & 0xff) as u8, (wb >> 8) as u8, (hh & 0xff) as u8, (hh >> 8) as u8]);
        for y in y0..y0 + hh {
            for xb in 0..wb {
                let mut byte = 0u8;
                for bit in 0..8 { let x = xb * 8 + bit; if x < b.w && b.get(x, y) { byte |= 0x80 >> bit; } }
                out.push(byte);
            }
        }
        y0 += hh;
    }
    out
}

pub struct Built { pub bytes: Vec<u8>, pub raster_rows: usize, pub text_lines: usize }

pub fn build(paper: &Paper, mode: Mode, path: &std::path::Path) -> Built {
    let w = paper.dots;
    let cols = paper.cols as usize;
    let px = 24.0f32; // ~ the height of printer Font A (12x24)
    let mut raster_rows = 0usize;
    let mut text_lines = 0usize;
    std::fs::File::create(path).unwrap();
    let driver = FileDriver::open(path).unwrap();
    let mut p = Printer::new(driver, Protocol::default(), Some(PrinterOptions::new(None, None, paper.cols)));
    p.init().unwrap();
    // A line of content: text mode or raster depending on mode/script.
    macro_rules! out_line {
        ($text:expr, $align:expr, $bold:expr, $big:expr) => {{
            let t: &str = $text;
            let raster = match mode { Mode::Raster => true, Mode::Hybrid => is_indic(t), Mode::NaiveText => false };
            if raster {
                let bm = render::line(t, if $big { px * 1.6 } else { px }, w, $align, $bold);
                raster_rows += bm.h;
                p.custom(&raster_cmd(&bm)).unwrap();
            } else {
                text_lines += 1;
                p.justify(match $align { Align::Left => JustifyMode::LEFT, Align::Center => JustifyMode::CENTER, Align::Right => JustifyMode::RIGHT }).unwrap();
                if $bold { p.bold(true).unwrap(); }
                if $big { p.size(2, 2).unwrap(); }
                // Text mode: word-wrap to the paper's column count.
                let cw = if $big { cols / 2 } else { cols };
                let mut cur = String::new();
                for word in t.split(' ') {
                    if !cur.is_empty() && cur.chars().count() + 1 + word.chars().count() > cw { p.writeln(&cur).unwrap(); text_lines += 1; cur.clear(); }
                    if !cur.is_empty() { cur.push(' '); }
                    cur.push_str(word);
                }
                p.writeln(&cur).unwrap();
                if $big { p.reset_size().unwrap(); }
                if $bold { p.bold(false).unwrap(); }
            }
        }};
    }
    macro_rules! two_col {
        ($l:expr, $r:expr, $bold:expr) => {{
            let (l, r): (String, String) = ($l, $r);
            if mode == Mode::Raster {
                let bm = render::line2(&l, &r, px, w, $bold);
                raster_rows += bm.h;
                p.custom(&raster_cmd(&bm)).unwrap();
            } else {
                text_lines += 1;
                let l = if l.chars().count() + r.chars().count() + 1 > cols { l.trim_start().to_string() } else { l };
                let pad = cols.saturating_sub(l.chars().count() + r.chars().count()).max(1);
                p.justify(JustifyMode::LEFT).unwrap();
                if $bold { p.bold(true).unwrap(); }
                p.writeln(&format!("{l}{}{r}", " ".repeat(pad))).unwrap();
                if $bold { p.bold(false).unwrap(); }
            }
        }};
    }
    let dash = "-".repeat(cols);
    out_line!("എന്റെ കട സൂപ്പർമാർക്കറ്റ്", Align::Center, true, true);
    out_line!("Ente Kada Supermarket", Align::Center, true, false);
    out_line!("Near Mananchira, Kozhikode 673001", Align::Center, false, false);
    out_line!("GSTIN 32AAACK1234L1Z5  Ph 9847012345", Align::Center, false, false);
    out_line!("TAX INVOICE", Align::Center, true, false);
    two_col!("INV/26-27/00421".into(), "12-12-26 16:05".into(), false);
    out_line!("ശ്രീ കൃഷ്ണൻ സ്റ്റോഴ്സ്", Align::Left, false, false);
    out_line!(&dash, Align::Left, false, false);
    let mut taxable = 0; let mut cg = 0;
    let mut by_rate: std::collections::BTreeMap<i64, (i64, i64)> = Default::default();
    for it in items() {
        let t = it.qty * it.rate;
        let c = half(t, it.gst);
        taxable += t; cg += c;
        let e = by_rate.entry(it.gst).or_default(); e.0 += t; e.1 += c;
        out_line!(it.name, Align::Left, false, false);
        two_col!(format!("  {} x {}  GST {}%", it.qty, inr(it.rate), it.gst), inr(t + 2 * c), false);
    }
    out_line!(&dash, Align::Left, false, false);
    let raw = taxable + 2 * cg;
    let grand = (raw + 50) / 100 * 100;
    two_col!("Taxable value".into(), inr(taxable), false);
    two_col!("CGST".into(), inr(cg), false);
    two_col!("SGST".into(), inr(cg), false);
    two_col!("Round off".into(), format!("{}{}", if grand < raw { "-" } else { "" }, inr((grand - raw).abs())), false);
    two_col!("TOTAL Rs".into(), inr(grand), true);
    out_line!(&dash, Align::Left, false, false);
    out_line!("GST rate  taxable    CGST  SGST", Align::Left, false, false);
    for (r, (t, c)) in &by_rate {
        two_col!(format!("{r}%  {}", inr(*t)), format!("{} {}", inr(*c), inr(*c)), false);
    }
    out_line!(&dash, Align::Left, false, false);
    out_line!("Scan to pay with UPI", Align::Center, false, false);
    p.justify(JustifyMode::CENTER).unwrap();
    let upi = format!("upi://pay?pa=entekada@okaxis&pn=Ente%20Kada&am={}.{:02}&cu=INR&tn=INV00421", grand / 100, grand % 100);
    p.qrcode_option(&upi, QRCodeOption::new(QRCodeModel::Model2, if paper.dots == 576 { 6 } else { 5 }, QRCodeCorrectionLevel::M)).unwrap();
    p.ean13("890100004213").unwrap();
    out_line!("നന്ദി, വീണ്ടും വരിക! धन्यवाद! நன்றி!", Align::Center, false, false);
    p.feeds(3).unwrap();
    // escpos 0.20.2 cash_drawer() is 2 bytes short (see DRAWER_KICK_PIN2). Send it by hand.
    p.custom(&DRAWER_KICK_PIN2).unwrap();
    p.print_cut().unwrap();
    drop(p);
    Built { bytes: std::fs::read(path).unwrap(), raster_rows, text_lines }
}

#[cfg(test)]
mod drawer_tests {
    use super::*;
    use escpos::utils::CashDrawer;

    fn crate_bytes(tag: &str, f: impl FnOnce(&mut Printer<FileDriver>)) -> Vec<u8> {
        let path = std::env::temp_dir().join(format!("b2_drawer_{}_{tag}.bin", std::process::id()));
        std::fs::write(&path, b"").unwrap(); // FileDriver needs the file to exist
        {
            let d = FileDriver::open(&path).unwrap();
            let mut p = Printer::new(d, Protocol::default(), Some(PrinterOptions::default()));
            f(&mut p);
            p.print().unwrap();
        }
        let b = std::fs::read(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        b
    }

    #[test]
    fn drawer_kick_bytes_are_pinned() {
        assert_eq!(DRAWER_KICK_PIN2, [0x1B, 0x70, 0x00, 0x19, 0xFA]);
        assert!(DRAWER_KICK_PIN2[3] <= DRAWER_KICK_PIN2[4], "spec: off-time t2 should not be shorter than on-time t1");
    }

    #[test]
    fn our_kick_reaches_the_stream_whole_and_before_the_cut() {
        let b = crate_bytes("ours", |p| { p.custom(&DRAWER_KICK_PIN2).unwrap(); p.print_cut().unwrap(); });
        let at = b.windows(5).position(|w| w == DRAWER_KICK_PIN2).expect("5-byte kick present");
        // GS V (cut) must start right after our 5 bytes, not be eaten as t1 t2.
        assert_eq!(&b[at + 5..at + 7], &[0x1D, 0x56], "cut follows the kick: {:02X?}", &b[at..]);
    }

    /// Documents the crate bug. If a future escpos fixes cash_drawer(), this fails: then
    /// switch back to the crate call and delete the workaround.
    #[test]
    fn escpos_crate_cash_drawer_is_still_two_bytes_short() {
        let b = crate_bytes("crate", |p| { p.cash_drawer(CashDrawer::Pin2).unwrap(); p.print_cut().unwrap(); });
        let at = b.windows(2).position(|w| w == [0x1B, 0x70]).expect("ESC p present");
        assert_eq!(&b[at..at + 5], &[0x1B, 0x70, 0x00, 0x1D, 0x56], "crate emits ESC p 0 then the cut (GS V) as t1 t2: {:02X?}", &b[at..]);
    }
}
