//! The shop changes its GST way (GST on top of the price, in it, none) while the till has bills:
//! against the test server, with the till's own network thread.
use super::*;
use crate::clock::SystemClock;
use crate::mock::{Mock, EMAIL, PASSWORD, TENANT};
use crate::money::{GST, INR};
use crate::secure::open_till_store;
use crate::store::{Shift, SqlStore};
use crate::sync::{Phase, SyncHandle};
use crate::synccheck::{fast_knobs, key_source, owed, test_spec, wait};
use std::path::PathBuf;
use std::time::{Duration, Instant};

const LONG: Duration = Duration::from_secs(20);

struct Shop {
    dir: PathBuf,
    m: Mock,
}

impl Drop for Shop {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Shop {
    /// GST on top of the price, one item of 100.00 at 18 %. The till is linked and has a shift open.
    fn new(name: &str) -> Shop {
        let dir = std::env::temp_dir().join(format!("till-gst-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let shop = Shop { dir, m: Mock::start(9) };
        shop.m.with(|s| s.add_product("p1", "Rice", "100.00", "18", Some("8900000000017"), "pcs", "100"));
        let mut s = shop.file();
        let h = shop.online();
        h.sign_in(EMAIL.into(), PASSWORD.into());
        assert!(wait(&h, LONG, |st| st.phase == Phase::Linked && st.pulls >= 1), "{:?}", h.status());
        h.stop();
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now(), opening_cash: 0, count_skipped: false }).unwrap();
        shop
    }
    fn file(&self) -> SqlStore {
        open_till_store(&self.dir, &key_source(&self.dir), now().unix).unwrap()
    }
    /// The network thread. Without it the till has no internet.
    fn online(&self) -> SyncHandle {
        crate::sync::start(test_spec(&self.dir, &self.m.url, fast_knobs()).unwrap()).unwrap()
    }
    /// The till as it starts, with somebody at it.
    fn till(&self) -> Till {
        let mut t = Till::new(Box::new(self.file()), Rc::new(SystemClock { offset_minutes: 330 }), INR, GST);
        t.screen = Screen::Billing;
        tick(&mut t);
        t
    }
    fn set_way(&self, way: &str) {
        self.m.with(|s| {
            s.tax_mode = way.into();
            s.upsert("business_profile", serde_json::json!({"id": TENANT, "tenant_id": TENANT, "name": "Mock Kirana", "tax_mode": way}));
        });
    }
    /// Everything is sent. (bills on the server, of these with another total than the till's)
    fn booked(&self) -> (usize, u64) {
        let (s, end) = (self.file(), Instant::now() + LONG);
        while owed(&s) > 0 && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(owed(&s), 0);
        self.m.with(|s| (s.sales.len(), s.total_differs))
    }
}

fn now() -> Stamp {
    SystemClock { offset_minutes: 330 }.now()
}

/// What the window does twice a second.
fn tick(t: &mut Till) {
    t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, ..Default::default() });
}

fn until(t: &mut Till, ok: impl Fn(&Till) -> bool) {
    let end = Instant::now() + LONG;
    while !ok(t) {
        assert!(Instant::now() < end, "{:?} {:?}", t.dialog, t.toast);
        std::thread::sleep(Duration::from_millis(20));
        tick(t);
    }
}

fn press(t: &mut Till, k: Key) {
    t.key(k, Mods::default());
}

/// As a scanner does: the digits and Enter.
fn scan(t: &mut Till) {
    for c in "8900000000017".chars() {
        if !t.key(Key::Char(c.to_string()), Mods::default()) {
            let q = format!("{}{c}", t.search);
            t.search_edited(&q);
        }
    }
    press(t, Key::Enter);
}

fn discount(t: &mut Till, typed: &str) {
    press(t, Key::F(6));
    typed.chars().for_each(|c| press(t, Key::Char(c.to_string())));
    press(t, Key::Enter);
}

fn pay(t: &mut Till) {
    press(t, Key::F(10));
    assert_eq!(t.dialog, Dialog::Pay, "{:?}", t.toast);
    press(t, Key::Enter);
    assert_eq!((t.dialog, t.bill.is_empty()), (Dialog::None, true), "{:?}", t.msg);
}

/// The total on the bill, and the one that the question offers.
fn asked(t: &Till) -> (i64, i64) {
    assert_eq!(t.dialog, Dialog::NewGst);
    (t.bill.totals().total, t.new_gst.as_ref().unwrap().totals().total)
}

