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
        .execute_batch("DROP INDEX outbox_sent_n; ALTER TABLE outbox DROP COLUMN sent_n; DELETE FROM schema_migrations WHERE version >= 14; UPDATE sync_marks SET since = '2021-01-01T00:00:00+00:00', cur_upd = NULL, cur_id = NULL WHERE tbl = 'business_profile'")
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

/// Bills on credit, sent at once, while the shop's rows are read only now and then: a reprint says what the
/// customer owes only when that was read after the last of their bills, voids and returns was answered. Before,
/// it said 0.00 under a bill of 118.00 that was still due. No question more goes to the server for it.
#[test]
fn a_reprint_has_no_balance_from_before_the_last_bill() {
    use super::gst_tests::press;
    use crate::synccheck::wait;
    const LONG: Duration = Duration::from_secs(20);
    let owes = |s: &mut crate::mock::State, id: &str, name: &str, amount: &str| {
        s.clients.insert(id.into(), serde_json::json!({"id": id}));
        s.upsert("clients", serde_json::json!({"id": id, "tenant_id": TENANT, "name": name, "outstanding_balance": amount, "deleted_at": null}));
    };
    let anil = |s: &mut crate::mock::State, amount: &str| owes(s, "client-1", "Anil Stores", amount);
    let beena = |s: &mut crate::mock::State, amount: &str| owes(s, "client-2", "Beena Stores", amount);
    let shop = Shop::with("slip-owes", |s| {
        anil(s, "0");
        beena(s, "50.00");
    });
    let link = || {
        let mut spec = shop.spec();
        (spec.knobs.pull_every, spec.knobs.shop_copy) = (Duration::from_secs(3600), false);
        let h = crate::sync::start(spec).unwrap();
        assert!(wait(&h, LONG, |st| st.pulls == 1), "{:?}", h.status());
        h
    };
    let read = |h: &crate::sync::SyncHandle| {
        let n = h.status().pulls;
        h.read_now();
        assert!(wait(h, LONG, |st| st.pulls > n), "{:?}", h.status());
    };
    let send = |h: &crate::sync::SyncHandle| {
        h.wake();
        shop.booked();
    };
    let sell = |t: &mut Till, h: Option<&crate::sync::SyncHandle>, who: &str| {
        scan(t);
        press(t, Key::F(3));
        who.chars().for_each(|c| press(t, Key::Char(c.to_string())));
        press(t, Key::Enter);
        press(t, Key::F(10));
        t.key(Key::Char("4".into()), Mods { alt: true, ..Default::default() });
        press(t, Key::Enter);
        let b = t.last_saved.clone().unwrap();
        assert_eq!(b.payments, [(Method::Credit, 11_800)]);
        h.map(&send);
        b.id
    };
    // what the paper says of debts
    let says = |t: &Till, id: &str| -> Vec<String> {
        let r = crate::receipt::Receipt { again: true, ..t.store.bill_receipt(id).unwrap() };
        let rows = crate::receipt::rows(&r, &crate::receipt::Words::english(), &crate::money::INR, "GST");
        let words = rows.into_iter().filter_map(|x| match x {
            crate::receipt::Row::Pair { left, right, .. } => Some(format!("{left} {right}")),
            crate::receipt::Row::Center { text, .. } => Some(text),
            _ => None,
        });
        words.filter(|l| ["due", "owe"].iter().any(|w| l.to_lowercase().contains(w))).collect()
    };
    let unknown = ["Due at the time of sale 118.00"];
    // which of their bills is open, the till cannot know
    let due = |all: &str| [unknown[0].to_string(), format!("YOU OWE NOW {all}")];

    let h = link();
    let mut t = shop.till();
    let first = sell(&mut t, Some(&h), "Anil");
    assert_eq!(says(&t, &first), unknown, "sent, and not read since");
    shop.m.with(|s| anil(s, "118.00"));
    read(&h);
    assert_eq!(says(&t, &first), due("118.00"));
    // the bill of one customer says nothing of the balance of another
    let other = sell(&mut t, Some(&h), "Beena");
    assert_eq!((says(&t, &other), says(&t, &first)), (unknown.map(String::from).to_vec(), due("118.00").to_vec()));
    shop.m.with(|s| beena(s, "168.00"));
    read(&h);
    assert_eq!(says(&t, &other), due("168.00"));
    let second = sell(&mut t, Some(&h), "Anil");
    assert_eq!((says(&t, &first), says(&t, &second)), (unknown.map(String::from).to_vec(), unknown.map(String::from).to_vec()));
    assert_eq!(says(&t, &other), due("168.00"));
    // the same after a restart without internet
    h.stop();
    drop(t);
    let mut t = shop.till();
    assert_eq!(says(&t, &second), unknown);
    shop.m.with(|s| anil(s, "236.00"));
    // the first thing that the link does is to read
    let h = link();
    assert_eq!(says(&t, &first), due("236.00"));
    // the first of two bills of 118 is paid at the office
    shop.m.with(|s| anil(s, "118.00"));
    read(&h);
    assert_eq!((says(&t, &first), says(&t, &second)), (due("118.00").to_vec(), due("118.00").to_vec()));
    shop.m.with(|s| anil(s, "236.00"));
    read(&h);

    // goods that came back
    let now = || crate::clock::Clock::now(&crate::clock::SystemClock { offset_minutes: 330 });
    t.store.save_return(now(), &second, &[MILLI], Method::Credit).unwrap();
    assert_eq!(says(&t, &first), unknown, "a return waits");
    send(&h);
    assert_eq!(says(&t, &first), unknown, "a return is sent, and not read since");
    shop.m.with(|s| anil(s, "118.00"));
    read(&h);
    assert_eq!(says(&t, &first), due("118.00"));
    // a bill that is taken back before it was sent
    h.stop();
    let third = sell(&mut t, None, "Anil");
    let owner = crate::store::Cashier { id: 1, name: "Owner".into(), role: crate::store::Role::Owner };
    t.store.void_bill(&third, &owner, "wrong", now()).unwrap();
    assert_eq!(says(&t, &first), unknown, "a void waits");
    // it is sent, and then read. Nothing of the customer changed on the server: that is an answer too
    let h = link();
    assert_eq!(says(&t, &first), due("118.00"));

    // paid at the office, and the server says that a customer changed and shows none: the balance here is of before
    let asked_since = || shop.file().conn().query_row("SELECT since FROM sync_marks WHERE tbl = 'clients'", [], |r| r.get::<_, String>(0)).unwrap();
    let before = asked_since();
    shop.m.with(|s| {
        anil(s, "0");
        s.hidden.insert("clients".into());
    });
    read(&h);
    assert_eq!(says(&t, &first), unknown);
    read(&h);
    assert_eq!((says(&t, &first), asked_since()), (unknown.map(String::from).to_vec(), before), "and it is asked for again");
    shop.m.with(|s| s.hidden.remove("clients"));
    read(&h);
    assert_eq!(says(&t, &first), ["YOU OWE NOW 0.00"]);
    // and after a restart it is still known
    h.stop();
    drop(t);
    assert_eq!(says(&shop.till(), &first), ["YOU OWE NOW 0.00"]);
}
