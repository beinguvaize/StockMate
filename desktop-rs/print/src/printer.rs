//! Printer settings and the ESC/POS bytes for a receipt and a drawer kick.
//!
//! Two ways to print a receipt:
//! - raster (default): the receipt drawn by `raster.rs` and sent as one GS v 0 picture,
//!   so every script the screens show prints the same way;
//! - text: the printer's own font, ASCII only (`receipt::ascii`), for shops whose item
//!   names are all in English. Faster on slow printers; Indian-script names print "?".

use crate::raster::{self, Bitmap, Typesetter};
use crate::receipt::{self, Paper, Receipt, Size, TLine, Words};
use crate::money::Currency;
use escpos::driver::Driver;
use escpos::printer::Printer;
use escpos::printer_options::PrinterOptions;
use escpos::utils::{JustifyMode, PageCode, Protocol};
use std::sync::{Arc, Mutex};

/// Where the receipt goes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Target {
    /// No printer set: bills save, nothing prints.
    #[default]
    None,
    /// A printer installed in Windows, by its name (sent RAW through the spooler).
    Windows(String),
    /// A network printer on its raw port (usually 9100).
    Tcp { host: String, port: u16 },
    /// Files in a folder (one .bin per job): for trying the till without a printer.
    Folder(String),
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Mode {
    #[default]
    Raster,
    Text,
}

/// The cash drawer's connector pin on the printer (most drawers: pin 2).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Pin {
    #[default]
    Two,
    Five,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Settings {
    pub target: Target,
    pub paper: Paper,
    pub mode: Mode,
    /// Open the drawer when a bill is paid (partly) in cash.
    pub drawer_on_cash: bool,
    pub pin: Pin,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { target: Target::None, paper: Paper::Mm80, mode: Mode::Raster, drawer_on_cash: true, pin: Pin::Two }
    }
}

impl Settings {
    pub fn is_set(&self) -> bool {
        self.target != Target::None
    }

    /// As settings rows (key, value).
    pub fn to_rows(&self) -> Vec<(&'static str, String)> {
        let (kind, name, host, port) = match &self.target {
            Target::None => ("none", String::new(), String::new(), String::new()),
            Target::Windows(n) => ("windows", n.clone(), String::new(), String::new()),
            Target::Tcp { host, port } => ("tcp", String::new(), host.clone(), port.to_string()),
            Target::Folder(d) => ("folder", d.clone(), String::new(), String::new()),
        };
        vec![
            ("printer_kind", kind.into()),
            ("printer_name", name),
            ("printer_host", host),
            ("printer_port", port),
            ("printer_paper", self.paper.code().into()),
            ("printer_mode", if self.mode == Mode::Text { "text" } else { "raster" }.into()),
            ("drawer_on_cash", if self.drawer_on_cash { "1" } else { "0" }.into()),
            ("drawer_pin", if self.pin == Pin::Five { "5" } else { "2" }.into()),
        ]
    }

    pub fn from_rows(get: impl Fn(&str) -> Option<String>) -> Settings {
        let g = |k: &str| get(k).unwrap_or_default();
        let target = match g("printer_kind").as_str() {
            "windows" if !g("printer_name").is_empty() => Target::Windows(g("printer_name")),
            "tcp" if !g("printer_host").is_empty() => Target::Tcp { host: g("printer_host"), port: g("printer_port").parse().unwrap_or(9100) },
            "folder" if !g("printer_name").is_empty() => Target::Folder(g("printer_name")),
            _ => Target::None,
        };
        Settings {
            target,
            paper: Paper::parse(&g("printer_paper")),
            mode: if g("printer_mode") == "text" { Mode::Text } else { Mode::Raster },
            drawer_on_cash: g("drawer_on_cash") != "0",
            pin: if g("drawer_pin") == "5" { Pin::Five } else { Pin::Two },
        }
    }
}

/// ESC p m t1 t2: pulse the drawer pin for 25 × 2 ms on, 250 × 2 ms off.
/// (escpos 0.20.2's `cash_drawer()` sends `ESC p m` only, two bytes short; proof b2.)
pub const DRAWER_KICK_PIN2: [u8; 5] = [0x1B, 0x70, 0x00, 0x19, 0xFA];
pub const DRAWER_KICK_PIN5: [u8; 5] = [0x1B, 0x70, 0x01, 0x19, 0xFA];

pub fn kick(pin: Pin) -> Vec<u8> {
    match pin {
        Pin::Two => DRAWER_KICK_PIN2.to_vec(),
        Pin::Five => DRAWER_KICK_PIN5.to_vec(),
    }
}

