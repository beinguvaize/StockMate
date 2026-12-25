//! Pages as pictures, and through a real Windows printer driver: "Microsoft Print to PDF" writes what
//! it was sent into a file, which is read back and laid over our own drawing.

use bookledger_page::labels::{self, Job, Label, Looks, Price, Sheet};
use bookledger_page::barcode::Barcode;
use bookledger_page::Pdf;
use bookledger_print::pages::{cut, Picture, Reach};

fn sheet(name: &str, dpi: u32) -> Pdf {
    let label = |name: &str, barcode: &str, copies| Label { name: name.into(), code: "SKU-1".into(), barcode: barcode.into(), price: Some(Price::Mrp(12_345_00)), copies };
    let job = Job { shop: "Sample Store".into(), sheet: Sheet::named(name).unwrap(), looks: Looks::default(), dpi, shift: (0, 0), skip: 0 };
    labels::pdf(&[label("Coconut oil വെളിച്ചെണ്ണ 1 L", "4006381333931", 60), label("नमक", "1234", 10)], &job).unwrap()
}

fn picture(p: &Pdf, page: usize, dpi: u32) -> Picture {
    let (width, height, dots) = p.draw(page, dpi).unwrap();
    Picture { width, height, dots }
}

/// What the barcodes of the first two labels of a sheet hold: 60 labels of one, then 10 of the other.
const FIRST: &str = "4006381333931";

/// Is `value` there as bars, in the part `left..right` of at least `rows` rows one below the other? As a
/// scanner sees it: black that is black (200 of 255), white that is white, and each bar and gap as wide
/// as it should be, to a third of the thinnest one. And the white that a scanner needs on both sides of
/// the bars, all of it: only the dot next to a bar may be grey, where a page was read back.
fn scans(dark: &[u8], width: usize, (left, right): (usize, usize), value: &str, rows: usize) -> bool {
    let want = Barcode::new(value).unwrap();
    let reads = |row: &[u8]| {
        let (Some(first), Some(last)) = (row.iter().position(|d| *d > 127), row.iter().rposition(|d| *d > 127)) else { return false };
        let runs: Vec<&[u8]> = row[first..=last].chunk_by(|a, b| (*a > 127) == (*b > 127)).collect();
        if runs.len() != want.widths.len() {
            return false;
        }
        let one = (last + 1 - first) as f64 / f64::from(want.modules());
        // a dot less than it should be: the first bar may have been rounded to the one before. Never below 0,
        // as every bar and gap has a dot at least
        let quiet = |modules: u32| (f64::from(modules) * one) as usize - 1;
        let (before, after) = (quiet(want.quiet().0), quiet(want.quiet().1));
        let white = |d: &[u8]| d.iter().all(|d| *d < 55);
        let alone = first >= before && last + after < row.len() && white(&row[first - before..first - 1]) && white(&row[last + 2..=last + after]);
        alone
            && runs.iter().zip(&want.widths).enumerate().all(|(i, (run, w))| {
                let clear = if i % 2 == 0 { run.iter().max() > Some(&200) } else { run.iter().min() < Some(&55) };
                clear && (run.len() as f64 / one - f64::from(*w)).abs() < 0.34
            })
    };
    let mut together = 0;
    dark.chunks_exact(width).any(|row| {
        together = if reads(&row[left..right]) { together + 1 } else { 0 };
        together >= rows
    })
}

/// Of the first label of A4_65, left and right in dots; and 4 mm in rows.
fn first_label(dpi: usize) -> ((usize, usize), usize) {
    let dots = |um: usize| um * dpi / 25_400;
    ((dots(4_700), dots(42_800)), dots(4_000))
}

/// Does its barcode scan? Only the rows of this label: those below it have the same one.
fn first_scans(dark: &[u8], width: usize, dpi: usize) -> bool {
    let (part, rows) = first_label(dpi);
    let (top, bottom) = (10_700 * dpi / 25_400, 31_900 * dpi / 25_400);
    scans(&dark[top * width..bottom * width], width, part, FIRST, rows)
}

