//! The till's slip against the web's one receipt design (`../web/web-slips.json`, made from the web's own
//! `POSReceipt.jsx` by `../web/slips.test.jsx`): the same words in the same order, for the same bills and the
//! same settings of the shop. What the till has more of is taken out by name (`till_only`) and tested below.
use crate::bill::{Bill, Line, TaxMode};
use crate::clock::Stamp;
use crate::money::INR;
use crate::receipt::{rows, text_lines, Paper, Receipt, Row, Words};
use crate::store::{MemoryStore, Shift, SqlStore, TillStore};
use bookledger_core::method::Method;
use serde_json::{json, Value};

fn fixture() -> Vec<Value> {
    serde_json::from_str(include_str!("../web/web-slips.json")).unwrap()
}

fn units(v: &Value, n: f64) -> i64 {
    (v.as_f64().unwrap() * n).round() as i64
}

/// The case of the fixture, saved as a bill of this till: 29 Dec 2026, 6:42 pm, bill C1/26-27/1.
fn saved(c: &Value) -> (SqlStore, String) {
    let mut s = MemoryStore::sample();
    let when = Stamp::civil(2026, 12, 29, 18, 42, 330);
    s.set_setting("tax_mode", c["mode"].as_str().unwrap()).unwrap();
    s.set_setting("shop_name", c["shop"]["name"].as_str().unwrap()).unwrap();
    for (k, v) in crate::slip_shop::rows(&c["shop"]) {
        s.set_setting(k, &v).unwrap();
    }
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: when, opening_cash: 0, count_skipped: true }).unwrap();
    let mode = TaxMode::parse(c["mode"].as_str().unwrap());
    let customer_id = c["client"].as_object().map(|w| {
        let owes = units(&w["outstanding_balance"], 100.0);
        s.conn().execute("INSERT INTO customers (uid, name, gstin, owes, from_server) VALUES ('w', ?1, ?2, ?3, 1)", (w["name"].as_str(), w["gstin"].as_str(), owes)).unwrap();
        s.conn().last_insert_rowid() as u32
    });
    let mut lines = vec![];
    for i in c["sale"]["items"].as_array().unwrap() {
        let name = i["name"].as_str().unwrap();
        let (rate, tax_bp, loose) = (units(&i["price"], 100.0), units(&i["taxRate"], 100.0) as u32, name.contains("loose"));
        s.conn().execute("INSERT INTO products (name, code, rate, tax_bp, loose, unit) VALUES (?1, ?1, ?2, ?3, ?4, ?5)", (name, rate, tax_bp, loose, if loose { "KG" } else { "PCS" })).unwrap();
        lines.push(Line { product_id: s.conn().last_insert_rowid() as u32, name: name.into(), code: name.into(), qty: units(&i["quantity"], 1000.0), loose, rate, tax_bp, cost: 0 });
    }
    for l in &lines {
        s.note_unit(l.product_id, l.loose.then_some(crate::units::Unit::Kg), true);
    }
    let bill = Bill { lines, discount: units(&c["sale"]["discount"], 100.0), customer_id, mode };
    let (total, paid) = (units(&c["sale"]["totalAmount"], 100.0), units(&c["sale"]["paidAmount"], 100.0));
    assert_eq!((bill.totals().total, bill.totals().tax), (total, units(&c["sale"]["tax"], 100.0)), "{}", c["name"]);
    let pays = [(Method::Cash, paid), (Method::Credit, total - paid)].into_iter().filter(|p| p.1 > 0).collect();
    let id = s.save_bill(when, bill, pays, 0).unwrap().id;
    if c["name"] == "void" {
        let owner = s.supervisor_for_pin("9999").unwrap();
        s.void_bill(&id, &owner, "wrong", when).unwrap();
    }
    s.conn().execute("UPDATE outbox SET state = 'sent'", []).unwrap();
    s.set_setting(crate::store::CUSTOMERS_READ, "0").unwrap();
    (s, id)
}

fn case(name: &str) -> (SqlStore, String) {
    saved(fixture().iter().find(|c| c["name"] == name).unwrap())
}

fn slip(s: &SqlStore, id: &str, again: bool) -> Receipt {
    Receipt { again, ..s.bill_receipt(id).unwrap() }
}

fn drawn(r: &Receipt) -> Vec<Row> {
    rows(r, &Words::english(), &INR, "GST")
}

/// What the web's slip has no place for: the counter, the cashier, each way of paying, and grams.
fn till_only(row: &Row) -> bool {
    matches!(row, Row::Pair { left, .. } if left == "Counter 1" || left.starts_with("Paid: "))
}

fn words(rows: &[Row]) -> Vec<String> {
    let mut all = String::new();
    for r in rows.iter().filter(|r| !till_only(r)) {
        all += &match r {
            Row::Center { text, .. } => text.clone(),
            Row::Pair { left, right, .. } => format!("{left} {right}"),
            Row::Head { item, qty, rate, amt } => format!("{item} {qty} {rate} {amt}"),
            Row::Item { name, qty, rate, amount } => format!("{} {qty} {rate} {amount}", name.replace(" \u{b7} 250 g", "")),
            Row::Rule | Row::Feed(_) => String::new(),
        };
        all.push(' ');
    }
    all.split_whitespace().filter(|w| *w != "\u{b7}").map(str::to_uppercase).collect()
}

