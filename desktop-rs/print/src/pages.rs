//! Whole pages (an A4 invoice, price labels) through the printer's own Windows driver. Receipts do not
//! come here: they are bytes for the printer itself ([`crate::transport`]).
//!
//! The page comes as a picture, drawn at the printer's own dots per inch, so any printer that Windows
//! can print on will do, and it needs no PDF reader. Nothing is cut in silence: when the printer's paper
//! is smaller than the page, nothing is printed.

use crate::transport::{Fault, FaultKind};
use std::path::Path;

/// Rows from the top; blue, green, red and one unused byte for each dot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub dots: Vec<u8>,
}

pub struct Job<'a> {
    /// What the printer's list shows. It can be seen by everybody who uses the PC: a number, no names.
    pub name: &'a str,
    pub pages: usize,
    /// Of each page, in thousandths of a millimetre.
    pub size: (i64, i64),
    /// Finer than this is not drawn. 300 is enough for an invoice; the bars of a label need the
    /// printer's own dots.
    pub most_dpi: u32,
    /// For a printer that writes files, such as "Microsoft Print to PDF": where to. None: as set in Windows.
    pub to_file: Option<&'a Path>,
}

/// Prints all pages as one job, or none: a fault on the way takes the whole job back, as far as the
/// printer has not begun it. `draw(page, dpi)` is asked for one page at a time. Not for the screens'
/// thread: a driver may take seconds.
pub fn print(printer: &str, job: &Job, draw: &mut dyn FnMut(usize, u32) -> Result<Picture, String>) -> Result<(), Fault> {
    if job.pages == 0 {
        return Err(Fault { kind: FaultKind::Other, detail: "there is no page to print".into() });
    }
    system::print(printer, job, draw)
}

/// Thousandths of a millimetre that a printer may have less than the page: sizes in inches are rounded.
#[cfg(any(windows, test))]
const LESS: i64 = 1_000;

#[cfg(any(windows, test))]
fn too_small(paper: (i64, i64), page: (i64, i64)) -> Option<String> {
    let mm = |um: i64| (um + 500) / 1000;
    (paper.0 + LESS < page.0 || paper.1 + LESS < page.1)
        .then(|| format!("the printer's paper is {} x {} mm, the page needs {} x {} mm", mm(paper.0), mm(paper.1), mm(page.0), mm(page.1)))
}

/// The printer's dots per inch, or a whole part of it, so that every dot drawn becomes a square of dots.
#[cfg(any(windows, test))]
fn drawn_at(printer: u32, most: u32) -> u32 {
    printer / printer.div_ceil(most.max(1)).max(1)
}

/// Some rows of a picture as Windows takes them.
#[cfg(any(windows, test))]
#[derive(Debug, PartialEq, Eq)]
enum Band {
    /// Nothing but paper: not sent at all.
    White,
    /// One byte a dot, rows filled up to four bytes: a quarter of the work for the printer.
    Grey(Vec<u8>),
    Colour,
}

#[cfg(any(windows, test))]
fn band(rows: &[u8], width: usize) -> Band {
    let mut dots = rows.chunks_exact(4);
    if dots.clone().all(|d| d[..3] == [255; 3]) {
        return Band::White;
    }
    if !dots.all(|d| d[0] == d[1] && d[1] == d[2]) {
        return Band::Colour;
    }
    let mut grey = Vec::with_capacity(width.next_multiple_of(4) * (rows.len() / (width * 4)));
    for row in rows.chunks_exact(width * 4) {
        grey.extend(row.iter().step_by(4));
        grey.resize(grey.len().next_multiple_of(4), 255);
    }
    Band::Grey(grey)
}

#[cfg(not(windows))]
mod system {
    use super::*;

    pub fn print(printer: &str, _: &Job, _: &mut dyn FnMut(usize, u32) -> Result<Picture, String>) -> Result<(), Fault> {
        Err(Fault { kind: FaultKind::NotFound, detail: format!("{printer}: Windows printers are only on Windows") })
    }
}

#[cfg(windows)]
mod system {
    use super::*;
    use crate::transport::win::{last, wide};
    use std::os::windows::ffi::OsStrExt;
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::Graphics::Gdi::*;
    use windows_sys::Win32::Graphics::Printing::{ClosePrinter, DocumentPropertiesW, OpenPrinterW, PRINTER_HANDLE};
    use windows_sys::Win32::Storage::Xps::{AbortDoc, EndDoc, EndPage, StartDocW, StartPage, DOCINFOW};

    /// Rows sent at once. Some drivers refuse a whole page in one piece.
    const ROWS: usize = 256;

    struct Dc(HDC);

    impl Drop for Dc {
        fn drop(&mut self) {
            // SAFETY: made by CreateDCW in `print`, and freed only here.
            unsafe { DeleteDC(self.0) };
        }
    }