#[test]
fn an_open_bill_stops_with_both_totals_also_in_the_payment_panel() {
    let shop = Shop::new("open");
    let _h = shop.online();
    let mut t = shop.till();
    scan(&mut t);
    discount(&mut t, "10");
    press(&mut t, Key::F(10));
    assert_eq!((t.dialog, t.bill.totals().total), (Dialog::Pay, 10_620));
    t.pay_chip(5_000);
    press(&mut t, Key::Char("+".into()));
    assert_eq!(t.p_splits.len(), 1);

    shop.set_way("INCLUSIVE");
    until(&mut t, |t| t.dialog == Dialog::NewGst);
    assert_eq!((asked(&t), t.p_splits.len()), ((10_620, 10_800), 0), "the discount is as it was typed");
    // nothing but its two keys does anything; a scan ends in Enter
    scan(&mut t);
    for k in [Key::Esc, Key::Enter, Key::F(10), Key::F(8), Key::F(7), Key::F(12), Key::Delete, Key::Up] {
        press(&mut t, k);
        assert_eq!((asked(&t), t.bill.lines.len(), t.bill.lines[0].qty), ((10_620, 10_800), 1, MILLI));
    }
    // "Del" above, and then another key: the next one is the first again
    press(&mut t, Key::Delete);
    assert_eq!((t.dialog, t.msg.0), (Dialog::NewGst, Msg::CancelAgain));

    press(&mut t, Key::F(5));
    assert_eq!((t.dialog, t.bill.totals().total, t.bill.discount), (Dialog::None, 10_800, 1_000));
    pay(&mut t);
    // and the next one begins in the new way
    scan(&mut t);
    assert_eq!((t.bill.totals().total, t.bill.mode), (11_800, TaxMode::Inclusive));
    pay(&mut t);
    assert_eq!(shop.booked(), (2, 0), "the server has the totals that were paid");
}

/// The way changes between two looks: the key that would have taken the money puts the question.
#[test]
fn the_very_next_key_is_the_question_and_the_store_refuses_too() {
    let shop = Shop::new("key");
    let mut t = shop.till();
    scan(&mut t);
    press(&mut t, Key::F(10));
    let old = t.bill.clone();
    shop.set_way("NONE");
    let h = shop.online();
    let s = shop.file();
    assert!(wait(&h, LONG, |_| s.tax_mode() == TaxMode::None));
    press(&mut t, Key::Enter);
    assert_eq!(asked(&t), (11_800, 10_000));
    // and if it changes between that look and the save: the store says no, and the same key ends in the
    // question, not in an error that nobody can do anything about
    t.dialog = Dialog::Pay;
    t.new_gst = None;
    t.pay_enter();
    assert_eq!((t.dialog, t.msg.0), (Dialog::Pay, Msg::GstChanged));
    assert!(t.look_at_gst(), "what `key` does after every key");
    assert_eq!((asked(&t), t.msg.0), ((11_800, 10_000), Msg::None));
    let bills = t.store.recent_bills(9).len();
    let total = old.totals().total;
    assert_eq!(t.store.save_bill(now(), old, vec![(Method::Cash, total)], 0), Err(StoreError::OtherGstWay));
    assert_eq!((bills, t.store.recent_bills(9).len()), (0, 0));
    // back again before anybody answered: the bill was right all the time
    shop.set_way("EXCLUSIVE");
    until(&mut t, |t| t.dialog == Dialog::None);
    pay(&mut t);
    assert_eq!(shop.booked(), (1, 0));
}

#[test]
fn a_held_bill_is_asked_about_when_it_comes_back() {
    let shop = Shop::new("held");
    let h = shop.online();
    let mut t = shop.till();
    for n in 0..2 {
        scan(&mut t);
        if n == 1 {
            scan(&mut t);
        }
        press(&mut t, Key::F(8));
    }
    shop.set_way("NONE");
    until(&mut t, |t| t.toast == Some(Toast::Msg(Msg::GstChanged, String::new())));
    assert_eq!(t.dialog, Dialog::None, "no bill is open: only said");
    assert_eq!(t.store.held().iter().map(|h| h.bill.totals().total).collect::<Vec<_>>(), [11_800, 23_600], "never changed silently");

    press(&mut t, Key::F(7));
    press(&mut t, Key::Enter);
    assert_eq!(asked(&t), (11_800, 10_000));
    press(&mut t, Key::F(5));
    pay(&mut t);
    // the other by a click, and cancelled
    press(&mut t, Key::F(7));
    t.pick("held", 0);
    assert_eq!(asked(&t), (23_600, 20_000));
    press(&mut t, Key::Delete);
    press(&mut t, Key::Delete);
    assert_eq!((t.dialog, t.bill.is_empty(), t.store.held().len(), t.store.load_cart()), (Dialog::None, true, 0, None));
    assert_eq!(shop.booked(), (1, 0));
    h.stop();
}

