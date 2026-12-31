//! The slip in the shop's own design, from the server's row to the paper.
use super::gst_tests::{pay, scan, Shop};
use super::*;
use crate::printer::{Mode, Settings, Target};
use crate::mock::TENANT;
use std::time::{Duration, Instant};

/// A till file of before (data version 13) has not kept the design. On its first start the shop's row is read
/// once more, though nobody changed it, and the next slip follows it. The slip after a sale keeps its own
/// title; a reprint and the picture in the list have the shop's.
#[test]
fn a_file_of_before_reads_the_design_once_and_the_paper_follows_it() {
    let shop = Shop::new("slip-design");
    shop.m.with(|s| {
        s.upsert(
            "business_profile",
            serde_json::json!({
                "id": TENANT, "tenant_id": TENANT, "name": "Mock Kirana", "tax_mode": "EXCLUSIVE", "address": "1 Test Road", "phone": "90000 00000",
                "gst_no": "32AAAAA0000A1Z5", "gst_registration_type": "REGULAR", "invoice_terms": "No returns.", "updated_at": "2020-01-01T00:00:00+00:00",
                "bill_settings": {"show_phone": false, "bill_title": "Sale bill", "footer_message": "Come again", "labels": {"gstin": "GST No"}},
            }),
        )
    });
    let old = shop.file();
    assert_eq!(old.setting("bill_settings").unwrap_or_default(), "");
    old.conn()
        .execute_batch("DELETE FROM schema_migrations WHERE version >= 14; UPDATE sync_marks SET since = '2021-01-01T00:00:00+00:00', cur_upd = NULL, cur_id = NULL WHERE tbl = 'business_profile'")
        .unwrap();
    drop(old);

    let mut t = shop.till();
    let _h = shop.online();
    let end = Instant::now() + Duration::from_secs(60);
    while t.store.shop().gstin.is_empty() {
        assert!(Instant::now() < end, "the shop's row was not read again");
        std::thread::sleep(Duration::from_millis(20));
    }
    let fake = crate::fakeprinter::FakePrinter::start(crate::fakeprinter::Behaviour::Normal);
    t.spool.set_settings(Settings { target: Target::Tcp { host: "127.0.0.1".into(), port: fake.port() }, mode: Mode::Text, drawer_on_cash: false, ..Default::default() });
    scan(&mut t);
    pay(&mut t);
    t.key(Key::Char("p".into()), Mods { ctrl: true, ..Default::default() });
    let jobs: Vec<String> = fake.wait_jobs(2).iter().map(|j| String::from_utf8_lossy(j).into_owned()).collect();
    for (slip, has, has_not) in [
        (&jobs[0], ["CASH BILL", "Not a tax invoice", "Pay: CASH", "Items / Qty"], ["SALE BILL", "No returns.", "Ph:", "90000"]),
        (&jobs[1], ["SALE BILL", "No returns.", "Paid: CASH 118.00", "*** PAID ***"], ["CASH BILL", "Not a tax invoice", "Pay:", "90000"]),
    ] {
        for x in has.into_iter().chain(["1 Test Road", "GST No 32AAAAA0000A1Z5", "Come again", "CGST", "Counter"]) {
            assert!(slip.contains(x), "{x} is not in {slip}");
        }
        for x in has_not.into_iter().chain(["Thank"]) {
            assert!(!slip.contains(x), "{x} is in {slip}");
        }
    }
}