fn web(c: &Value, slip: &str) -> Vec<String> {
    c[slip].as_array().unwrap().iter().map(|w| w.as_str().unwrap().to_uppercase()).collect()
}

#[test]
fn the_slip_has_the_words_and_the_order_of_the_web() {
    for c in fixture() {
        let (s, id) = saved(&c);
        if !c["after"].is_null() {
            let mut r = slip(&s, &id, false);
            if let Some(who) = r.customer.as_mut() {
                who.gstin.clear(); // see `the_slip_after_a_sale_has_the_customers_gstin`
            }
            let got = words(&drawn(&r));
            // each way of paying is named; the web's bill knows one
            let got = got.join(" ").replace("PAY: CASH + CREDIT", "PAY: CASH");
            assert_eq!(got, web(&c, "after").join(" "), "{} after the sale", c["name"]);
        }
        let r = slip(&s, &id, true);
        let mut want = web(&c, "reprint").join(" ");
        // the web has the bill as it is now. The till knows what the customer owes, and not for which bill
        for (web, till) in [
            ("PAID ON THIS BILL 300.00 STILL DUE ON THIS BILL", "PAID AT THE COUNTER 300.00 DUE AT THE TIME OF SALE"),
            ("OLDER BILLS STILL DUE 500.00 ", ""),
            ("*** PAYMENT DUE *** ", ""),
            ("BALANCE DUE: \u{20b9}293.18 ", ""),
        ] {
            want = want.replace(web, till);
        }
        if r.shop.title.is_empty() {
            // not on the till before the owner's tax adviser says so: `own_title` in core/src/receipt.rs
            want = want.replace("TAX INVOICE", "CREDIT BILL").replace("BUSINESS! UPI:", "BUSINESS! NOT A TAX INVOICE. UPI:");
        }
        assert_eq!(words(&drawn(&r)).join(" "), want, "{} again", c["name"]);
    }
}

/// The words over the bill, for each GST registration, with and without a title of the shop's own.
#[test]
fn what_a_bill_is_called() {
    for gst_type in ["REGULAR", "COMPOSITION", "UNREGISTERED", ""] {
        for (own, paid, again, title, notice) in [
            ("", true, false, "CASH BILL", Some("This is a cash bill. Not a tax invoice.")),
            ("", false, false, "CREDIT BILL", Some("Not a tax invoice.")),
            ("", true, true, "CASH BILL", Some("This is a cash bill. Not a tax invoice.")),
            ("", false, true, "CREDIT BILL", Some("Not a tax invoice.")),
            ("Bill of Supply", true, false, "CASH BILL", Some("This is a cash bill. Not a tax invoice.")),
            ("Bill of Supply", false, false, "CREDIT BILL", Some("Not a tax invoice.")),
            ("Bill of Supply", true, true, "BILL OF SUPPLY", None),
            ("Bill of Supply", false, true, "BILL OF SUPPLY", None),
        ] {
            let (mut s, id) = case(if paid { "walk-in" } else { "nothing set" });
            for (k, v) in crate::slip_shop::rows(&json!({ "name": "A Shop", "gst_registration_type": gst_type, "bill_settings": { "bill_title": own } })) {
                s.set_setting(k, &v).unwrap();
            }
            let r = slip(&s, &id, again);
            assert_eq!(r.shop.gst_type, gst_type);
            let center: Vec<String> = drawn(&r).into_iter().filter_map(|r| if let Row::Center { text, .. } = r { Some(text) } else { None }).collect();
            assert_eq!(center[1], title, "{gst_type} {own} {paid} {again}");
            assert_eq!(center.iter().map(String::as_str).find(|t| t.contains("tax invoice")), notice, "{gst_type} {own} {paid} {again}");
        }
    }
}

fn has(r: &Receipt, left: &str) -> bool {
    drawn(r).iter().any(|row| matches!(row, Row::Pair { left: l, .. } if l == left))
}

/// The web does not know it at that moment. The till has it.
#[test]
fn the_slip_after_a_sale_has_the_customers_gstin() {
    let (s, id) = case("nothing set");
    assert!(has(&slip(&s, &id, false), "GSTIN: 32BBBBB0000B1Z5"));
    let (s, id) = case("everything off");
    assert!(!has(&slip(&s, &id, false), "GSTIN: 32BBBBB0000B1Z5"));
}

