//! Pages as pictures, and through a real Windows printer driver: "Microsoft Print to PDF" writes what
//! it was sent into a file, which is read back and laid over our own drawing.

use bookledger_page::labels::{self, Job, Label, Looks, Price, Sheet};
use bookledger_page::Pdf;

fn sheet(name: &str, dpi: u32) -> Pdf {
    let label = |name: &str, barcode: &str, copies| Label { name: name.into(), code: "SKU-1".into(), barcode: barcode.into(), price: Some(Price::Mrp(12_345_00)), copies };
    let job = Job { shop: "Sample Store".into(), sheet: Sheet::named(name).unwrap(), looks: Looks::default(), dpi, shift: (0, 0), skip: 0 };
    labels::pdf(&[label("Coconut oil വെളിച്ചെണ്ണ 1 L", "4006381333931", 60), label("नमक", "1234", 10)], &job).unwrap()
}

/// How dark each dot is, 0 to 255.
fn dark(dots: &[u8]) -> Vec<u8> {
    dots.chunks_exact(4).map(|d| 255 - ((u32::from(d[0]) + u32::from(d[1]) + u32::from(d[2])) / 3) as u8).collect()
}

/// The same with squares of `n` dots as one: two drawings that differ by a part of a dot are alike then.
#[cfg(windows)]
fn coarse(dark: &[u8], width: usize, n: usize) -> (usize, usize, Vec<u8>) {
    let (w, h) = (width / n, dark.len() / width / n);
    let square = |x: usize, y: usize| (0..n * n).map(|i| u32::from(dark[(y * n + i / n) * width + x * n + i % n])).sum::<u32>() / (n * n) as u32;
    (w, h, (0..w * h).map(|i| square(i % w, i / w) as u8).collect())
}

#[test]
fn a_page_is_drawn_at_the_printers_dots() {
    let p = sheet("A4_65", 203);
    assert_eq!((p.size(0), p.size(2)), (Some((210_000, 297_000)), None));
    assert!(p.draw(2, 203).is_none());
    let (w, h, dots) = p.draw(0, 203).unwrap();
    assert_eq!((w, h, dots.len()), (1678, 2374, 1678 * 2374 * 4));
    assert!(dots.chunks_exact(4).all(|d| d[3] == 255), "no dot that one can see through");
    let ink = dark(&dots).iter().filter(|d| **d > 128).count();
    assert!((50_000..1_000_000).contains(&ink), "{ink}");
    // the bars stand on whole dots: across the first barcode there is black and white, and no grey
    let row = |y: usize| &dots[y * w as usize * 4..(y + 1) * w as usize * 4];
    let sharp = (0..h as usize).filter(|y| { let d = dark(row(*y)); d.iter().filter(|d| **d > 250).count() > 200 && d.iter().all(|d| *d < 5 || *d > 250) }).count();
    assert!(sharp > 100, "{sharp} rows of bars");
}

/// How wrong a printed page may be at its worst place, see [`worst`]. Set before the first run with it:
/// a line that is missing gives 1 in the pieces it stood in, and more where other ink came instead. The
/// right page can only be off by the rounding of its place to a dot, 0.04 mm at 300 dots an inch. That is
/// a fifth of the thickness of a thin stroke, wrong on both of its sides: 0.4.
#[cfg(windows)]
const LIMIT: f64 = 0.6;

/// The page in pieces of 5 x 1 mm, smaller than a line of the smallest print is wide: how much ink is not
/// where it was drawn, against the ink there is, in the worst piece. 0: the same. 1: ink that is missing,
/// or was never drawn. 2: all of it beside its place. Pieces with next to no ink (5 %) are not looked at.
/// `a` and `b`: width, height, and how dark each square of 0.25 mm is.
#[cfg(windows)]
fn worst(a: &(usize, usize, Vec<u8>), b: &(usize, usize, Vec<u8>)) -> f64 {
    const PIECE: (usize, usize) = (20, 4);
    let at = |p: &(usize, usize, Vec<u8>), x: usize, y: usize| if x < p.0 && y < p.1 { i64::from(p.2[y * p.0 + x]) } else { 0 };
    let mut most = 0.0f64;
    for top in (0..a.1.max(b.1)).step_by(PIECE.1) {
        for left in (0..a.0.max(b.0)).step_by(PIECE.0) {
            let (mut miss, mut ink) = (0, (0, 0));
            for (x, y) in (top..top + PIECE.1).flat_map(|y| (left..left + PIECE.0).map(move |x| (x, y))) {
                let (a, b) = (at(a, x, y), at(b, x, y));
                miss += (a - b).abs();
                ink = (ink.0 + a, ink.1 + b);
            }
            let ink = ink.0.max(ink.1);
            if ink * 20 > 255 * (PIECE.0 * PIECE.1) as i64 {
                most = most.max(miss as f64 / ink as f64);
            }
        }
    }
    most
}

#[cfg(windows)]
mod windows {
    use super::*;
    use bookledger_print::pages::{print, Job as Print, Picture};
    use hayro::hayro_syntax::Pdf as File;

    const PRINTER: &str = "Microsoft Print to PDF";
    /// The dots an inch of that printer: its file is read at those, also when the page was drawn coarser.
    /// Its paper is 595.32 points wide, 2480.5 dots at 300: read at 300, the reader itself puts every
    /// stroke up to half a dot aside.
    const ITS_DPI: usize = 600;

