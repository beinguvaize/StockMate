//! Whole pages (an A4 invoice, price labels) through the printer's own Windows driver. Receipts do not
//! come here: they are bytes for the printer itself ([`crate::transport`]).
//!
//! The page comes as a picture, drawn at the printer's own dots per inch, so any printer that Windows
//! can print on will do, and it needs no PDF reader. Nothing is cut in silence: when the printer's paper
//! is smaller than the page, or the printer cannot reach so near to the edge as there is ink, nothing is
//! printed. The caller may show what would be missing, and print with [`Job::even_if_cut`].
//!
//! One side of the paper, one copy, 100 %, whatever is set for the printer in Windows: the second page
//! of a sheet of labels would else come on the back of the first. What a driver keeps in settings of its
//! own (two pages on one, a watermark) is not seen here.
//!
//! Open: not tried on any real printer yet. Wanted are one that cannot reach the edges of the paper, and
//! one that is set to both sides in Windows. The tests have made-up edges. A photo printer that prints
//! without edges may name a place before the paper's own corner on purpose; that is refused here as a
//! fault of its driver (`sound`), until somebody has one and we know what it says.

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
    /// The person has seen what the printer will leave out at the edges ([`Stopped::Edges`]).
    pub even_if_cut: bool,
}

/// Windows has the whole job. NOT that it is printed: a printer that is off, paused or out of paper
/// gives this too, and the job waits. A screen says "sent to the printer", never "printed".
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub struct HandedToWindows;

/// Why Windows has not got the whole job.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Stopped {
    /// Nothing came out of the printer. It can be tried again.
    NothingPrinted(Fault),
    /// Nothing came out: the printer would leave this out. See [`Job::even_if_cut`].
    Edges(Cut),
    /// Some pages may be out already, or still come. Who prints again may have them twice: a screen
    /// has to say so.
    MaybePartlyPrinted(Fault),
}

impl std::fmt::Display for Stopped {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Stopped::NothingPrinted(e) => write!(f, "nothing was printed: {e}"),
            Stopped::Edges(c) => write!(f, "nothing was printed: {c}"),
            Stopped::MaybePartlyPrinted(e) => write!(f, "some pages may be printed: {e}"),
        }
    }
}

/// Prints all pages as one job. `draw(page, dpi)` is asked for one page at a time, and no two are kept:
/// first for all of them, to see that nothing is cut (not with `even_if_cut`), then for each again. Not
/// for the screens' thread: a driver may take seconds.
pub fn print(printer: &str, job: &Job, draw: &mut dyn FnMut(usize, u32) -> Result<Picture, String>) -> Result<HandedToWindows, Stopped> {
    if job.pages == 0 {
        return Err(Stopped::NothingPrinted(Fault { kind: FaultKind::Other, detail: "there is no page to print".into() }));
    }
    system::print(printer, job, draw)
}

/// The part of the paper that a printer can print on, in its own dots, from the paper's corner.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Reach {
    pub dpi: (u32, u32),
    pub left: i64,
    pub top: i64,
    pub width: i64,
    pub height: i64,
}

/// How much of a page with ink on it lies where the printer cannot print, at each edge, in thousandths
/// of a millimetre. `page` from 0: the first such page.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cut {
    pub page: usize,
    pub left: i64,
    pub top: i64,
    pub right: i64,
    pub bottom: i64,
}

impl std::fmt::Display for Cut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let edges = [("left", self.left), ("top", self.top), ("right", self.right), ("bottom", self.bottom)];
        let said: Vec<String> = edges.iter().filter(|e| e.1 > 0).map(|(edge, um)| format!("{:.1} mm at the {edge}", *um as f64 / 1000.0)).collect();
        write!(f, "the printer cannot print so near to the edge of page {}: it would leave out {}", self.page + 1, said.join(", "))
    }
}

