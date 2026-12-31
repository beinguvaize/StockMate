//! `--receipt-preview DIR`: saves real bills in the sample shop (in memory) and writes
//! each receipt as the printer would get it, for both paper widths:
//!   NAME-80mm.png / NAME-58mm.png   the picture sent in raster mode (1 px = 1 dot)
//!   NAME-80mm.bin / NAME-58mm.bin   the raster job's bytes (ESC/POS, GS v 0)
//!   NAME-80mm-text.bin / .txt       the text-mode job and what it prints
//! Nothing is sent anywhere; the shop and its details are made up.

use crate::bill::{Bill, Line, TaxMode};
use crate::clock::Stamp;
use crate::money::{GST, INR};
use crate::printer::{self, Look, Mode};
use crate::raster::Typesetter;
use crate::receipt::{self, Paper, Receipt, Words};
use crate::store::{MemoryStore, Method, Shift, SqlStore, TillStore};
use std::path::Path;

fn product_line(s: &SqlStore, code: &str, qty: i64) -> Line {
    let (found, _) = s.search_products(code, 20);
    let p = found.into_iter().find(|p| p.code == code).unwrap_or_else(|| panic!("sample product {code}"));
    Line { product_id: p.id, name: p.name, code: p.code, qty, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost }
}

fn shop_store(mode: TaxMode) -> SqlStore {
    let mut s = MemoryStore::sample();
    let shop = receipt::sample_shop();
    for (k, v) in [("shop_address", shop.address), ("shop_phone", shop.phone), ("shop_upi_id", shop.upi_id), ("tax_mode", mode.code().to_string())] {
        s.set_setting(k, &v).expect("setting");
    }
    let cashier = s.cashiers()[0].id;
    s.open_shift(Shift { id: String::new(), cashier_id: cashier, opened_at: Stamp::civil(2026, 12, 12, 9, 0, 330), opening_cash: 100_000, count_skipped: false }).expect("shift");
    s
}

/// Saves a bill paid as given; the last payment gets the rest (cash may be over: change).
fn save(s: &mut SqlStore, at: Stamp, lines: Vec<Line>, discount: i64, customer: Option<u32>, pays: &[(Method, i64)], cash_given: Option<i64>) -> String {
    let mode = s.tax_mode();
    let bill = Bill { lines, discount, customer_id: customer, mode };
    let total = bill.totals().total;
    let mut payments: Vec<(Method, i64)> = pays.to_vec();
    let rest = total - payments.iter().map(|p| p.1).sum::<i64>();
    let mut change = 0;
    if rest > 0 {
        payments.push((Method::Cash, rest));
        if let Some(g) = cash_given {
            change = (g - rest).max(0);
        }
    }
    s.save_bill(at, bill, payments, change).expect("save").id
}

fn write(dir: &Path, name: &str, r: &Receipt, words: &Words, ts: &mut Typesetter, out: &mut Vec<String>) -> std::io::Result<()> {
    let look = Look { words, currency: &INR, tax_label: GST.label };
    for paper in [Paper::Mm80, Paper::Mm58] {
        let tag = format!("{name}-{}mm", paper.code());
        let bm = printer::receipt_picture(r, &look, paper, ts);
        std::fs::write(dir.join(format!("{tag}.png")), bm.to_png())?;
        std::fs::write(dir.join(format!("{tag}.bin")), printer::raster_job(&bm))?;
        std::fs::write(dir.join(format!("{tag}-text.bin")), printer::receipt_job(r, &look, paper, Mode::Text, ts))?;
        let lines = receipt::text_lines(&receipt::ascii_rows(&receipt::rows(r, words, &INR, GST.label)), paper.cols());
        let txt: String = lines.iter().map(|l| format!("{}\n", l.text)).collect();
        std::fs::write(dir.join(format!("{tag}-text.txt")), txt)?;
        out.push(format!("{tag}: {} x {} dots", bm.w, bm.h));
    }
    Ok(())
}