    impl Dc {
        fn cap(&self, what: u32) -> i32 {
            // SAFETY: the DC lives as long as `self`.
            unsafe { GetDeviceCaps(self.0, what as i32) }
        }
    }

    /// The printer's own settings, with the paper of this job.
    fn settings(printer: &str, size: (i64, i64)) -> Result<Vec<u64>, Fault> {
        let name = wide(printer);
        // SAFETY: `name` ends with a zero and lives until the end; `buf` is as long as the driver asked for,
        // and u64 keeps the DEVMODEW in it aligned; the handle is closed on every way out.
        unsafe {
            let mut h: PRINTER_HANDLE = std::mem::zeroed();
            if OpenPrinterW(name.as_ptr(), &mut h, null()) == 0 {
                return Err(last("OpenPrinter", printer));
            }
            let r = (|| {
                let long = DocumentPropertiesW(null_mut(), h, name.as_ptr(), null_mut(), null(), 0);
                if long < std::mem::size_of::<DEVMODEW>() as i32 {
                    return Err(last("DocumentProperties", printer));
                }
                let mut buf = vec![0u64; (long as usize).div_ceil(8)];
                let mode = buf.as_mut_ptr() as *mut DEVMODEW;
                if DocumentPropertiesW(null_mut(), h, name.as_ptr(), mode, null(), DM_OUT_BUFFER) < 0 {
                    return Err(last("DocumentProperties", printer));
                }
                let paper = &mut (*mode).Anonymous1.Anonymous1;
                paper.dmOrientation = DMORIENT_PORTRAIT as i16;
                paper.dmScale = 100;
                (*mode).dmFields |= DM_ORIENTATION | DM_PAPERSIZE;
                if (size.0 - 210_000).abs() <= LESS && (size.1 - 297_000).abs() <= LESS {
                    paper.dmPaperSize = DMPAPER_A4 as i16;
                    (*mode).dmFields &= !(DM_PAPERWIDTH | DM_PAPERLENGTH);
                } else {
                    // in tenths of a millimetre
                    let tenths = |um: i64| ((um + 50) / 100).clamp(1, i16::MAX.into()) as i16;
                    paper.dmPaperSize = DMPAPER_USER as i16;
                    (paper.dmPaperWidth, paper.dmPaperLength) = (tenths(size.0), tenths(size.1));
                    (*mode).dmFields |= DM_PAPERWIDTH | DM_PAPERLENGTH;
                }
                // the driver changes what it cannot do; what came of it is looked at in `print`
                if DocumentPropertiesW(null_mut(), h, name.as_ptr(), mode, mode, DM_IN_BUFFER | DM_OUT_BUFFER) < 0 {
                    return Err(last("DocumentProperties", printer));
                }
                Ok(buf)
            })();
            ClosePrinter(h);
            r
        }
    }

    pub fn print(printer: &str, job: &Job, draw: &mut dyn FnMut(usize, u32) -> Result<Picture, String>) -> Result<(), Fault> {
        let other = |detail: String| Fault { kind: FaultKind::Other, detail: format!("{printer}: {detail}") };
        let mode = settings(printer, job.size)?;
        let (name, driver) = (wide(printer), wide("WINSPOOL"));
        // SAFETY: the texts end with a zero, and they and `mode` live until after the call.
        let dc = Dc(unsafe { CreateDCW(driver.as_ptr(), name.as_ptr(), null(), mode.as_ptr() as *const DEVMODEW) });
        if dc.0.is_null() {
            return Err(last("CreateDC", printer));
        }
        let dpi = (dc.cap(LOGPIXELSX), dc.cap(LOGPIXELSY));
        if dpi.0 <= 0 || dpi.1 <= 0 {
            return Err(other("it does not say how many dots it prints".into()));
        }
        let um = |dots: i32, dpi: i32| i64::from(dots) * 25_400 / i64::from(dpi);
        if let Some(why) = too_small((um(dc.cap(PHYSICALWIDTH), dpi.0), um(dc.cap(PHYSICALHEIGHT), dpi.1)), job.size) {
            return Err(other(why));
        }
        let title = wide(job.name);
        let file: Option<Vec<u16>> = job.to_file.map(|p| p.as_os_str().encode_wide().chain([0]).collect());
        let doc = DOCINFOW { cbSize: std::mem::size_of::<DOCINFOW>() as i32, lpszDocName: title.as_ptr(), lpszOutput: file.as_ref().map_or(null(), |f| f.as_ptr()), lpszDatatype: null(), fwType: 0 };
        // SAFETY: `doc` and the texts in it live until after the call.
        if unsafe { StartDocW(dc.0, &doc) } <= 0 {
            return Err(last("StartDoc", printer));
        }
        let made = (0..job.pages).try_for_each(|i| {
            let p = draw(i, drawn_at(dpi.0 as u32, job.most_dpi)).map_err(other)?;
            page(&dc, &p, job.size, dpi, printer)
        });
        // SAFETY: the DC has a job, which ends here on either way.
        unsafe {
            if made.is_err() {
                AbortDoc(dc.0);
            } else if EndDoc(dc.0) <= 0 {
                return Err(last("EndDoc", printer));
            }
        }
        made
    }

