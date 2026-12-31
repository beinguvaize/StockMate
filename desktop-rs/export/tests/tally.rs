use bookledger_export::tally::{file_name, xml, Doc, Kind, Party};
use bookledger_export::Day;

fn day(year: i32, month: u32, day: u32) -> Day {
    Day { year, month, day }
}

fn doc(kind: Kind, number: &str, day: Day, party: &str, [taxable, cgst, sgst, igst, round_off]: [i64; 5]) -> Doc {
    Doc { kind, number: number.into(), day, party: party.into(), note: String::new(), taxable, cgst, sgst, igst, cess: 0, round_off, total: taxable + cgst + sgst + igst + round_off }
}

fn sale(party: &str, parts: [i64; 5]) -> Doc {
    doc(Kind::Sale, "C1/26-27/1", day(2026, 12, 24), party, parts)
}

fn party(name: &str) -> Party {
    Party { name: name.into(), ..Party::default() }
}

/// (ledger, debit or credit, paise) of every entry, voucher by voucher.
fn booked(xml: &str) -> Vec<Vec<(String, i64)>> {
    let between = |s: &str, a: &str, b: &str| s.split_once(a).unwrap().1.split_once(b).unwrap().0.to_string();
    xml.split("<VOUCHER ").skip(1).map(|v| {
        v.split("<ALLLEDGERENTRIES.LIST>").skip(1).map(|e| {
            let amount = between(e, "<AMOUNT>", "<");
            let paise: i64 = amount.replace('.', "").parse().unwrap();
            assert_eq!(between(e, "<ISDEEMEDPOSITIVE>", "<"), if paise < 0 { "Yes" } else { "No" });
            (between(e, "<LEDGERNAME>", "<"), paise)
        }).collect()
    }).collect()
}

#[test]
fn the_file_is_the_webs() {
    let ram = "Ram & Sons <Retail>";
    let sree = "ശ്രീലക്ഷ്മി സ്റ്റോഴ്സ്";
    let mut docs = [
        doc(Kind::Sale, "C1/26-27/1", day(2026, 4, 1), ram, [100_000, 9_000, 9_000, 0, 0]),
        doc(Kind::Sale, "C1/26-27/2", day(2026, 12, 24), sree, [123_456, 0, 0, 22_222, 22]),
        doc(Kind::Sale, "C1/26-27/3", day(2027, 3, 31), "", [10_040, 0, 0, 0, -40]),
        doc(Kind::Sale, "C1/26-27/4", day(2026, 12, 24), " ", [10, 20, 20, 0, 0]),
        doc(Kind::Purchase, "P&1", day(2026, 5, 6), ram, [9_999_999_999, 1, 1, 0, 0]),
    ];
    docs[0].note = "first \"bill\"".into();
    let parties = [Party { name: ram.into(), gstin: "32ABCDE1234F1Z5".into(), state: "Kerala".into(), address: "12 'Main' Road\nThrissur".into(), supplier: false }, party(sree)];
    let f = xml(&docs, &parties, false).unwrap();
    assert_eq!(f.notes, Vec::<String>::new());
    assert_eq!(f.xml, include_str!("web-tally.xml").replace("\r\n", "\n"));
}

#[test]
fn which_side_everything_is_on() {
    let parts = [100_000, 9_000, 9_000, 0, 40];
    let of = |kind| booked(&xml(&[doc(kind, "1", day(2026, 12, 24), "Asha", parts)], &[], true).unwrap().xml).remove(0);
    let want = |sign: i64, names: [&str; 5]| names.iter().zip([-118_040, 100_000, 9_000, 9_000, 40]).map(|(n, p)| (n.to_string(), sign * p)).collect::<Vec<_>>();
    let (out, input) = (["Asha", "Sales", "CGST", "SGST", "Round Off"], ["Asha", "Purchase", "Input CGST", "Input SGST", "Round Off"]);
    assert_eq!(of(Kind::Sale), want(1, out), "the customer is debited");
    assert_eq!(of(Kind::SaleReturn), want(-1, out));
    assert_eq!(of(Kind::Purchase), want(-1, input), "the supplier is credited");
    assert_eq!(of(Kind::PurchaseReturn), want(1, input));
}

#[test]
fn a_bill_that_does_not_add_up_stops_the_file() {
    let good = sale("Asha", [100_000, 9_000, 9_000, 0, 0]);
    let change = |f: fn(&mut Doc)| {
        let mut d = good.clone();
        d.number = "BAD".into();
        f(&mut d);
        xml(&[good.clone(), d], &[], true).map(|_| ()).unwrap_err()
    };
    assert_eq!(change(|d| d.total += 1), "Nothing was written. BAD adds up to 1180.00, but its total is 1180.01.");
    assert!(change(|d| { d.taxable = -100; d.total = 17_900 }).contains("below zero"));
    assert!(change(|d| d.taxable = i64::MAX).contains("cannot be"));
    assert!(change(|d| d.day.day = 32).contains("no right date"));
    let many: Vec<Doc> = (0..7).map(|_| Doc { total: 0, ..good.clone() }).collect();
    assert!(xml(&many, &[], true).unwrap_err().ends_with("; and 2 more."));
}