    /// Prints with `draw`, and reads back how dark each square of 0.25 mm of each page is.
    fn printed(name: &str, pages: usize, dpi: u32, draw: &mut dyn FnMut(usize, u32) -> Picture) -> Vec<(usize, usize, Vec<u8>)> {
        let to = std::env::var_os("PAGE_OUT").map_or_else(std::env::temp_dir, std::path::PathBuf::from).join(format!("printed-{name}.pdf"));
        let _ = std::fs::remove_file(&to);
        let job = Print { name: "labels", pages, size: (210_000, 297_000), most_dpi: dpi, to_file: Some(&to) };
        print(PRINTER, &job, &mut |i, at| {
            assert_eq!(at, dpi);
            Ok(draw(i, at))
        })
        .unwrap();
        // the printer's own program may still be writing
        let read = || std::fs::read(&to).ok().and_then(|b| File::new(b).ok()).filter(|f| f.pages().len() == pages);
        let file = (0..60).find_map(|_| read().or_else(|| { std::thread::sleep(std::time::Duration::from_millis(500)); None })).expect("a whole PDF with all pages");
        let made = hayro::render_pdf(&file, ITS_DPI as f32 / 72.0, Default::default(), None).unwrap();
        made.iter()
            .map(|m| {
                let dots: Vec<u8> = m.data().iter().flat_map(|c| [c.b, c.g, c.r, c.a]).collect();
                coarse(&dark(&dots), m.width().into(), ITS_DPI / 100)
            })
            .collect()
    }

    fn picture(p: &Pdf, page: usize, dpi: u32) -> Picture {
        let (width, height, dots) = p.draw(page, dpi).unwrap();
        Picture { width, height, dots }
    }

    fn drawn(p: &Pdf, page: usize, dpi: u32) -> (usize, usize, Vec<u8>) {
        let made = picture(p, page, dpi);
        coarse(&dark(&made.dots), made.width as usize, dpi as usize / 100)
    }

    /// The picture with each dot taken from elsewhere in it; None: paper.
    fn moved(p: &Picture, from: impl Fn(usize, usize) -> Option<(usize, usize)>) -> Picture {
        let (w, h) = (p.width as usize, p.height as usize);
        let mut dots = vec![255; p.dots.len()];
        for (x, y) in (0..h).flat_map(|y| (0..w).map(move |x| (x, y))) {
            if let Some((a, b)) = from(x, y).filter(|(a, b)| *a < w && *b < h) {
                dots[(y * w + x) * 4..][..4].copy_from_slice(&p.dots[(b * w + a) * 4..][..4]);
            }
        }
        Picture { dots, ..*p }
    }

    /// The last line of the first label, "Incl. of all taxes", the smallest print of all: left, right,
    /// top and bottom in dots.
    fn smallest_line(p: &Picture, dpi: usize) -> (usize, usize, usize, usize) {
        let dots = |um: usize| um * dpi / 25_400;
        let (left, right, top, bottom) = (dots(4_700), dots(42_800), dots(10_700), dots(31_900));
        let all = dark(&p.dots);
        let ink = |y: &usize| all[y * p.width as usize..][left..right].iter().any(|d| *d > 60);
        let last = (top..bottom).rev().find(ink).unwrap();
        let first = (top..last).rev().find(|y| !ink(y)).unwrap() + 1;
        let high = (last + 1 - first) as f64 * 25.4 / dpi as f64;
        assert!((0.8..2.5).contains(&high), "one line of small print: {high} mm");
        (left, right, first, last + 1)
    }

    /// Needs that printer: `.github/workflows/rust-page.yml` runs it. Each wrong page goes through the
    /// printer too, and the same look at it must find it wrong.
    #[test]
    #[ignore]
    fn windows_prints_the_pages_as_they_were_drawn() {
        let mut said = Vec::new();
        for (name, dpi) in [("A4_65", 600), ("A4_40", 300)] {
            let p = sheet(name, dpi);
            assert_eq!((p.pages, p.size(0)), (2, Some((210_000, 297_000))));
            for (i, m) in printed(name, 2, dpi, &mut |i, at| picture(&p, i, at)).iter().enumerate() {
                said.push((format!("right: {name}, page {i}"), worst(&drawn(&p, i, dpi), m), true));
            }
        }
        let dpi = 600;
        let p = sheet("A4_65", dpi);
        let (right, first) = (drawn(&p, 0, dpi), picture(&p, 0, dpi));
        let two = 2_000 * dpi as usize / 25_400;
        let line = smallest_line(&first, dpi as usize);
        let wrong = [
            ("2 mm to the right", moved(&first, |x, y| Some((x.checked_sub(two)?, y)))),
            ("2 mm down", moved(&first, |x, y| Some((x, y.checked_sub(two)?)))),
            ("scaled to 97 %", moved(&first, |x, y| Some((x * 100 / 97, y * 100 / 97)))),
            ("one line of small print missing", moved(&first, |x, y| (!((line.0..line.1).contains(&x) && (line.2..line.3).contains(&y))).then_some((x, y)))),
            ("page 2 instead of page 1", picture(&p, 1, dpi)),
        ];
        for (k, (what, made)) in wrong.iter().enumerate() {
            let m = printed(&format!("wrong-{k}"), 1, dpi, &mut |_, _| made.clone());
            said.push((format!("wrong: {what}"), worst(&right, &m[0]), false));
        }
        for (what, at, _) in &said {
            println!("worst piece {at:.3}, limit {LIMIT}: {what}");
        }
        for (what, at, good) in &said {
            assert_eq!(*at <= LIMIT, *good, "{what}: {at:.3}");
        }
    }

    #[test]
    fn a_printer_that_is_not_there_is_said() {
        let job = Print { name: "x", pages: 1, size: (210_000, 297_000), most_dpi: 300, to_file: None };
        let e = print("No Such Printer 7", &job, &mut |_, _| Err("asked".into())).unwrap_err();
        assert_eq!(e.kind, bookledger_print::transport::FaultKind::NotFound, "{e}");
    }
}