/// The balance is the server's. While a bill of the customer waits here it is not the balance any more.
#[test]
fn no_balance_is_printed_that_the_till_cannot_know() {
    let (mut s, id) = case("older bills due");
    let owes = |s: &SqlStore| has(&slip(s, &id, true), "YOU OWE NOW");
    assert!(owes(&s));
    for (state, known) in [("waiting", false), ("unconfirmed", false), ("refused", false), ("cancelled", true), ("sent", true)] {
        s.conn().execute("UPDATE outbox SET state = ?1 WHERE kind = 'sale'", [state]).unwrap();
        assert_eq!(owes(&s), known, "{state}");
    }
    let when = Stamp::civil(2026, 12, 29, 19, 0, 330);
    s.save_return(when, &id, &[0, 1_000, 0], Method::Credit).unwrap();
    assert!(!owes(&s), "a return waits");
    s.conn().execute("UPDATE outbox SET state = 'sent'", []).unwrap();
    assert!(owes(&s));
    // sent by the count of the link, and the customers read before or after that; by nothing at all in a file of before
    let kinds = ["return", "void"].into_iter().flat_map(|k| {
        [("NULL", "", false), ("NULL", "0", true), ("7", "6", false), ("7", "", false), ("7", "7", true), ("7", "9", true)].map(|c| (k, c))
    });
    for (kind, (sent, read, known)) in kinds {
        s.conn().execute(&format!("UPDATE outbox SET kind = '{kind}', sent_n = {sent} WHERE kind IN ('return', 'void')"), []).unwrap();
        s.conn().execute("DELETE FROM settings WHERE key = ?1", [crate::store::CUSTOMERS_READ]).unwrap();
        if !read.is_empty() {
            s.set_setting(crate::store::CUSTOMERS_READ, read).unwrap();
        }
        assert_eq!(owes(&s), known, "{kind}: sent {sent}, read {read:?}");
    }
    s.conn().execute("UPDATE customers SET from_server = 0", []).unwrap();
    assert!(!owes(&s), "a customer that the server never told of");
}

#[test]
fn grams_and_how_it_was_paid() {
    let (s, id) = case("nothing set");
    let mut r = slip(&s, &id, false);
    let item = |r: &Receipt| drawn(r).into_iter().find_map(|x| if let Row::Item { name, qty, .. } = x { Some((name, qty)) } else { None }).unwrap();
    assert_eq!(item(&r), ("Cashew nuts (loose) \u{b7} 250 g \u{b7} GST 5%".into(), "0.25".into()));
    r.lines[0].qty = 1_250;
    assert_eq!(item(&r), ("Cashew nuts (loose) \u{b7} GST 5%".into(), "1.25".into()));
    (r.lines[0].qty, r.lines[0].small, r.lines[0].tax_bp) = (75, "ml", 25);
    assert_eq!(item(&r), ("Cashew nuts (loose) \u{b7} 75 ml \u{b7} GST 0.25%".into(), "0.075".into()));
    // a file of before knows no unit
    s.conn().execute("UPDATE bill_lines SET unit = ''", []).unwrap();
    assert_eq!(item(&slip(&s, &id, false)).0, "Cashew nuts (loose) \u{b7} GST 5%");

    // the block of the till: under the status, over the footer
    r.payments = vec![(Method::Cash, 100_00), (Method::Upi, 200_00), (Method::Credit, 293_18)];
    r.change = 100_00;
    let all = drawn(&r);
    let at = all.iter().position(|x| matches!(x, Row::Pair { left, .. } if left == "Counter 1")).unwrap();
    assert!(matches!(&all[at - 2], Row::Center { text, .. } if text == "*** PAYMENT DUE ***"));
    let pairs: Vec<_> = all[at..at + 3].iter().map(|x| if let Row::Pair { left, right, .. } = x { (left.as_str(), right.as_str()) } else { panic!("{x:?}") }).collect();
    assert_eq!(pairs, [("Counter 1", "Cashier: Anil"), ("Paid: CASH 100.00 + UPI 200.00", ""), ("Cash received 200.00", "Change 100.00")]);
    assert_eq!(all[at + 3], Row::Rule);
}

/// Every case on both papers, with the printer's own letters and as a picture: nothing is wider than the
/// paper, and nothing is lost. The footer in Malayalam is drawn.
#[test]
fn it_fits_both_papers_as_text_and_as_a_picture() {
    let mut ts = bookledger_print::raster::Typesetter::new();
    for c in fixture() {
        let (s, id) = saved(&c);
        for again in [false, true] {
            let all = drawn(&slip(&s, &id, again));
            for paper in [Paper::Mm58, Paper::Mm80] {
                let ascii = crate::receipt::ascii_rows(&all);
                let text = text_lines(&ascii, paper.cols());
                assert!(text.iter().all(|l| l.text.chars().count() <= paper.cols()), "{}", c["name"]);
                let flat = |t: String| t.split_whitespace().collect::<String>();
                let printed = flat(text.iter().filter(|l| !l.text.starts_with("---")).map(|l| l.text.as_str()).collect());
                for r in &ascii {
                    if let Row::Center { text, .. } | Row::Item { name: text, .. } = r {
                        assert!(printed.contains(&flat(text.clone())), "{}: {text}", c["name"]);
                    }
                }
                assert!(bookledger_print::raster::render(&mut ts, &all, paper).h > 300);
            }
        }
    }
    let mut foot = |footer: &str| {
        let row = Row::Center { text: footer.into(), bold: true, size: Default::default() };
        bookledger_print::raster::render(&mut ts, &[row], Paper::Mm58).px.iter().filter(|dot| **dot).count()
    };
    assert!(foot("നന്ദി! വീണ്ടും വരിക.") > 500, "drawn, not left out");
}