/// The page with the second bar of that barcode, one of the thinnest, taken away over the whole label.
fn one_bar_less(p: &Picture, dpi: usize) -> Picture {
    let ((left, right), _) = first_label(dpi);
    let w = p.width as usize;
    let all = dark(&p.dots);
    let bars = all.chunks_exact(w).find(|r| scans(r, w, (left, right), FIRST, 1)).unwrap();
    let from = (left + 1..right).filter(|x| bars[*x] > 127 && bars[x - 1] <= 127).nth(1).unwrap();
    let to = (from..right).find(|x| bars[*x] <= 127).unwrap();
    let mut out = p.clone();
    for y in 10_700 * dpi / 25_400..31_900 * dpi / 25_400 {
        out.dots[(y * w + from) * 4..(y * w + to) * 4].fill(255);
    }
    out
}

/// The page with a thin line in the white beside the first label's bars, as dark as `ink` of 255.
fn line_beside(p: &Picture, dpi: usize, before: bool, ink: u8) -> Picture {
    let ((left, right), _) = first_label(dpi);
    let w = p.width as usize;
    let all = dark(&p.dots);
    let bars = all.chunks_exact(w).find(|r| scans(r, w, (left, right), FIRST, 1)).unwrap();
    let at = |d: &u8| *d > 127;
    // 1 mm from the bars, 0.2 mm thick
    let (one, thick) = (dpi * 10 / 254, dpi * 2 / 254);
    let from = if before { left + bars[left..right].iter().position(at).unwrap() - one } else { left + bars[left..right].iter().rposition(at).unwrap() + one - thick };
    let mut out = p.clone();
    for y in 10_700 * dpi / 25_400..31_900 * dpi / 25_400 {
        out.dots[(y * w + from) * 4..(y * w + from + thick) * 4].fill(255 - ink);
    }
    out
}

