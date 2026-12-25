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

#[cfg(windows)]
mod windows {
    use super::*;
    use bookledger_print::pages::{print, Job as Print, Picture};
    use hayro::hayro_syntax::Pdf as File;

    const PRINTER: &str = "Microsoft Print to PDF";

    /// Needs that printer: `.github/workflows/rust-page.yml` runs it.
    #[test]
    #[ignore]
    fn windows_prints_the_pages_as_they_were_drawn() {
        let dir = std::env::var_os("PAGE_OUT").map_or_else(std::env::temp_dir, Into::into);
        for (name, dpi) in [("A4_65", 600), ("A4_40", 300)] {
            let p = sheet(name, dpi);
            let to = dir.join(format!("printed-{name}.pdf"));
            let _ = std::fs::remove_file(&to);
            let mut asked = Vec::new();
            let t = std::time::Instant::now();
            let job = Print { name: "labels", pages: p.pages, size: p.size(0).unwrap(), most_dpi: dpi, to_file: Some(&to) };
            print(PRINTER, &job, &mut |i, at| {
                asked.push((i, at));
                let (width, height, dots) = p.draw(i, at).ok_or("no such page")?;
                Ok(Picture { width, height, dots })
            })
            .unwrap();
            println!("{name}: {} pages at {:?} in {:?}", p.pages, asked, t.elapsed());
            assert_eq!(asked, (0..p.pages).map(|i| (i, dpi)).collect::<Vec<_>>());

            // the printer's own program may still be writing
            let read = || std::fs::read(&to).ok().and_then(|b| File::new(b).ok()).filter(|f| f.pages().len() == p.pages);
            let file = (0..60).find_map(|_| read().or_else(|| { std::thread::sleep(std::time::Duration::from_millis(500)); None })).expect("a whole PDF with all pages");
            let made = hayro::render_pdf(&file, dpi as f32 / 72.0, Default::default(), None).unwrap();
            for (i, m) in made.iter().enumerate() {
                let (w, h, ours) = p.draw(i, dpi).unwrap();
                let theirs: Vec<u8> = m.data().iter().flat_map(|c| [c.b, c.g, c.r, c.a]).collect();
                let (tw, th) = (usize::from(m.width()), usize::from(m.height()));
                assert!(tw.abs_diff(w as usize) <= 6 && th.abs_diff(h as usize) <= 6, "{name} page {i}: {tw} x {th}, drawn {w} x {h}");
                let ((w, h, a), (tw, th, b)) = (coarse(&dark(&ours), w as usize, dpi as usize / 100), coarse(&dark(&theirs), tw, dpi as usize / 100));
                // how much of the ink lies elsewhere, when theirs is moved by so many dots of 0.25 mm
                let off = |dx: usize, dy: usize| {
                    let (mut miss, mut ink) = (0u64, 0u64);
                    for y in 0..h.min(th) - dy {
                        for x in 0..w.min(tw) - dx {
                            let (a, b) = (a[y * w + x], b[(y + dy) * tw + x + dx]);
                            miss += u64::from(a.abs_diff(b));
                            ink += u64::from(a);
                        }
                    }
                    miss as f64 / ink as f64
                };
                let all = [off(0, 0), off(4, 0), off(0, 4)];
                println!("{name} page {i}: not in place {:.3}, moved by 1 mm {:.3} and {:.3}", all[0], all[1], all[2]);
                assert!(all[0] < 0.35 && all[1] > 2.0 * all[0] && all[2] > 2.0 * all[0], "{name} page {i}: {all:?}");
            }
        }
    }

    #[test]
    fn a_printer_that_is_not_there_is_said() {
        let job = Print { name: "x", pages: 1, size: (210_000, 297_000), most_dpi: 300, to_file: None };
        let e = print("No Such Printer 7", &job, &mut |_, _| Err("asked".into())).unwrap_err();
        assert_eq!(e.kind, bookledger_print::transport::FaultKind::NotFound, "{e}");
    }
}
