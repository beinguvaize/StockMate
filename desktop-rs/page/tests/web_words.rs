//! The PDF against what the web prints for the same invoices (`web-invoices.json`, made by
//! `fixtures.test.jsx`): every word of every design, no more and no fewer.
//! `PAGE_OUT=<folder>` also writes the PDFs, to look at.

use bookledger_page::*;
use serde_json::Value;
use std::collections::BTreeMap;

const PIXEL: &[u8] = include_bytes!("pixel.png");

fn s(v: &Value) -> String {
    v.as_str().unwrap_or("").to_string()
}

/// A figure of the web in 10^-places, a half away from zero, from its shortest decimal text.
fn scaled(v: &Value, places: usize) -> i64 {
    let t = v.as_f64().unwrap_or(0.0).to_string();
    let (neg, t) = (t.starts_with('-'), t.trim_start_matches('-'));
    let (whole, part) = t.split_once('.').unwrap_or((t, ""));
    let digits: Vec<i64> = part.bytes().map(|b| i64::from(b - b'0')).chain(std::iter::repeat(0)).take(places + 1).collect();
    let n = digits[..places].iter().fold(whole.parse::<i64>().unwrap(), |n, d| n * 10 + d) + i64::from(digits[places] >= 5);
    if neg { -n } else { n }
}

fn paise(v: &Value) -> i64 {
    scaled(v, 2)
}

fn invoice(d: &Value) -> Invoice {
    let (b, c, m, t, show) = (&d["business"], &d["buyer"], &d["meta"], &d["totals"], &d["show"]);
    let inter = m["isInterstate"] == true;
    let split = |v: &Value| if inter { By::Integrated(paise(&v["igst"])) } else { By::CentralState { central: paise(&v["cgst"]), state: paise(&v["sgst"]) } };
    let on = |k: &str| show[k] == true;
    Invoice {
        kind: match d["docKey"].as_str().unwrap() { "TAX_INVOICE" => DocKind::TaxInvoice, "BILL_OF_SUPPLY" => DocKind::BillOfSupply, _ => DocKind::Invoice },
        shop: Shop { name: s(&b["name"]), address: s(&b["address"]), phone: s(&b["phone"]), email: s(&b["email"]), gstin: s(&b["gstin"]), state: s(&b["state"]), upi: s(&b["upi"]), bank_name: s(&b["bank"]["name"]), account_no: s(&b["bank"]["account"]), ifsc: s(&b["bank"]["ifsc"]), logo: Some(PIXEL.to_vec()), signature: None },
        buyer: Buyer { name: s(&c["name"]), address: s(&c["address"]), ship_address: s(&c["shipAddress"]), gstin: s(&c["gstin"]), state: s(&c["state"]), phone: s(&c["phone"]) },
        number: s(&m["number"]), date: s(&m["date"]), due: s(&m["due"]), place_of_supply: s(&m["placeOfSupply"]), reverse_charge: m["reverseCharge"] == "Yes", eway: s(&m["eway"]), vehicle: s(&m["vehicle"]),
        lines: d["lines"].as_array().unwrap().iter().map(|l| Line { name: s(&l["name"]), note: s(&l["note"]), hsn: s(&l["hsn"]), unit: s(&l["unit"]), qty: Qty::from(scaled(&l["qty"], 6)), rate: scaled(&l["rate"], 6), discount: paise(&l["discount"]), discount_pct: scaled(&l["discountPct"], 6), taxable: paise(&l["taxable"]), tax_pct: scaled(&l["taxRate"], 6), total: paise(&l["total"]) }).collect(),
        rates: d["rateSummary"].as_array().unwrap().iter().map(|r| Rate { pct: scaled(&r["rate"], 6), taxable: paise(&r["taxable"]), tax: split(r), total: paise(&Value::from(["cgst", "sgst", "igst"].iter().map(|k| r[k].as_f64().unwrap()).sum::<f64>())) }).collect(),
        rows: d["discountRows"].as_array().map(|a| a.iter().map(|r| Row { label: s(&r["label"]), amount: if r["sign"] == "-" { -paise(&r["amount"]) } else { paise(&r["amount"]) } }).collect()),
        totals: Totals { taxable: paise(&t["taxable"]), tax: split(t), total_tax: paise(&t["totalTax"]), round_off: paise(&t["roundOff"]), payable: paise(&t["payable"]), paid: paise(&t["paid"]), balance: paise(&t["balance"]), previous: paise(&t["previous"]) },
        union_territory: d["labels"]["sgst"] == "UTGST",
        upi_uri: s(&d["upiUri"]),
        terms: d["terms"].as_array().unwrap().iter().map(s).collect(),
        footer: s(&d["footer"]), sign_label: s(&d["signLabel"]),
        custom: d["customFields"].as_array().unwrap().iter().map(|f| (s(&f["label"]), s(&f["value"]))).collect(),
        parts: Parts { logo: on("logo"), gstin: on("gstin"), hsn: on("hsn"), client_address: on("clientAddr"), phone: on("phone"), words: on("words"), terms: on("terms"), sign: on("sign"), note: on("desc"), party_balance: on("partyBalance"), bank: on("bank"), discount: on("discountCol"), unit: on("unitCol"), tax_table: match show["taxSummary"].as_str().unwrap() { "off" => TaxTable::Off, "beside" => TaxTable::Beside, _ => TaxTable::Below }, footer: on("thanks") },
        accent: "#1e3a5f".into(),
    }
}