pub fn run(dir: &Path) -> i32 {
    match run_inner(dir) {
        Ok(list) => {
            for l in &list {
                println!("{l}");
            }
            println!("receipt-preview: {} files in {}", list.len() * 4, dir.display());
            0
        }
        Err(e) => {
            eprintln!("receipt-preview: {e}");
            1
        }
    }
}

fn run_inner(dir: &Path) -> std::io::Result<Vec<String>> {
    std::fs::create_dir_all(dir)?;
    let words = Words::english();
    let mut ts = Typesetter::new();
    let mut out = Vec::new();
    let at = |h, m| Stamp::civil(2026, 12, 12, h, m, 330);

    // INCLUSIVE shop (the sample's default)
    let mut s = shop_store(TaxMode::Inclusive);
    // 1. the mockup bill: mixed items, a discount, cash with change
    let l = vec![product_line(&s, "ATTA-5", 1000), product_line(&s, "OIL-SF1", 2000), product_line(&s, "VEG-TOMATO", 750), product_line(&s, "SUG-ML1", 1000)];
    let id = save(
        &mut s,
        at(16, 5),
        l,
        1_000,
        None,
        &[],
        Some(80_000),
    );
    write(dir, "1-sale-cash", &s.bill_receipt(&id).expect("receipt"), &words, &mut ts, &mut out)?;
    // 2. split: UPI then cash
    let l = vec![product_line(&s, "RICE-BS5", 1000), product_line(&s, "DAL-HI1", 2000)];
    let id2 = save(&mut s, at(16, 12), l, 0, None, &[(Method::Upi, 50_000)], Some(50_000));
    write(dir, "2-split-upi-cash", &s.bill_receipt(&id2).expect("receipt"), &words, &mut ts, &mut out)?;
    // 3. Malayalam + Hindi names, and a long name that must wrap
    let mut long = product_line(&s, "OIL-SF5", 1000);
    long.name = "Sunflower oil premium refined double filtered 5 litre jar with free ladle".into();
    let l = vec![product_line(&s, "OIL-CN1", 1000), product_line(&s, "TEA-ML250", 2000), product_line(&s, "RICE-MT5", 1000), product_line(&s, "ATTA-HI10", 1000), product_line(&s, "SPC-HL1", 3000), long];
    let id3 = save(
        &mut s,
        at(16, 20),
        l,
        0,
        None,
        &[],
        Some(300_000),
    );
    write(dir, "3-malayalam-hindi-long", &s.bill_receipt(&id3).expect("receipt"), &words, &mut ts, &mut out)?;
    // 4. credit: a named customer, part paid in cash, the rest owed
    let cust = s.customers("")[0].id;
    let l = vec![product_line(&s, "SUG-HI1", 2000), product_line(&s, "DAL-MS1", 1000)];
    let id4 = save(&mut s, at(16, 31), l, 0, Some(cust), &[(Method::Credit, 10_000)], None);
    write(dir, "4-credit-customer", &s.bill_receipt(&id4).expect("receipt"), &words, &mut ts, &mut out)?;
    // 5. a return against bill 1 (one oil), refunded in cash
    let r = s.save_return(at(16, 40), &id, &[0, 1000, 0, 0], Method::Cash).expect("return");
    write(dir, "5-return", &s.return_receipt(&r.id).expect("return slip"), &words, &mut ts, &mut out)?;
    // 6. a reprint of a voided bill
    let l = vec![product_line(&s, "SALT-ML1", 1000)];
    let id6 = save(&mut s, at(16, 44), l, 0, None, &[], None);
    let owner = s.cashiers().into_iter().find(|c| c.role == crate::store::Role::Owner).expect("owner");
    s.void_bill(&id6, &owner, "wrong item", at(16, 45)).expect("void");
    write(dir, "6-reprint-voided", &s.bill_receipt(&id6).expect("receipt"), &words, &mut ts, &mut out)?;

    // 7. EXCLUSIVE shop: GST added on top
    let mut x = shop_store(TaxMode::Exclusive);
    let l = vec![product_line(&x, "ATTA-5", 1000), product_line(&x, "OIL-SF1", 1000)];
    let id7 = save(&mut x, at(17, 2), l, 500, None, &[], None);
    write(dir, "7-exclusive-gst", &x.bill_receipt(&id7).expect("receipt"), &words, &mut ts, &mut out)?;
    // 8. NONE (no GST shown)
    let mut n = shop_store(TaxMode::None);
    let l = vec![product_line(&n, "ATTA-5", 1000)];
    let id8 = save(&mut n, at(17, 9), l, 0, None, &[], None);
    write(dir, "8-no-gst", &n.bill_receipt(&id8).expect("receipt"), &words, &mut ts, &mut out)?;

    // the settings dialog's test slip
    for paper in [Paper::Mm80, Paper::Mm58] {
        let rows = receipt::test_rows(&s.shop(), &words, &INR, paper);
        let bm = crate::raster::render(&mut ts, &rows, paper);
        std::fs::write(dir.join(format!("9-test-slip-{}mm.png", paper.code())), bm.to_png())?;
    }
    // the shift summary (close shift, Ctrl+P), the close shift mockup's figures
    let sum = receipt::ShiftSummary {
        shop: s.shop(),
        counter: "Counter 1".into(),
        cashier: "Anil".into(),
        opened_at: at(9, 2),
        printed_at: at(21, 14),
        bills: 48,
        returns: 2,
        expected: [1_874_000, 986_000, 231_000, 148_000],
        opening_cash: 584_000,
        cash_sales: 1_350_000,
        cash_refunds: 60_000,
        counted: Some(1_869_000),
        note: "Gave Rs 50 change twice on bill 188".into(),
        sales: 2_715_000,
        refunds: 60_000,
        discounts: 41_000,
        waiting: 0,
        held: 0,
    };
    for paper in [Paper::Mm80, Paper::Mm58] {
        let rows = receipt::shift_rows(&sum, &words, &INR);
        let bm = crate::raster::render(&mut ts, &rows, paper);
        std::fs::write(dir.join(format!("10-shift-summary-{}mm.png", paper.code())), bm.to_png())?;
        let text = receipt::text_lines(&receipt::ascii_rows(&rows), paper.cols()).into_iter().map(|l| l.text).collect::<Vec<_>>().join("\n");
        std::fs::write(dir.join(format!("10-shift-summary-{}mm.txt", paper.code())), text + "\n")?;
    }
    Ok(out)
}