#[test]
fn every_ledger_that_is_named_is_there() {
    let docs = [
        sale("Asha", [100_000, 9_000, 9_000, 0, 0]),
        sale("  walk  IN ", [100_000, 0, 0, 18_000, 1]),
        sale("Walk in", [5, 0, 0, 0, 0]),
        sale("", [5, 0, 0, 0, 0]),
        doc(Kind::Purchase, "9", day(2026, 12, 24), "Hassan", [5, 0, 0, 0, 0]),
        Doc { cess: 7, total: 12, ..sale("cash", [5, 0, 0, 0, 0]) },
    ];
    let parties = [party("ASHA"), Party { supplier: true, ..party("Hassan") }, Party { supplier: true, ..party("asha") }, party("Never bought"), party("  ")];
    let f = xml(&docs, &parties, true).unwrap();
    let masters: Vec<(String, String)> = f.xml.split("<LEDGER NAME=\"").skip(1).map(|l| (l.split_once('"').unwrap().0.into(), l.split_once("<PARENT>").unwrap().1.split_once('<').unwrap().0.into())).collect();
    for (ledger, _) in booked(&f.xml).concat() {
        assert_eq!(masters.iter().filter(|m| m.0 == ledger).count(), 1, "{ledger}");
    }
    let at = |n: &str| masters.iter().find(|m| m.0 == n).map(|m| m.1.as_str());
    assert_eq!((at("ASHA"), at("Hassan"), at("walk  IN"), at("Never bought")), (Some("Sundry Debtors"), Some("Sundry Creditors"), Some("Sundry Debtors"), Some("Sundry Debtors")));
    assert_eq!((at("Sales"), at("IGST"), at("Cess"), at("Cash"), at("Round Off")), (Some("Sales Accounts"), Some("Duties &amp; Taxes"), Some("Duties &amp; Taxes"), Some("Cash-in-Hand"), Some("Indirect Expenses")));
    assert_eq!(at("Input CGST"), None, "only those that are used");
    assert_eq!(f.notes, ["asha is a customer and a supplier. Tally gets one ledger for both.", "cash is also the name of an account in Tally. Its bills are booked there."]);
}

#[test]
fn signs_that_no_xml_may_have() {
    let mut d = sale("A\u{0}\u{b}s\u{1f}ha & <Co> \u{ffff}", [5, 0, 0, 0, 0]);
    d.note = "line 1\nline 2 \u{7}".into();
    let f = xml(&[d], &[], true).unwrap().xml;
    assert!(f.contains("<LEDGERNAME>Asha &amp; &lt;Co&gt;</LEDGERNAME>") && f.contains("line 1\nline 2 <"), "{f}");
    assert!(!f.chars().any(|c| c.is_control() && c != '\n'));
}

#[test]
fn a_name_that_tally_cannot_read_gets_one() {
    let docs = [sale("\u{7}\u{0}", [5, 0, 0, 0, 0]), doc(Kind::Purchase, "9", day(2026, 12, 24), " \u{ffff} ", [5, 0, 0, 0, 0]), sale("\u{200b}", [5, 0, 0, 0, 0])];
    let f = xml(&docs, &[party("\u{1}"), party("Line\nbreak")], true).unwrap();
    let ledgers: Vec<String> = booked(&f.xml).into_iter().map(|v| v[0].0.clone()).collect();
    assert_eq!(ledgers, ["Customer without a name", "Supplier without a name", "Customer without a name"]);
    for n in ["Customer without a name", "Supplier without a name", "Line break"] {
        assert_eq!(f.xml.matches(&format!("<LEDGER NAME=\"{n}\"")).count(), 1, "{n}");
    }
    assert!(!f.xml.contains("NAME=\"\"") && !f.xml.contains("NAME></"), "{}", f.xml);
    assert_eq!(f.notes.len(), 2, "{:?}", f.notes);
    // nobody is still cash
    assert_eq!(booked(&xml(&[sale("  ", [5, 0, 0, 0, 0])], &[], true).unwrap().xml)[0][0].0, "Cash");
}

#[test]
fn the_files_name() {
    let (a, b) = (day(2026, 4, 1), day(2027, 3, 31));
    assert_eq!(file_name("Demo Kirana Store", a, b), "tally-demo-kirana-store-2026-04-01-to-2027-03-31.xml");
    assert_eq!(file_name("കട", a, b), "tally-shop-2026-04-01-to-2027-03-31.xml");
    assert!(day(2028, 2, 29).exists() && !day(2027, 2, 29).exists() && !day(2100, 2, 29).exists() && !day(2026, 0, 1).exists());
}
