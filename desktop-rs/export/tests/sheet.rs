//! With `EXPORT_OUT=<folder>` the files are kept there, to open and to read back.

use bookledger_export::sheet::{csv, file_name, xlsx, Cell, Column, Sheet};
use bookledger_export::Day;

const DAY: Day = Day { year: 2026, month: 12, day: 24 };

fn text(s: &str) -> Cell {
    Cell::Text(s.into())
}

fn sheet() -> Sheet {
    let column = |t: &str| Column { title: t.into(), width: 0 };
    Sheet {
        name: "Sales: April/May".into(),
        columns: ["Date", "Customer", "Barcode", "Qty", "Amount", "Bills"].map(column).into(),
        rows: vec![
            vec![Cell::Day(DAY), text("Ram & Sons, \"Retail\""), text("0012345"), Cell::Micro(1_250_000), Cell::Money(123_456_789), Cell::Count(3)],
            vec![Cell::Day(DAY), text("=HYPERLINK(\"http://x\")"), text("+91 98000 00000"), Cell::Micro(5_000_000), Cell::Money(-10), Cell::Empty],
            vec![Cell::Empty, text("സുധ\nരണ്ടാം വരി"), text(" x"), Cell::Micro(1), Cell::Money(9_99_99_99_99_999_99), Cell::Count(0)],
        ],
        total: Some(vec![text("Total"), Cell::Empty, Cell::Empty, Cell::Empty, Cell::Money(10_000), Cell::Count(3)]),
    }
}

#[test]
fn a_csv_as_the_webs() {
    let out = String::from_utf8(csv(&sheet()).unwrap()).unwrap();
    assert_eq!(
        out,
        "\u{feff}Date,Customer,Barcode,Qty,Amount,Bills\n\
         2026-12-24,\"Ram & Sons, \"\"Retail\"\"\",0012345,1.25,1234567.89,3\n\
         2026-12-24,\"'=HYPERLINK(\"\"http://x\"\")\",'+91 98000 00000,5,-0.10,\n\
         ,\"സുധ\nരണ്ടാം വരി\",\" x\",0.000001,999999999999.99,0\n\
         Total,,,,100.00,3\n"
    );
}

#[test]
fn a_text_in_a_csv_is_never_a_formula() {
    let one = |c: Cell| {
        let s = Sheet { name: "x".into(), columns: vec![Column { title: "t".into(), width: 0 }], rows: vec![vec![c]], total: None };
        String::from_utf8(csv(&s).unwrap()).unwrap().strip_prefix("\u{feff}t\n").unwrap().trim_end_matches('\n').to_string()
    };
    for t in ["-2+3", "+919800000000", "+91 98000 00000", "=1+1", "@SUM(1)", "-A1", "+1", "＝1+1", "\u{200b}=1+1"] {
        assert_eq!(one(text(t)), format!("'{t}"));
    }
    assert_eq!(one(text("\u{0}=1+1")), "'=1+1");
    assert_eq!(one(text("\t=1+1")), "'\t=1+1");
    for t in ["-", "Ram - Sons", "12-A", "a=b", "9800000000"] {
        assert_eq!(one(text(t)), t);
    }
    // figures are figures, also below zero
    assert_eq!(one(Cell::Money(-250_00)), "-250.00");
    assert_eq!(one(Cell::Micro(-1_500_000)), "-1.5");
    assert_eq!(one(Cell::Count(-3)), "-3");
    // control signs go, a line break stays inside the quotes
    assert_eq!(one(text("A\u{0}s\u{7}h\u{1b}a\u{7f}")), "Asha");
    assert_eq!(one(text("a\r\nb\rc")), "\"a\nb\nc\"");
}

#[test]
fn an_excel_file() {
    let mut second = sheet();
    second.name = "sales  april may".into();
    let twins = ["Sales: April/May", "sales  april may", "", "History", "'a'", "A very long name of a sheet that nobody reads", "A very long name of a sheet that is cut"].map(|n| Sheet { name: n.into(), ..second.clone() });
    let bytes = xlsx(&twins).unwrap();
    assert!(bytes.starts_with(b"PK") && bytes.len() > 5_000);
    if let Ok(to) = std::env::var("EXPORT_OUT") {
        std::fs::create_dir_all(&to).unwrap();
        std::fs::write(std::path::Path::new(&to).join("sheets.xlsx"), bytes).unwrap();
        std::fs::write(std::path::Path::new(&to).join("sheet.csv"), csv(&sheet()).unwrap()).unwrap();
    }
}

#[test]
fn what_excel_cannot_keep_is_refused() {
    let with = |c: Cell| {
        let mut s = sheet();
        s.rows[1][4] = c;
        let (a, b) = (xlsx(std::slice::from_ref(&s)).unwrap_err(), csv(&s).unwrap_err());
        assert_eq!(a, b);
        a
    };
    assert_eq!(with(Cell::Money(10i64.pow(15))), "Sales: April/May, row 3: a number has more digits than Excel keeps.");
    with(Cell::Micro(i64::MIN));
    with(Cell::Day(Day { day: 31, month: 11, ..DAY }));
    with(text(&"a".repeat(32_768)));
    let mut s = sheet();
    s.rows[0].pop();
    assert!(xlsx(&[s.clone()]).is_err());
    s.rows = vec![vec![Cell::Empty; 6]; 1_048_575];
    assert!(xlsx(&[s]).unwrap_err().contains("too many"));
    assert!(xlsx(&[]).is_err());
}

#[test]
fn a_big_report() {
    let mut s = sheet();
    s.rows = (0..60_000).map(|n| vec![Cell::Day(DAY), text(&format!("Customer {}", n % 700)), text("0012345"), Cell::Micro(n), Cell::Money(n), Cell::Count(n)]).collect();
    let t = std::time::Instant::now();
    let len = xlsx(&[s]).unwrap().len();
    println!("60,000 rows: {} KB in {:?}", len / 1024, t.elapsed());
    assert_eq!(file_name("Sales register (April)", DAY), "sales-register-april-2026-12-24");
}