/// The till is closed with an open and a held bill, and the shop has another way when it starts again.
#[test]
fn across_a_restart() {
    let shop = Shop::new("restart");
    let mut t = shop.till();
    scan(&mut t);
    press(&mut t, Key::F(8));
    scan(&mut t);
    discount(&mut t, "10");
    drop(t);
    shop.set_way("INCLUSIVE");
    // no internet: it goes on as it was, with the figures it had
    let t = shop.till();
    assert_eq!((t.dialog, t.bill.totals().total), (Dialog::None, 10_620));
    drop(t);
    let h = shop.online();
    let s = shop.file();
    assert!(wait(&h, LONG, |_| s.tax_mode() == TaxMode::Inclusive));
    // it was told while nobody was there: asked at once
    let mut t = shop.till();
    assert_eq!((asked(&t), t.store.held()[0].bill.mode), ((10_620, 10_800), TaxMode::Exclusive));
    // and again if it is closed without an answer
    drop(t);
    t = shop.till();
    assert_eq!(asked(&t), (10_620, 10_800));
    press(&mut t, Key::F(5));
    drop(t);
    t = shop.till();
    assert_eq!((t.dialog, t.bill.totals().total), (Dialog::None, 10_800), "the answer is kept");
    pay(&mut t);
    assert_eq!(shop.booked(), (1, 0));
}

/// The rest that stays: without internet the till cannot know, takes the old total, and the server
/// books its own and marks the bill. From the first contact on it asks.
#[test]
fn offline_at_the_change() {
    let shop = Shop::new("offline");
    let mut t = shop.till();
    shop.set_way("NONE");
    scan(&mut t);
    pay(&mut t);
    scan(&mut t);
    assert_eq!(t.dialog, Dialog::None);
    let _h = shop.online();
    until(&mut t, |t| t.dialog == Dialog::NewGst);
    assert_eq!(asked(&t), (11_800, 10_000));
    press(&mut t, Key::F(5));
    pay(&mut t);
    assert_eq!(shop.booked(), (2, 1));
}

/// A file of data version 9 kept neither the way of an open bill nor the price as the shop typed it.
/// Its bills have the till's way of that moment, and a new way waits until all prices are read.
#[test]
fn a_file_of_data_version_9() {
    let shop = Shop::new("version-9");
    let mut t = shop.till();
    scan(&mut t);
    press(&mut t, Key::F(8));
    scan(&mut t);
    drop(t);
    let s = shop.file();
    s.conn()
        .execute_batch(
            "ALTER TABLE held DROP COLUMN tax_mode; ALTER TABLE products DROP COLUMN price; ALTER TABLE products DROP COLUMN price_inclusive;
             DELETE FROM schema_migrations WHERE version = 10; INSERT OR REPLACE INTO sync_marks (tbl, since) VALUES ('products', '2100-01-01T00:00:00Z')",
        )
        .unwrap();
    drop(s);
    shop.set_way("INCLUSIVE");
    let mut t = shop.till();
    assert_eq!((t.dialog, t.bill.totals().total, t.bill.mode), (Dialog::None, 11_800, TaxMode::Exclusive));
    let held = t.store.held();
    assert_eq!((held.len(), held[0].bill.totals().total, held[0].bill.mode), (1, 11_800, TaxMode::Exclusive));
    let _h = shop.online();
    until(&mut t, |t| t.dialog == Dialog::NewGst);
    let new = t.new_gst.clone().unwrap();
    assert_eq!((new.lines[0].rate, new.mode), (11_800, TaxMode::Inclusive), "never the old rate in the new way");
    press(&mut t, Key::F(5));
    pay(&mut t);
    assert_eq!(shop.booked(), (1, 0));
}