/// What the printer would leave out of page `page` of this size. One dot of the printer is nothing: the
/// size of the page itself is rounded to dots.
pub fn cut(page: usize, p: &Picture, size: (i64, i64), reach: &Reach) -> Option<Cut> {
    let w = p.width as usize;
    let inked = |d: &[u8]| d[..3] != [255; 3];
    let (mut left, mut right, mut top, mut bottom) = (w, 0, None, 0);
    for (y, row) in p.dots.chunks_exact((w * 4).max(4)).enumerate() {
        let Some(first) = row.chunks_exact(4).position(inked) else { continue };
        left = left.min(first);
        right = right.max(w - row.chunks_exact(4).rev().position(inked).unwrap_or(0));
        top = top.or(Some(y));
        bottom = y + 1;
    }
    let top = top?;
    // from a dot of the picture to one of the printer
    let on = |at: usize, of: u32, um: i64, dpi: u32| at as f64 * dots(um, dpi) as f64 / f64::from(of);
    let lost = |dots: f64, dpi: u32| if dots > 1.0 { (dots * 25_400.0 / f64::from(dpi)).round() as i64 } else { 0 };
    let (x, y) = (|at| on(at, p.width, size.0, reach.dpi.0), |at| on(at, p.height, size.1, reach.dpi.1));
    let c = Cut {
        page,
        left: lost(reach.left as f64 - x(left), reach.dpi.0),
        top: lost(reach.top as f64 - y(top), reach.dpi.1),
        right: lost(x(right) - (reach.left + reach.width) as f64, reach.dpi.0),
        bottom: lost(y(bottom) - (reach.top + reach.height) as f64, reach.dpi.1),
    };
    (c.left + c.top + c.right + c.bottom > 0).then_some(c)
}

fn dots(um: i64, dpi: u32) -> i64 {
    (um * i64::from(dpi) + 12_700) / 25_400
}