fn cases() -> Vec<Value> {
    serde_json::from_str(include_str!("web-invoices.json")).unwrap()
}

/// How often each word is there. Capitals and the marks between words are the design's.
fn count<'a>(words: impl Iterator<Item = &'a str>) -> BTreeMap<String, i32> {
    let mut m = BTreeMap::new();
    for w in words.flat_map(|w| w.split(|c: char| c.is_whitespace() || c == '·')).map(|w| w.trim_end_matches([',', ':']).to_uppercase().replace('−', "-")).filter(|w| !w.is_empty()) {
        *m.entry(w).or_insert(0) += 1;
    }
    m
}

fn write(name: &str, bytes: &[u8]) {
    if let Some(dir) = std::env::var_os("PAGE_OUT") {
        std::fs::write(std::path::Path::new(&dir).join(name), bytes).unwrap();
    }
}

#[test]
fn every_design_says_what_the_web_says() {
    let mut wrong = Vec::new();
    for (k, c) in cases().iter().enumerate() {
        let inv = invoice(&c["data"]);
        for model in Model::ALL {
            let made = pdf(&inv, model).unwrap();
            assert_eq!((made.pages, &made.problems), (1, &Vec::new()), "{} {}", c["name"], model.id());
            write(&format!("{k}-{}.pdf", model.id()), &made.bytes);
            let web = count(c["words"][model.id()].as_array().unwrap().iter().map(|w| w.as_str().unwrap()));
            let text = made.text.join(" ");
            let mut here = count(text.split(' '));
            // the numbers of a list are not in the web's text
            for i in 1..=inv.terms.len() * usize::from(inv.parts.terms) {
                *here.entry(format!("{i}.")).or_insert(0) -= 1;
            }
            here.retain(|_, n| *n != 0);
            if web != here {
                let differ: Vec<String> = web.keys().chain(here.keys()).collect::<std::collections::BTreeSet<_>>().into_iter().filter(|w| web.get(*w) != here.get(*w)).map(|w| format!("{w}: web {}, here {}", web.get(w).unwrap_or(&0), here.get(w).unwrap_or(&0))).collect();
                wrong.push(format!("{} {}: {differ:?}", c["name"], model.id()));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

/// 120 items: more pages, the head of the table on each, nothing lost.
#[test]
fn a_long_invoice_goes_on_over_the_page() {
    let mut inv = invoice(&cases()[0]["data"]);
    let one = inv.lines[1].clone();
    inv.lines = (0..120).map(|i| Line { name: format!("Item-{i}"), ..one.clone() }).collect();
    for model in Model::ALL {
        let made = pdf(&inv, model).unwrap();
        write(&format!("long-{}.pdf", model.id()), &made.bytes);
        let n = count(made.text.iter().map(String::as_str));
        assert!((2..=6).contains(&made.pages), "{} {}", model.id(), made.pages);
        assert_eq!(n["DESCRIPTION"], made.pages as i32 - i32::from(!made.text.last().unwrap().contains("DESCRIPTION")), "{}", model.id());
        assert!((0..120).all(|i| n[&format!("ITEM-{i}")] == 1));
        assert!(made.text.iter().enumerate().all(|(i, p)| p.contains(&format!("Page {} of {}", i + 1, made.pages))));
    }
}

#[test]
fn what_a_shop_typed_is_never_template_text_and_a_broken_picture_costs_only_itself() {
    let mut inv = invoice(&cases()[0]["data"]);
    inv.shop.name = "#panic(\"x\") *A* $1$ [b] \\ <c> @d // e \"f\"".into();
    inv.shop.logo = Some(b"not a picture".to_vec());
    inv.accent = "red\"); #panic(".into();
    inv.lines[0].name = "தமிழ்".into();
    for model in Model::ALL {
        let made = pdf(&inv, model).unwrap();
        assert!(made.text[0].contains("#panic(\"x\") *A* $1$ [b] \\ <c> @d // e \"f\""), "{}", made.text[0]);
        assert_eq!(made.problems.len(), 2, "{:?}", made.problems);
        assert!(made.problems[0].contains("logo") && made.problems[1].contains('த'), "{:?}", made.problems);
    }
    inv.lines.clear();
    inv.rates.clear();
    assert!(Model::ALL.iter().all(|m| pdf(&inv, *m).is_ok()), "an invoice without lines");
}

#[test]
fn the_same_invoice_is_the_same_file() {
    let inv = invoice(&cases()[0]["data"]);
    assert!(pdf(&inv, Model::Modern).unwrap().bytes == pdf(&inv, Model::Modern).unwrap().bytes);
}

#[test]
fn amounts_in_words() {
    for (p, w) in [
        (0, "Rupees Zero Only"),
        (57_500, "Rupees Five Hundred and Seventy Five Only"),
        (1_050, "Rupees Ten and Fifty Paise Only"),
        (1_005, "Rupees Ten and Five Paise Only"),
        (100_000_000, "Rupees Ten Lakh Only"),
        (12_345_678_901, "Rupees Twelve Crore Thirty Four Lakh Fifty Six Thousand Seven Hundred and Eighty Nine and One Paise Only"),
        (123_400_000_000_000, "Rupees One Lakh Twenty Three Thousand Four Hundred Crore Only"),
    ] {
        assert_eq!(words(p), w);
    }
    // whole tens of paise: the web has lost the zero of these
    for (i, tens) in ["Ten", "Twenty", "Thirty", "Forty", "Fifty", "Sixty", "Seventy", "Eighty", "Ninety"].iter().enumerate() {
        assert_eq!(words(1_000 + 10 * (i as i64 + 1)), format!("Rupees Ten and {tens} Paise Only"));
        assert_eq!(words(10 * (i as i64 + 1)), format!("Rupees Zero and {tens} Paise Only"));
    }
}

/// Whatever a shop has saved, now or long ago, it gets one of the four, and it prints.
#[test]
fn every_saved_design_prints() {
    let inv = invoice(&cases()[0]["data"]);
    for (saved, model) in [
        ("model-classic", Model::Classic),
        ("model-modern", Model::Modern),
        ("model-bold", Model::Bold),
        ("model-compact", Model::Compact),
        // LEGACY_TEMPLATE_IDS of src/lib/printSettings.js
        ("classic", Model::Classic),
        ("modern", Model::Classic),
        ("compact", Model::Classic),
        ("letterhead", Model::Classic),
        ("emerald", Model::Classic),
        ("bold", Model::Classic),
        ("", Model::Classic),
        ("model-of-next-year", Model::Classic),
        ("null", Model::Classic),
        ("\u{0}\u{0d15} \"#", Model::Classic),
    ] {
        assert_eq!(Model::for_shop(saved), model, "{saved:?}");
        assert_eq!(pdf(&inv, Model::for_shop(saved)).unwrap().pages, 1, "{saved:?}");
    }
    let web = include_str!("../../../src/lib/printSettings.js");
    let line = web.lines().find(|l| l.contains("LEGACY_TEMPLATE_IDS = [")).unwrap();
    for id in line.split('\'').skip(1).step_by(2) {
        assert_eq!(Model::for_shop(id), Model::Classic, "{id}");
    }
    let models: Vec<&str> = web.lines().filter_map(|l| l.trim().strip_prefix("{ id: '")?.split('\'').next()).filter(|id| id.starts_with("model-")).collect();
    assert_eq!(models, Model::ALL.map(Model::id), "the web has other models now");
}

/// The colour of the bold design goes to the edges of the paper, where most printers cannot print; the
/// others keep away from it.
#[test]
fn the_bold_design_is_told_for_a_printer_with_margins() {
    use bookledger_print::pages::{cut, Picture, Reach};
    let inv = invoice(&cases()[0]["data"]);
    // 4.2 mm on each side at 100 dots an inch
    let reach = Reach { dpi: (100, 100), left: 17, top: 17, width: 827 - 34, height: 1169 - 34 };
    for model in Model::ALL {
        let made = pdf(&inv, model).unwrap();
        let (width, height, dots) = made.draw(0, 100).unwrap();
        let c = cut(0, &Picture { width, height, dots }, made.size(0).unwrap(), &reach);
        println!("{}: {}", model.id(), c.map_or("nothing cut".into(), |c| c.to_string()));
        assert_eq!(c.is_some(), model == Model::Bold, "{}", model.id());
    }
}

/// Told, not judged: machines differ.
#[test]
fn how_long_one_takes() {
    let inv = invoice(&cases()[0]["data"]);
    for what in ["first", "again"] {
        let t = std::time::Instant::now();
        let made = pdf(&inv, Model::Classic).unwrap();
        println!("{what}: {:?}, {} bytes", t.elapsed(), made.bytes.len());
    }
}

/// Figures of up to thousands of crores, in the design where they have the least room, and
/// words, notes and terms no one thought of: all of it is on the paper, and nothing over another.
#[test]
fn very_large_figures_and_very_long_texts_stay_on_the_paper() {
    let base = invoice(&cases()[0]["data"]);
    let big = 9_999_999_999_999_999;
    let mut figures = base.clone();
    figures.totals = Totals { taxable: big, tax: By::CentralState { central: big, state: big }, total_tax: big, round_off: 0, payable: big, paid: big, balance: big, previous: big };
    figures.rates = vec![Rate { pct: 18_000_000, taxable: big, tax: By::CentralState { central: big, state: big }, total: big }];
    let mut long = base.clone();
    let word = "W".repeat(180);
    (long.shop.name, long.shop.address, long.shop.email, long.shop.upi) = (word.clone(), word.clone(), word.clone(), word.clone());
    (long.buyer.name, long.buyer.address, long.buyer.ship_address, long.buyer.phone) = (word.clone(), word.clone(), word.clone(), word.clone());
    (long.number, long.vehicle, long.eway, long.footer, long.sign_label) = (word.clone(), word.clone(), word.clone(), word.clone(), word.clone());
    long.place_of_supply = word.clone();
    long.custom = vec![(word.clone(), word.clone())];
    long.terms = vec![word.clone()];
    long.parts.note = true;
    (long.lines[0].name, long.lines[0].note, long.lines[0].hsn, long.lines[0].unit) = (word.clone(), word.clone(), word.clone(), word.clone());
    let mut note = base.clone();
    note.parts.note = true;
    note.lines[1].note = (0..3_000).map(|i| format!("n{i} ")).collect();
    let mut terms = base.clone();
    terms.terms = (0..60).map(|t| (0..40).map(|i| format!("t{t}x{i} ")).collect()).collect();
    for model in Model::ALL {
        for (what, inv) in [("figures", &figures), ("long", &long), ("note", &note), ("terms", &terms)] {
            let made = pdf(inv, model).unwrap();
            write(&format!("odd-{what}-{}.pdf", model.id()), &made.bytes);
            assert_eq!(made.problems, Vec::<String>::new(), "{what} {}", model.id());
        }
        let words = count(pdf(&note, model).unwrap().text.iter().map(String::as_str));
        assert!((0..3_000).all(|i| words.get(&format!("N{i}")) == Some(&1)), "{}", model.id());
        let words = count(pdf(&terms, model).unwrap().text.iter().map(String::as_str));
        assert!((0..60).all(|t| (0..40).all(|i| words.get(&format!("T{t}X{i}")) == Some(&1))), "{}", model.id());
    }
}

#[test]
fn a_quantity_is_printed_in_full() {
    for (from, to) in [("0.0000001", "0.0000001"), ("1e-7", "0.0000001"), ("1.250", "1.25"), ("-3", "\u{2212}3"), ("0.000", "0"), ("-0", "0"), ("1.5E3", "1500"), ("007", "7"), (".5", "0.5"), ("33.333333333333336", "33.333333333333336")] {
        assert_eq!(Qty::parse(from).unwrap().to_string(), to, "{from}");
    }
    for bad in ["", "-", ".", "1.2.3", "NaN", "1e", "1e99", "\u{0d67}"] {
        assert_eq!(Qty::parse(bad), None, "{bad}");
    }
    assert_eq!((Qty::from(1_250_000).to_string(), Qty::from(-500_000).to_string(), Qty::from(0).to_string()), ("1.25".into(), "\u{2212}0.5".into(), "0".into()));
    let mut inv = invoice(&cases()[0]["data"]);
    inv.lines[0].qty = Qty::parse("0.0000001").unwrap();
    for model in Model::ALL {
        assert!(pdf(&inv, model).unwrap().text[0].contains(" 0.0000001 "), "{}", model.id());
    }
}
