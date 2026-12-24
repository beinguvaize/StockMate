//! Labels, as a shop prints them. With `PAGE_OUT=<folder>` the PDFs are kept there, to look at and to scan.

use bookledger_page::labels::{pdf, test_page, Job, Label, Look, Looks, Price, Sheet};
use bookledger_page::Pdf;

fn job(sheet: &str) -> Job {
    Job { shop: "Sample Store സാമ്പിൾ".into(), sheet: Sheet::named(sheet).unwrap(), looks: Looks::default(), dpi: if sheet.starts_with("A4") { 600 } else { 203 }, shift: (0, 0), skip: 0 }
}

fn label(name: &str, barcode: &str) -> Label {
    Label { name: name.into(), code: "SKU-1".into(), barcode: barcode.into(), price: Some(Price::Mrp(12_345_00)), copies: 1 }
}

fn keep(name: &str, p: &Pdf) {
    if let Ok(to) = std::env::var("PAGE_OUT") {
        std::fs::create_dir_all(&to).unwrap();
        std::fs::write(std::path::Path::new(&to).join(format!("labels-{name}.pdf")), &p.bytes).unwrap();
    }
}

#[test]
fn every_size_of_the_web_with_the_usual_codes() {
    let labels = [label("Coconut oil വെളിച്ചെണ്ണ 1 L", "4006381333931"), label("Rice", "2912345678902"), label("Tea", "890123456789"), label("Loose sugar", "SUGAR-01"), label("नमक", "1234")];
    for name in Sheet::NAMES {
        let p = pdf(&labels, &job(name)).unwrap();
        keep(name, &p);
        assert_eq!(p.problems, Vec::<String>::new(), "{name}");
        let per = Sheet::named(name).unwrap().per_page();
        assert_eq!(p.pages, 5usize.div_ceil(per), "{name}");
        let text = p.text.join(" ");
        for l in &labels {
            assert!(text.contains(&l.barcode), "{name}: {}", l.barcode);
        }
        assert_eq!(text.matches("MRP ₹12,345.00").count(), 5, "{name}: {text}");
        assert_eq!(text.matches("Incl. of all taxes").count(), 5);
    }
}

#[test]
fn mrp_is_printed_only_for_an_mrp() {
    let mut l = label("Rice", "1234");
    let text = |l: &Label| pdf(std::slice::from_ref(l), &job("T50")).unwrap().text.join(" ");
    l.price = Some(Price::Ours { paise: 4_550, with_tax: true });
    let t = text(&l);
    assert!(t.contains("₹45.50") && !t.contains("MRP") && t.contains("Incl. of all taxes"), "{t}");
    l.price = Some(Price::Ours { paise: 4_550, with_tax: false });
    assert!(!text(&l).contains("Incl."));
    l.price = None;
    let t = text(&l);
    assert!(!t.contains('₹') && !t.contains("Incl."), "{t}");
}

#[test]
fn copies_and_a_sheet_that_is_begun() {
    let mut j = job("A4_65");
    let mut a = label("Rice", "1234");
    a.copies = 60;
    let mut none = label("Tea", "5678");
    none.copies = 0;
    let mut b = label("Salt", "9012");
    b.copies = 10;
    let labels = [a, none, b];
    let count = |p: &Pdf, w: &str| p.text.iter().map(|t| t.matches(w).count()).collect::<Vec<_>>();
    let p = pdf(&labels, &j).unwrap();
    assert_eq!((count(&p, "Rice"), count(&p, "Tea"), count(&p, "Salt")), (vec![60, 0], vec![0, 0], vec![5, 5]));
    j.skip = 10;
    let p = pdf(&labels, &j).unwrap();
    assert_eq!((count(&p, "Rice"), count(&p, "Salt")), (vec![55, 5], vec![0, 10]));
    keep("begun", &p);
    // as many as a sheet has: a new one
    j.skip = 65;
    assert_eq!(count(&pdf(&labels, &j).unwrap(), "Rice"), [60, 0]);
}

#[test]
fn what_does_not_fit_is_told() {
    let j = job("T38");
    let long = "A very long name of a product that nobody can print on a small label";
    let p = pdf(&[label(long, "4006381333931")], &j).unwrap();
    keep("long", &p);
    assert!(p.problems.is_empty() && p.text[0].contains("A very long") && p.text[0].contains('…'), "{:?}", p.text);
    // too many signs for bars that a scanner can read: the label comes without
    let p = pdf(&[label("Rice", "ABCDEFGHIJKLMNOPQRSTUVWXYZ"), label("Tea", "4006381333931")], &j).unwrap();
    assert_eq!(p.problems, ["Rice: the barcode ABCDEFGHIJKLMNOPQRSTUVWXYZ is too long for this label and is left out."]);
    assert!(p.pages == 2 && p.text[0].contains("Rice") && !p.text[0].contains("ABCDEF"));
    let p = pdf(&[label("Rice", "കടല")], &j).unwrap();
    assert!(p.problems[0].contains("cannot be a barcode"), "{:?}", p.problems);
    let mut big = j.clone();
    big.looks.name = Look { on: true, size: 30.0, bold: true };
    assert!(pdf(&[label("Rice", "1234")], &big).unwrap().problems[0].contains("no room for the barcode"));
    big.looks.price.size = 60.0;
    assert!(pdf(&[label("Rice", "1234")], &big).unwrap().problems[0].contains("too high"));
    assert!(pdf(&[label("Rice 米", "1234")], &j).unwrap().problems[0].contains("米"));
}

#[test]
fn sizes_and_numbers_that_cannot_be() {
    for name in Sheet::NAMES {
        assert_eq!(Sheet::named(name).unwrap().fault(), None, "{name}");
        keep(&format!("test-{name}"), &test_page(&job(name)).unwrap());
    }
    let bad = |f: fn(&mut Sheet)| {
        let mut j = job("A4_65");
        f(&mut j.sheet);
        assert!(j.sheet.fault().is_some());
        (pdf(&[label("Rice", "1234")], &j).unwrap_err(), test_page(&j).unwrap_err()).0
    };
    assert_eq!(bad(|s| s.cols = 6), "The labels need 245.8 x 286.3 mm, the page has 210.0 x 297.0 mm.");
    bad(|s| s.rows = 0);
    bad(|s| s.label.0 = -1);
    bad(|s| s.gap.0 = i64::MAX);
    bad(|s| s.label.1 = 5_000);
    let mut l = label("Rice", "1234");
    l.copies = usize::MAX;
    assert!(pdf(&[l.clone(), l.clone()], &job("T38")).is_err());
    l.copies = 0;
    assert!(pdf(&[l], &job("T38")).is_err() && pdf(&[], &job("T38")).is_err());
}

#[test]
#[ignore = "a measurement"]
fn a_thousand_labels() {
    let labels: Vec<Label> = (0..1000).map(|n| label(&format!("Product {n}"), &format!("{n:06}"))).collect();
    for name in ["T38x2", "A4_65"] {
        let t = std::time::Instant::now();
        let p = pdf(&labels, &job(name)).unwrap();
        println!("{name}: {} pages, {} KB in {:?}", p.pages, p.bytes.len() / 1024, t.elapsed());
    }
}