/// A fault after the job was opened. `begun`: a page was. `taken_back`: Windows says so; but it may
/// send a page to the printer before the next one is there, so a page that was begun may be out.
#[cfg(any(windows, test))]
fn stopped(mut e: Fault, page: usize, of: usize, begun: bool, taken_back: bool) -> Stopped {
    e.detail = format!("{} (page {} of {of})", e.detail, page + 1);
    if !taken_back {
        e.detail.push_str(", and Windows did not take the job back");
    }
    if begun || !taken_back { Stopped::MaybePartlyPrinted(e) } else { Stopped::NothingPrinted(e) }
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

/// The reach that a printer names, if it can be: some of the paper, and no more than there is. Everything
/// else is a fault of the driver, and [`cut`] would find nothing or something odd, or the page would be
/// printed beside its place. `paper` in the printer's dots. Up to 0.5 mm too much is rounding: the paper
/// ends where it ends.
#[cfg(any(windows, test))]
fn sound(mut r: Reach, paper: (i64, i64)) -> Result<Reach, String> {
    let um = |dots: i64, dpi: u32| dots * 25_400 / i64::from(dpi.max(1));
    let over = (r.left + r.width - paper.0, r.top + r.height - paper.1);
    let nothing = |r: &Reach| r.width <= 0 || r.height <= 0;
    let why = if nothing(&r) {
        "it does not say on which part of the paper it can print"
    } else if r.left < 0 || r.top < 0 || um(over.0, r.dpi.0) > 500 || um(over.1, r.dpi.1) > 500 {
        "it says that it can print on more than the paper"
    } else {
        r.width -= over.0.max(0);
        r.height -= over.1.max(0);
        if !nothing(&r) {
            return Ok(r);
        }
        // narrower than the rounding, and all of it beside the paper
        "it says that it can print beside the paper only"
    };
    Err(format!("{why}, so the page could come out cut or beside its place. Its driver may need to be installed again"))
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

    pub fn print(printer: &str, _: &Job, _: &mut dyn FnMut(usize, u32) -> Result<Picture, String>) -> Result<HandedToWindows, Stopped> {
        Err(Stopped::NothingPrinted(Fault { kind: FaultKind::NotFound, detail: format!("{printer}: Windows printers are only on Windows") }))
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

    /// One side, one copy, 100 %.
    fn plain(mode: &mut DEVMODEW) {
        // SAFETY: a printer's DEVMODE has this half of the union, and any bits are numbers.
        let paper = unsafe { &mut mode.Anonymous1.Anonymous1 };
        (paper.dmScale, paper.dmCopies, mode.dmDuplex) = (100, 1, DMDUP_SIMPLEX);
        // a driver that can scale has set DM_SCALE itself; the other two are asked of every one
        mode.dmFields |= DM_COPIES | DM_DUPLEX;
    }

    /// What the driver made of it, if it is something else. A driver that leaves a field empty says nothing.
    fn not_plain(mode: &DEVMODEW) -> Option<&'static str> {
        // SAFETY: as in `plain`.
        let paper = unsafe { &mode.Anonymous1.Anonymous1 };
        let has = |field| mode.dmFields & field != 0;
        if has(DM_DUPLEX) && mode.dmDuplex > DMDUP_SIMPLEX {
            Some("it prints on both sides of the paper, and cannot be told not to")
        } else if has(DM_COPIES) && paper.dmCopies > 1 {
            Some("it prints more than one copy, and cannot be told not to")
        } else if has(DM_SCALE) && ![0, 100].contains(&paper.dmScale) {
            Some("it makes the page larger or smaller, and cannot be told not to")
        } else {
            None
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
                plain(&mut *mode);
                let paper = &mut (*mode).Anonymous1.Anonymous1;
                paper.dmOrientation = DMORIENT_PORTRAIT as i16;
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
                if let Some(why) = not_plain(&*mode) {
                    return Err(Fault { kind: FaultKind::Other, detail: format!("{printer}: {why}") });
                }
                Ok(buf)
            })();
            ClosePrinter(h);
            r
        }
    }

    pub fn print(printer: &str, job: &Job, draw: &mut dyn FnMut(usize, u32) -> Result<Picture, String>) -> Result<HandedToWindows, Stopped> {
        let other = |detail: String| Fault { kind: FaultKind::Other, detail: format!("{printer}: {detail}") };
        let (dc, reach) = open(printer, job.size).map_err(Stopped::NothingPrinted)?;
        let mut drawn = |i: usize| {
            let p = draw(i, drawn_at(reach.dpi.0, job.most_dpi)).map_err(other)?;
            let whole = p.width > 0 && p.height > 0 && p.dots.len() == p.width as usize * p.height as usize * 4;
            if whole { Ok(p) } else { Err(other("the page was not drawn whole".into())) }
        };
        if !job.even_if_cut {
            for i in 0..job.pages {
                if let Some(c) = cut(i, &drawn(i).map_err(Stopped::NothingPrinted)?, job.size, &reach) {
                    return Err(Stopped::Edges(c));
                }
            }
        }
        let title = wide(job.name);
        let file: Option<Vec<u16>> = job.to_file.map(|p| p.as_os_str().encode_wide().chain([0]).collect());
        let doc = DOCINFOW { cbSize: std::mem::size_of::<DOCINFOW>() as i32, lpszDocName: title.as_ptr(), lpszOutput: file.as_ref().map_or(null(), |f| f.as_ptr()), lpszDatatype: null(), fwType: 0 };
        // SAFETY: `doc` and the texts in it live until after the call.
        if unsafe { StartDocW(dc.0, &doc) } <= 0 {
            return Err(Stopped::NothingPrinted(last("StartDoc", printer)));
        }
        let mut begun = false;
        for i in 0..job.pages {
            let made = drawn(i).and_then(|p| {
                begun = true;
                page(&dc, &p, job.size, &reach, printer)
            });
            if let Err(e) = made {
                // SAFETY: the DC has a job, which ends here.
                let taken_back = unsafe { AbortDoc(dc.0) } > 0;
                return Err(stopped(e, i, job.pages, begun, taken_back));
            }
        }
        // SAFETY: the DC has a job, which ends here.
        if unsafe { EndDoc(dc.0) } <= 0 {
            return Err(Stopped::MaybePartlyPrinted(last("EndDoc", printer)));
        }
        Ok(HandedToWindows)
    }

    /// The printer with the settings of this job, and what it can reach of the paper.
    fn open(printer: &str, size: (i64, i64)) -> Result<(Dc, Reach), Fault> {
        let other = |detail: String| Fault { kind: FaultKind::Other, detail: format!("{printer}: {detail}") };
        let mode = settings(printer, size)?;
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
        let paper = (dc.cap(PHYSICALWIDTH), dc.cap(PHYSICALHEIGHT));
        if let Some(why) = too_small((um(paper.0, dpi.0), um(paper.1, dpi.1)), size) {
            return Err(other(why));
        }
        let reach = Reach {
            dpi: (dpi.0 as u32, dpi.1 as u32),
            left: dc.cap(PHYSICALOFFSETX).into(),
            top: dc.cap(PHYSICALOFFSETY).into(),
            width: dc.cap(HORZRES).into(),
            height: dc.cap(VERTRES).into(),
        };
        Ok((dc, sound(reach, (paper.0.into(), paper.1.into())).map_err(other)?))
    }

    #[repr(C)]
    struct Info {
        head: BITMAPINFOHEADER,
        colours: [u32; 256],
    }

    fn page(dc: &Dc, p: &Picture, size: (i64, i64), reach: &Reach, printer: &str) -> Result<(), Fault> {
        let (w, h) = (p.width as usize, p.height as usize);
        // where the page's corner is, seen from the first dot the printer can reach
        let (left, top) = (-reach.left as i32, -reach.top as i32);
        let (wide, high) = (dots(size.0, reach.dpi.0) as i32, dots(size.1, reach.dpi.1));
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

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn one_side_one_copy_and_full_size_whatever_windows_has_set() {
            let mut set = DEVMODEW { dmFields: DM_SCALE | DM_DUPLEX | DM_COPIES, dmDuplex: DMDUP_VERTICAL, ..Default::default() };
            (set.Anonymous1.Anonymous1.dmScale, set.Anonymous1.Anonymous1.dmCopies) = (97, 3);
            assert!(not_plain(&set).unwrap().contains("both sides"));
            set.dmDuplex = DMDUP_SIMPLEX;
            assert!(not_plain(&set).unwrap().contains("copy"));
            set.Anonymous1.Anonymous1.dmCopies = 1;
            assert!(not_plain(&set).unwrap().contains("smaller"));
            (set.Anonymous1.Anonymous1.dmCopies, set.dmDuplex) = (3, DMDUP_HORIZONTAL);
            plain(&mut set);
            assert_eq!(not_plain(&set), None);
            // a driver that never spoke of them is asked too, and not about the scale
            let mut set = DEVMODEW::default();
            plain(&mut set);
            assert_eq!(set.dmFields, DM_COPIES | DM_DUPLEX);
            assert_eq!(not_plain(&set), None);
        }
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
        let job = Job { name: "x", pages: 0, size: (1, 1), most_dpi: 300, to_file: None, even_if_cut: false };
        let Err(Stopped::NothingPrinted(e)) = print("p", &job, &mut |_, _| Err("asked".into())) else { panic!() };
        assert_eq!(e.detail, "there is no page to print");
    }

    /// A page of 100 x 200 mm at 254 dots an inch (10 a millimetre), with ink on these dots.
    fn inked(at: &[(usize, usize)]) -> Picture {
        let mut p = Picture { width: 1000, height: 2000, dots: vec![255; 1000 * 2000 * 4] };
        for (x, y) in at {
            p.dots[(y * 1000 + x) * 4] = 254;
        }
        p
    }

    #[test]
    fn ink_where_the_printer_cannot_print_is_found_at_each_edge() {
        let size = (100_000, 200_000);
        // a printer with twice the dots, and 5 mm on each side that it cannot reach
        let reach = Reach { dpi: (508, 508), left: 100, top: 100, width: 1800, height: 3800 };
        let look = |at: &[(usize, usize)]| cut(3, &inked(at), size, &reach);
        let none = Cut { page: 3, left: 0, top: 0, right: 0, bottom: 0 };
        assert_eq!(look(&[]), None, "nothing but paper");
        assert_eq!(look(&[(50, 50), (949, 1949)]), None, "just inside");
        assert_eq!(look(&[(500, 1000), (49, 1000)]), Some(Cut { left: 100, ..none }));
        assert_eq!(look(&[(500, 1000), (500, 0)]), Some(Cut { top: 5_000, ..none }));
        assert_eq!(look(&[(500, 1000), (950, 1000)]), Some(Cut { right: 100, ..none }));
        assert_eq!(look(&[(500, 1000), (500, 1999)]), Some(Cut { bottom: 5_000, ..none }));
        let all = look(&[(0, 0), (999, 1999)]).unwrap();
        assert_eq!(all, Cut { left: 5_000, top: 5_000, right: 5_000, bottom: 5_000, ..none });
        assert_eq!(Cut { left: 0, right: 0, bottom: 1_240, ..all }.to_string(), "the printer cannot print so near to the edge of page 4: it would leave out 5.0 mm at the top, 1.2 mm at the bottom");
        // it reaches everything, but for the last dot of its own
        assert_eq!(cut(0, &inked(&[(0, 0), (999, 1999)]), size, &Reach { dpi: (508, 508), left: 0, top: 0, width: 1999, height: 3999 }), None);
    }

    #[test]
    fn a_printer_that_can_print_nowhere_or_beside_the_paper_is_refused() {
        // A4 at 600 dots an inch, 4.2 mm on each side out of reach
        let paper = (4_961, 7_016);
        let good = Reach { dpi: (600, 600), left: 99, top: 99, width: 4_763, height: 6_818 };
        let all = Reach { left: 0, top: 0, width: 4_961, height: 7_016, ..good };
        assert_eq!((sound(good, paper), sound(all, paper)), (Ok(good), Ok(all)));
        // 0.5 mm is 11 dots
        assert_eq!(sound(Reach { width: 4_972, height: 7_020, ..all }, paper), Ok(all));
        let nowhere = [Reach { width: 0, height: 0, ..all }, Reach { height: 0, ..good }, Reach { width: -1, ..good }];
        let beside = [
            Reach { left: -1, ..good },
            Reach { top: -99, ..good },
            Reach { width: 4_961, height: 7_016, ..good },
            Reach { width: i32::MAX.into(), ..all },
            Reach { height: i32::MAX.into(), ..good },
            Reach { width: 4_973, ..all },
        ];
        // a few dots, less than the rounding, and none of them on the paper; one that is on it will do
        let off = [Reach { left: 4_961, width: 5, ..all }, Reach { top: 7_018, height: 9, ..good }];
        assert_eq!(sound(Reach { left: 4_960, width: 5, ..all }, paper), Ok(Reach { left: 4_960, width: 1, ..all }));
        for (said, wrong) in [("does not say on which part", &nowhere[..]), ("more than the paper", &beside[..]), ("beside the paper only", &off[..])] {
            for r in wrong {
                let e = sound(*r, paper).unwrap_err();
                assert!(e.contains(said) && !e.contains("  "), "{r:?}: {e}");
            }
        }
    }

    #[test]
    fn a_job_that_may_be_half_printed_is_not_called_unprinted() {
        let e = || Fault { kind: FaultKind::Other, detail: "why".into() };
        let said = |begun, back| match stopped(e(), 1, 5, begun, back) {
            Stopped::NothingPrinted(e) => (true, e.detail),
            Stopped::MaybePartlyPrinted(e) => (false, e.detail),
            Stopped::Edges(_) => panic!(),
        };
        assert_eq!(said(false, true), (true, "why (page 2 of 5)".into()));
        assert_eq!(said(true, true), (false, "why (page 2 of 5)".into()));
        for begun in [false, true] {
            assert_eq!(said(begun, false), (false, "why (page 2 of 5), and Windows did not take the job back".into()));
        }
    }
}