    #[repr(C)]
    struct Info {
        head: BITMAPINFOHEADER,
        colours: [u32; 256],
    }

    fn page(dc: &Dc, p: &Picture, size: (i64, i64), dpi: (i32, i32), printer: &str) -> Result<(), Fault> {
        let (w, h) = (p.width as usize, p.height as usize);
        if w == 0 || h == 0 || p.dots.len() != w * h * 4 {
            return Err(Fault { kind: FaultKind::Other, detail: "the page was not drawn whole".into() });
        }
        // where the page's corner is, seen from the first dot the printer can reach
        let (left, top) = (-dc.cap(PHYSICALOFFSETX), -dc.cap(PHYSICALOFFSETY));
        let dots = |um: i64, dpi: i32| (um * i64::from(dpi) + 12_700) / 25_400;
        let (wide, high) = (dots(size.0, dpi.0) as i32, dots(size.1, dpi.1));
        let mut info = Info {
            head: BITMAPINFOHEADER { biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32, biWidth: w as i32, biPlanes: 1, biCompression: BI_RGB, ..Default::default() },
            colours: std::array::from_fn(|i| i as u32 * 0x01_01_01),
        };
        // SAFETY: the DC lives through the call.
        unsafe {
            if StartPage(dc.0) <= 0 {
                return Err(last("StartPage", printer));
            }
            SetStretchBltMode(dc.0, COLORONCOLOR);
        }
        for (i, rows) in p.dots.chunks(ROWS * w * 4).enumerate() {
            let (from, n) = (i * ROWS, rows.len() / (w * 4));
            let grey;
            let bytes: &[u8] = match band(rows, w) {
                Band::White => continue,
                Band::Grey(g) => {
                    info.head.biBitCount = 8;
                    grey = g;
                    &grey
                }
                Band::Colour => {
                    info.head.biBitCount = 32;
                    rows
                }
            };
            // below 0: the first row is the top one
            info.head.biHeight = -(n as i32);
            let at = |row: usize| (row as i64 * high / h as i64) as i32;
            // SAFETY: `bytes` holds `n` rows of the width and depth that `info` says, and both live
            // until after the call.
            let r = unsafe {
                StretchDIBits(dc.0, left, top + at(from), wide, at(from + n) - at(from), 0, 0, w as i32, n as i32, bytes.as_ptr().cast(), (&info as *const Info).cast(), DIB_RGB_COLORS, SRCCOPY)
            };
            if r == 0 || r == GDI_ERROR {
                return Err(last("StretchDIBits", printer));
            }
        }
        // SAFETY: the page was begun above.
        if unsafe { EndPage(dc.0) } <= 0 {
            return Err(last("EndPage", printer));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_page_goes_only_on_paper_that_holds_it() {
        let a4 = (210_000, 297_000);
        assert_eq!(too_small(a4, a4), None);
        assert_eq!(too_small((209_900, 296_800), a4), None, "sizes in inches are rounded");
        assert_eq!(too_small((420_000, 297_000), a4), None);
        assert_eq!(too_small((215_900, 279_400), a4).as_deref(), Some("the printer's paper is 216 x 279 mm, the page needs 210 x 297 mm"));
        assert!(too_small((50_000, 25_000), (78_000, 25_000)).is_some());
        assert!(too_small((297_000, 210_000), a4).is_some(), "lying on its side");
    }

    #[test]
    fn dots_are_drawn_whole() {
        for (printer, most, want) in [(600, 300, 300), (1200, 300, 300), (300, 300, 300), (203, 300, 203), (720, 300, 240), (600, 600, 600), (1200, 600, 600), (203, 203, 203), (600, 0, 1)] {
            assert_eq!(drawn_at(printer, most), want, "{printer} {most}");
        }
    }

    #[test]
    fn rows_without_colour_are_sent_as_grey_and_white_ones_not_at_all() {
        let dot = |b, g, r| [b, g, r, 255];
        let white = [dot(255, 255, 255); 6].concat();
        assert_eq!(band(&white, 3), Band::White);
        let mut one = white.clone();
        one[..4].copy_from_slice(&dot(0, 0, 0));
        one[20..].copy_from_slice(&dot(9, 9, 9));
        assert_eq!(band(&one, 3), Band::Grey(vec![0, 255, 255, 255, 255, 255, 9, 255]));
        one[20..].copy_from_slice(&dot(9, 9, 10));
        assert_eq!(band(&one, 3), Band::Colour);
    }

    #[test]
    fn nothing_to_print_is_said() {
        let job = Job { name: "x", pages: 0, size: (1, 1), most_dpi: 300, to_file: None };
        assert_eq!(print("p", &job, &mut |_, _| Err("asked".into())).unwrap_err().detail, "there is no page to print");
    }
}