/// `--spool-check NAME EXPECTED`: lists the printers Windows has, sends a sample receipt
/// (raster job, 80 mm) to printer NAME through the spooler as RAW, and writes the same
/// bytes to EXPECTED so a test can compare what reached the printer's port.
pub fn spool_check(name: &str, expected: &Path) -> i32 {
    match crate::transport::installed_printers() {
        Ok(v) => println!("printers: {v:?}"),
        Err(f) => println!("printers: could not list: {f}"),
    }
    let mut s = shop_store(TaxMode::Inclusive);
    let l = vec![product_line(&s, "OIL-CN1", 1000), product_line(&s, "RICE-BS5", 1000)];
    let id = save(&mut s, Stamp::civil(2026, 12, 12, 16, 5, 330), l, 0, None, &[], None);
    let r = s.bill_receipt(&id).expect("receipt");
    let words = Words::english();
    let look = Look { words: &words, currency: &INR, tax_label: GST.label };
    let bytes = printer::receipt_job(&r, &look, Paper::Mm80, Mode::Raster, &mut Typesetter::new());
    if let Err(e) = std::fs::write(expected, &bytes) {
        eprintln!("spool-check: {e}");
        return 1;
    }
    match crate::transport::open(&crate::printer::Target::Windows(name.to_string())).send("bookledger spool check", &bytes) {
        Ok(()) => {
            println!("spool-check: {} bytes handed to {name}", bytes.len());
            0
        }
        Err(f) => {
            println!("spool-check: {f}");
            1
        }
    }
}