/// An escpos driver that keeps the bytes (the job is sent by `transport.rs`).
#[derive(Clone, Default)]
struct Mem(Arc<Mutex<Vec<u8>>>);

impl Driver for Mem {
    fn name(&self) -> String {
        "memory".into()
    }
    fn write(&self, data: &[u8]) -> escpos::errors::Result<()> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).extend_from_slice(data);
        Ok(())
    }
    fn read(&self, _buf: &mut [u8]) -> escpos::errors::Result<usize> {
        Ok(0)
    }
    fn flush(&self) -> escpos::errors::Result<()> {
        Ok(())
    }
}

/// The text-mode job: initialise, code page 437, each line in the printer's font
/// (bold / double size where the layout says), feed and cut.
pub fn text_job(lines: &[TLine]) -> Vec<u8> {
    let mem = Mem::default();
    let build = || -> escpos::errors::Result<()> {
        let mut p = Printer::new(mem.clone(), Protocol::default(), Some(PrinterOptions::new(Some(PageCode::PC437), None, 48)));
        p.init()?;
        p.justify(JustifyMode::LEFT)?;
        let mut bold = false;
        let mut size = Size::Normal;
        for l in lines {
            if l.bold != bold {
                p.bold(l.bold)?;
                bold = l.bold;
            }
            if l.size != size {
                match l.size {
                    Size::Normal => p.reset_size()?,
                    Size::Tall => p.size(1, 2)?,
                    Size::Large => p.size(2, 2)?,
                };
                size = l.size;
            }
            p.writeln(&l.text)?;
        }
        if bold {
            p.bold(false)?;
        }
        if size != Size::Normal {
            p.reset_size()?;
        }
        p.feeds(4)?;
        p.print_cut()?;
        Ok(())
    };
    // Every text is ASCII (receipt::ascii) so the encoder cannot refuse it; if it
    // ever did, the job would be empty and `send` reports it (never printed silently).
    if build().is_err() {
        return Vec::new();
    }
    let v = mem.0.lock().unwrap_or_else(|e| e.into_inner()).clone();
    v
}

/// Rows per GS v 0 command: small enough for printers with a small receive buffer.
pub const BAND: usize = 240;

/// The raster job: ESC @, the picture as GS v 0 bands, feed and full cut.
pub fn raster_job(bm: &Bitmap) -> Vec<u8> {
    let bytes_w = bm.w.div_ceil(8);
    let mut out = vec![0x1B, 0x40];
    let mut y0 = 0;
    while y0 < bm.h {
        let rows = BAND.min(bm.h - y0);
        out.extend_from_slice(&[0x1D, 0x76, 0x30, 0x00, (bytes_w & 0xFF) as u8, (bytes_w >> 8) as u8, (rows & 0xFF) as u8, (rows >> 8) as u8]);
        for y in y0..y0 + rows {
            for bx in 0..bytes_w {
                let mut b = 0u8;
                for bit in 0..8 {
                    let x = bx * 8 + bit;
                    if x < bm.w && bm.get(x, y) {
                        b |= 0x80 >> bit;
                    }
                }
                out.push(b);
            }
        }
        y0 += rows;
    }
    // ESC d 4 (feed 4 lines), GS V A 0 (feed to the cutter and cut)
    out.extend_from_slice(&[0x1B, 0x64, 0x04, 0x1D, 0x56, 0x41, 0x00]);
    out
}

/// Everything needed to turn a saved bill into printer bytes.
pub struct Look<'a> {
    pub words: &'a Words,
    pub currency: &'a Currency,
    pub tax_label: &'a str,
}

/// The receipt's bytes for these settings. `ts` is only used in raster mode.
pub fn receipt_job(r: &Receipt, look: &Look, paper: Paper, mode: Mode, ts: &mut Typesetter) -> Vec<u8> {
    let rows = receipt::rows(r, look.words, look.currency, look.tax_label);
    match mode {
        Mode::Text => text_job(&receipt::text_lines(&receipt::ascii_rows(&rows), paper.cols())),
        Mode::Raster => raster_job(&raster::render(ts, &rows, paper)),
    }
}

/// Any rows (the printer test slip) as a job.
pub fn rows_job(rows: &[receipt::Row], paper: Paper, mode: Mode, ts: &mut Typesetter) -> Vec<u8> {
    match mode {
        Mode::Text => text_job(&receipt::text_lines(&receipt::ascii_rows(rows), paper.cols())),
        Mode::Raster => raster_job(&raster::render(ts, rows, paper)),
    }
}

