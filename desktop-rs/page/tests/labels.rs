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
    // 14 points are the most, as on the web
    big.looks.name = Look { on: true, size: 30.0, bold: true };
    assert_eq!(pdf(&[label("Rice", "1234")], &big).unwrap().problems, Vec::<String>::new());
    big.looks.price.size = 60.0;
    assert!(pdf(&[label("Rice", "1234")], &big).unwrap().problems[0].contains("no room for the barcode"));
    (big.looks.shop.size, big.looks.code) = (14.0, Look { on: true, size: 14.0, bold: true });
    assert!(pdf(&[label("Rice", "1234")], &big).unwrap_err().contains("too high for the label. The label is not printed"));
    assert!(pdf(&[label("Rice 米", "1234")], &j).unwrap().problems[0].contains("米"));
}

#[test]
fn a_line_break_in_a_name_is_printed_as_a_space() {
    for (name, shown) in [("Rice\n5 kg", "Rice 5 kg"), ("Rice\r\n\r\n5\u{0}\tkg", "Rice 5 kg"), ("Rice\u{2028}5\u{b}kg", "Rice 5 kg")] {
        let mut l = label(name, "1234");
        l.code = "SKU\n1".into();
        let mut j = job("T50");
        j.looks.code.on = true;
        let p = pdf(&[l], &j).unwrap();
        assert!(p.text[0].contains(shown) && p.text[0].contains("SKU 1"), "{:?}", p.text);
        assert_eq!(p.problems, ["name", "code"].map(|w| format!("{shown}: the {w} has a line break in it. It is printed in one line.")));
    }
    let mut j = job("T50");
    j.shop = "Sample\nStore".into();
    let p = pdf(&[label("Rice", "1234")], &j).unwrap();
    assert!(p.text[0].contains("Sample Store") && p.problems.len() == 1 && p.problems[0].contains("shop's name"), "{:?}", p.problems);
}

#[test]
fn a_price_is_never_cut() {
    let mut j = job("T38");
    j.looks.price.size = 14.0;
    let mut dear = label("Gold", "1234");
    dear.price = Some(Price::Mrp(99_99_99_99_999_00));
    let p = pdf(std::slice::from_ref(&dear), &j).unwrap();
    keep("dear", &p);
    assert!(p.text[0].contains("MRP ₹99,99,99,99,999.00") && !p.text[0].contains('…'), "{:?}", p.text);
    // so narrow that it would be too small to read: the others come, this one does not
    j.sheet = Sheet { page: (15_000, 25_000), label: (15_000, 25_000), ..j.sheet };
    let mut cheap = label("Tea", "");
    cheap.price = Some(Price::Ours { paise: 10_00, with_tax: true });
    dear.barcode.clear();
    let p = pdf(&[dear.clone(), cheap], &j).unwrap();
    assert_eq!((p.pages, p.problems.len()), (1, 1));
    assert!(p.text[0].contains("₹10.00") && p.problems[0].starts_with("Gold: the price MRP ₹99,99,99,99,999.00 is too wide"), "{:?} {:?}", p.text, p.problems);
    assert!(pdf(&[dear], &j).unwrap_err().contains("not printed"));
}

#[test]
fn a_shift_that_pushes_something_off_the_paper() {
    let mut j = job("T38");
    let l = [label("Rice", "1234")];
    j.shift = (500, 500);
    assert_eq!(pdf(&l, &j).unwrap().problems, Vec::<String>::new());
    for far in [(0, 15_000), (0, -20_000), (25_000, 0), (-25_000, 0)] {
        j.shift = far;
        assert!(pdf(&l, &j).unwrap_err().contains("pushes the price"), "{far:?}");
    }
    // without a price it is only told, once
    j.shift = (0, 15_000);
    let two = Label { price: None, copies: 2, ..l[0].clone() };
    let p = pdf(&[two], &j).unwrap();
    assert_eq!((p.pages, p.problems), (2, vec!["Rice: the shift for the printer pushes a part of the label over the edge of the paper.".to_string()]));
    // on a sheet only the labels at the edge are pushed off
    let mut j = job("A4_40");
    j.shift = (0, 25_000);
    assert_eq!(pdf(&l, &j).unwrap().problems, Vec::<String>::new());
    j.skip = 39;
    assert!(pdf(&l, &j).is_err());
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