fn half_as_dark(p: &Picture) -> Picture {
    Picture { dots: p.dots.iter().map(|d| 255 - (255 - d) / 2).collect(), ..*p }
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

/// The look at the bars itself: every single bar that is missing, and grey ones, are found.
#[test]
fn a_barcode_with_any_bar_missing_does_not_scan() {
    let dpi = 600;
    let p = picture(&sheet("A4_65", dpi), 0, dpi);
    let (all, w) = (dark(&p.dots), p.width as usize);
    let (part, rows) = first_label(dpi as usize);
    assert!(first_scans(&all, w, 600));
    assert!(!first_scans(&dark(&one_bar_less(&p, 600).dots), w, 600), "the labels below still have theirs");
    assert!(!first_scans(&dark(&half_as_dark(&p).dots), w, 600));
    for (before, ink) in [(true, 255), (false, 255), (true, 120), (false, 120), (true, 60), (false, 60)] {
        assert!(!first_scans(&dark(&line_beside(&p, 600, before, ink).dots), w, 600), "a line beside the bars, before {before}, {ink} dark");
    }
    assert!(!scans(&all, w, part, "4006381333948", rows), "another product");
    // a row of the bars
    let is = |row: &[u8]| scans(row, w, part, FIRST, 1);
    let bars = all.chunks_exact(w).find(|r| is(r)).unwrap();
    let mut at = part.0 + bars[part.0..].iter().position(|d| *d > 127).unwrap();
    let mut n = 0;
    for run in bars[at..part.1].chunk_by(|a, b| (*a > 127) == (*b > 127)) {
        if run[0] > 127 {
            let mut one_less = bars.to_vec();
            one_less[at..at + run.len()].fill(0);
            assert!(!is(&one_less), "bar {n}");
            n += 1;
        }
        at += run.len();
    }
    assert_eq!(n, 30, "an EAN-13 has thirty bars");
    assert!(!is(&bars.iter().map(|d| d / 2).collect::<Vec<_>>()), "half as dark");
}

/// An office printer leaves out 3 to 5 mm on each side. The labels of A4_40 go to the edge of the sheet.
#[test]
fn a_sheet_with_ink_at_the_edge_is_told_for_a_printer_with_margins() {
    let dpi = 300;
    let mm = |mm: f64| (mm * 300.0 / 25.4).round() as i64;
    let with = |edge: f64| Reach { dpi: (dpi, dpi), left: mm(edge), top: mm(edge), width: 2480 - 2 * mm(edge), height: 3508 - 2 * mm(edge) };
    let look = |name, edge| { let p = sheet(name, dpi); cut(0, &picture(&p, 0, dpi), p.size(0).unwrap(), &with(edge)) };
    assert_eq!(look("A4_40", 0.0), None);
    let c = look("A4_40", 4.2).unwrap();
    println!("{c}");
    assert!((2_500..4_200).contains(&c.top), "{c}");
    assert_eq!(look("A4_65", 4.2), None, "this one keeps away from the edge");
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
    use bookledger_print::pages::{print, HandedToWindows, Job as Print, Stopped};
    use hayro::hayro_syntax::Pdf as File;

    const PRINTER: &str = "Microsoft Print to PDF";
    /// The dots an inch of that printer: its file is read at those, also when the page was drawn coarser.
    /// Its paper is 595.32 points wide, 2480.5 dots at 300: read at 300, the reader itself puts every
    /// stroke up to half a dot aside.
    const ITS_DPI: usize = 600;

    /// A page read back: how dark each square of 0.25 mm is, and each dot of the printer with the width.
    struct Read {
        coarse: (usize, usize, Vec<u8>),
        dots: (usize, Vec<u8>),
    }

    /// Prints with `draw`, and reads each page back.
    fn printed(name: &str, pages: usize, dpi: u32, draw: &mut dyn FnMut(usize, u32) -> Picture) -> Vec<Read> {
        let to = std::env::var_os("PAGE_OUT").map_or_else(std::env::temp_dir, std::path::PathBuf::from).join(format!("printed-{name}.pdf"));
        let _ = std::fs::remove_file(&to);
        let job = Print { name: "labels", pages, size: (210_000, 297_000), most_dpi: dpi, to_file: Some(&to), even_if_cut: false };
        let done = print(PRINTER, &job, &mut |i, at| {
            assert_eq!(at, dpi);
            Ok(draw(i, at))
        });
        assert_eq!(done, Ok(HandedToWindows));
        // the printer's own program may still be writing
        let read = || std::fs::read(&to).ok().and_then(|b| File::new(b).ok()).filter(|f| f.pages().len() == pages);
        let file = (0..60).find_map(|_| read().or_else(|| { std::thread::sleep(std::time::Duration::from_millis(500)); None })).expect("a whole PDF with all pages");
        let made = hayro::render_pdf(&file, ITS_DPI as f32 / 72.0, Default::default(), None).unwrap();
        made.iter()
            .map(|m| {
                let dots: Vec<u8> = m.data().iter().flat_map(|c| [c.b, c.g, c.r, c.a]).collect();
                let (wide, all) = (m.width().into(), dark(&dots));
                Read { coarse: coarse(&all, wide, ITS_DPI / 100), dots: (wide, all) }
            })
            .collect()
    }

    fn look(made: &Picture, dpi: u32) -> (usize, usize, Vec<u8>) {
        coarse(&dark(&made.dots), made.width as usize, dpi as usize / 100)
    }

    fn drawn(p: &Pdf, page: usize, dpi: u32) -> (usize, usize, Vec<u8>) {
        look(&picture(p, page, dpi), dpi)
    }

    fn first_reads(m: &Read) -> bool {
        first_scans(&m.dots.1, m.dots.0, ITS_DPI)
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
                said.push((format!("right: {name}, page {i}"), worst(&drawn(&p, i, dpi), &m.coarse), true));
                assert!((name, i) != ("A4_65", 0) || first_reads(m), "the barcode does not scan");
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
            said.push((format!("wrong: {what}"), worst(&right, &m[0].coarse), false));
        }
        // what `worst` does not see, the bars do: one thin bar less, and ink half as dark
        let bars = [
            ("one thin bar less", one_bar_less(&first, dpi as usize)),
            ("half as dark", half_as_dark(&first)),
            ("a black line in the white before the bars", line_beside(&first, dpi as usize, true, 255)),
            ("a grey line in the white behind the bars", line_beside(&first, dpi as usize, false, 120)),
        ];
        for (k, (what, made)) in bars.iter().enumerate() {
            let m = printed(&format!("bars-{k}"), 1, dpi, &mut |_, _| made.clone());
            println!("bars: {what}: scans {}, worst piece {:.3}", first_reads(&m[0]), worst(&right, &m[0].coarse));
            assert!(!first_reads(&m[0]), "{what}");
        }
        for (what, at, _) in &said {
            println!("worst piece {at:.3}, limit {LIMIT}: {what}");
        }
        for (what, at, good) in &said {
            assert_eq!(*at <= LIMIT, *good, "{what}: {at:.3}");
        }
    }

    /// Ink up to all four edges: it is all there, and a printer that leaves out 3 mm on one side is found.
    #[test]
    #[ignore]
    fn windows_prints_up_to_the_edges() {
        let dpi = 300;
        let mut page = picture(&sheet("A4_40", dpi), 0, dpi);
        let (w, h) = (page.width as usize, page.height as usize);
        let mm = |mm: usize| mm * dpi as usize * 10 / 254;
        // short strokes, 3 mm long and 1 mm thick, every 20 mm, from the edge inwards
        for (x, y) in (0..h).flat_map(|y| (0..w).map(move |x| (x, y))) {
            let (dx, dy) = (x.min(w - 1 - x), y.min(h - 1 - y));
            if dx < mm(3) && y % mm(20) < mm(1) || dy < mm(3) && x % mm(20) < mm(1) {
                page.dots[(y * w + x) * 4..][..3].fill(0);
            }
        }
        let right = look(&page, dpi);
        let three = mm(3);
        let mut said = vec![("right: ink up to the edges", page.clone(), true)];
        for (what, keep) in [
            ("wrong: 3 mm cut on the left", Box::new(move |x: usize, _: usize| x >= three) as Box<dyn Fn(usize, usize) -> bool>),
            ("wrong: 3 mm cut at the top", Box::new(move |_, y| y >= three)),
            ("wrong: 3 mm cut on the right", Box::new(move |x, _| x < w - three)),
            ("wrong: 3 mm cut at the bottom", Box::new(move |_, y| y < h - three)),
        ] {
            said.push((what, moved(&page, |x, y| keep(x, y).then_some((x, y))), false));
        }
        let at: Vec<f64> = said.iter().enumerate().map(|(k, s)| worst(&right, &printed(&format!("edges-{k}"), 1, dpi, &mut |_, _| s.1.clone())[0].coarse)).collect();
        for ((what, ..), at) in said.iter().zip(&at) {
            println!("worst piece {at:.3}, limit {LIMIT}: {what}");
        }
        for ((what, _, good), at) in said.iter().zip(&at) {
            assert_eq!(*at <= LIMIT, *good, "{what}: {at:.3}");
        }
    }

    /// A real job of the driver that fails on its second page.
    #[test]
    #[ignore]
    fn a_fault_on_the_second_page_is_not_called_unprinted() {
        let to = std::env::temp_dir().join("printed-half.pdf");
        let p = sheet("A4_65", 300);
        let mut job = Print { name: "x", pages: 2, size: (210_000, 297_000), most_dpi: 300, to_file: Some(&to), even_if_cut: true };
        let mut fail_at = |job: &Print, page: usize| print(PRINTER, job, &mut |i, dpi| if i == page { Err("no more".into()) } else { Ok(picture(&p, i, dpi)) });
        let Err(Stopped::MaybePartlyPrinted(e)) = fail_at(&job, 1) else { panic!("page 2") };
        assert!(e.detail.contains("no more (page 2 of 2)"), "{e}");
        assert!(matches!(fail_at(&job, 0), Err(Stopped::NothingPrinted(_))), "page 1");
        // all pages are looked at before the first is printed
        job.even_if_cut = false;
        assert!(matches!(fail_at(&job, 1), Err(Stopped::NothingPrinted(_))), "seen before");
        let _ = std::fs::remove_file(&to);
    }

    #[test]
    fn a_printer_that_is_not_there_is_said() {
        let job = Print { name: "x", pages: 1, size: (210_000, 297_000), most_dpi: 300, to_file: None, even_if_cut: false };
        let Err(Stopped::NothingPrinted(e)) = print("No Such Printer 7", &job, &mut |_, _| Err("asked".into())) else { panic!() };
        assert_eq!(e.kind, bookledger_print::transport::FaultKind::NotFound, "{e}");
    }
}