/// The receipt as a picture (preview and tests).
pub fn receipt_picture(r: &Receipt, look: &Look, paper: Paper, ts: &mut Typesetter) -> Bitmap {
    raster::render(ts, &receipt::rows(r, look.words, look.currency, look.tax_label), paper)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::TLine;

    #[test]
    fn drawer_kick_bytes() {
        assert_eq!(kick(Pin::Two), vec![0x1B, 0x70, 0x00, 0x19, 0xFA]);
        assert_eq!(kick(Pin::Five), vec![0x1B, 0x70, 0x01, 0x19, 0xFA]);
    }

    /// Golden bytes for a short text-mode job.
    #[test]
    fn text_job_golden() {
        let l = |t: &str, bold: bool, size: Size| TLine { text: t.into(), bold, size };
        let got = text_job(&[l("SHOP", true, Size::Large), l("Tea  Rs.10.00", false, Size::Normal), l("TOTAL", true, Size::Tall)]);
        let mut want: Vec<u8> = vec![0x1B, 0x40, 0x1B, 0x74, 0x00]; // init, code page 437
        want.extend_from_slice(&[0x1B, 0x61, 0x00]); // left
        want.extend_from_slice(&[0x1B, 0x45, 0x01]); // bold on
        want.extend_from_slice(&[0x1D, 0x21, 0x11]); // double width + height
        want.extend_from_slice(b"SHOP");
        want.extend_from_slice(&[0x1B, 0x64, 0x01]); // print + feed 1
        want.extend_from_slice(&[0x1B, 0x45, 0x00]); // bold off
        want.extend_from_slice(&[0x1D, 0x21, 0x00]); // normal size
        want.extend_from_slice(b"Tea  Rs.10.00");
        want.extend_from_slice(&[0x1B, 0x64, 0x01]);
        want.extend_from_slice(&[0x1B, 0x45, 0x01]);
        want.extend_from_slice(&[0x1D, 0x21, 0x01]); // double height
        want.extend_from_slice(b"TOTAL");
        want.extend_from_slice(&[0x1B, 0x64, 0x01]);
        want.extend_from_slice(&[0x1B, 0x45, 0x00]);
        want.extend_from_slice(&[0x1D, 0x21, 0x00]);
        want.extend_from_slice(&[0x1B, 0x64, 0x04]); // feed 4
        want.extend_from_slice(&[0x1D, 0x56, 0x41, 0x00]); // cut
        assert_eq!(got, want, "\n got {got:02X?}\nwant {want:02X?}");
    }

    #[test]
    fn raster_header_and_bands() {
        let mut bm = Bitmap::new(576, 500);
        bm.px[0] = true; // top-left dot
        bm.px[576 * 499 + 575] = true; // bottom-right dot
        let j = raster_job(&bm);
        assert_eq!(&j[..2], &[0x1B, 0x40]);
        // first band: 72 bytes wide, 240 rows
        assert_eq!(&j[2..10], &[0x1D, 0x76, 0x30, 0x00, 72, 0, 240, 0]);
        assert_eq!(j[10], 0x80, "top-left dot is the high bit of the first byte");
        // three bands: 240 + 240 + 20 rows
        let b2 = 10 + 72 * 240;
        assert_eq!(&j[b2..b2 + 8], &[0x1D, 0x76, 0x30, 0x00, 72, 0, 240, 0]);
        let b3 = b2 + 8 + 72 * 240;
        assert_eq!(&j[b3..b3 + 8], &[0x1D, 0x76, 0x30, 0x00, 72, 0, 20, 0]);
        let end = b3 + 8 + 72 * 20;
        assert_eq!(j[end - 1], 0x01, "bottom-right dot is the low bit of the last byte");
        assert_eq!(&j[end..], &[0x1B, 0x64, 0x04, 0x1D, 0x56, 0x41, 0x00]);
        // 58 mm: 48 bytes wide
        let j = raster_job(&Bitmap::new(384, 10));
        assert_eq!(&j[2..10], &[0x1D, 0x76, 0x30, 0x00, 48, 0, 10, 0]);
        assert_eq!(j.len(), 2 + 8 + 48 * 10 + 7);
    }

    #[test]
    fn settings_round_trip() {
        for s in [
            Settings::default(),
            Settings { target: Target::Windows("EPSON TM-T82 Receipt".into()), paper: Paper::Mm58, mode: Mode::Text, drawer_on_cash: false, pin: Pin::Five },
            Settings { target: Target::Tcp { host: "192.168.1.50".into(), port: 9100 }, ..Settings::default() },
            Settings { target: Target::Folder("prints".into()), ..Settings::default() },
        ] {
            let rows = s.to_rows();
            let back = Settings::from_rows(|k| rows.iter().find(|r| r.0 == k).map(|r| r.1.clone()));
            assert_eq!(back, s);
        }
        assert_eq!(Settings::from_rows(|_| None), Settings::default());
    }
}
