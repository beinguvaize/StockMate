//! The shop changes its GST way (GST on top of the price, in it, none) while the till has bills:
//! against the test server, with the till's own network thread.
use super::*;
use crate::clock::SystemClock;
use crate::mock::{Mock, State, EMAIL, PASSWORD, TENANT};
use crate::money::{GST, INR};
use crate::secure::open_till_store;
use crate::store::{Shift, SqlStore};
use crate::sync::{Phase, SyncHandle};
use crate::synccheck::{fast_knobs, key_source, owed, test_spec, wait};
use std::path::PathBuf;
use std::time::{Duration, Instant};

const LONG: Duration = Duration::from_secs(20);

pub(super) struct Shop {
    dir: PathBuf,
    pub(super) m: Mock,
}

impl Drop for Shop {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Shop {
    /// GST on top of the price, one item of 100.00 at 18 %. The till is linked and has a shift open.
    pub(super) fn new(name: &str) -> Shop {
        Shop::with(name, |_| {})
    }
    pub(crate) fn with(name: &str, more: impl FnOnce(&mut State)) -> Shop {
        let dir = std::env::temp_dir().join(format!("till-gst-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let shop = Shop { dir, m: Mock::start(9) };
        shop.m.with(|s| s.add_product("p1", "Rice", "100.00", "18", Some("8900000000017"), "pcs", "100"));
        shop.m.with(more);
        let mut s = shop.file();
        let h = shop.online();
        h.sign_in(EMAIL.into(), PASSWORD.into());
        assert!(wait(&h, LONG, |st| st.phase == Phase::Linked && st.pulls >= 1), "{:?}", h.status());
        h.stop();
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now(), opening_cash: 0, count_skipped: false }).unwrap();
        shop
    }
    pub(super) fn file(&self) -> SqlStore {
        open_till_store(&self.dir, &key_source(&self.dir), now().unix).unwrap()
    }
    /// The network thread. Without it the till has no internet.
    pub(super) fn online(&self) -> SyncHandle {
        crate::sync::start(test_spec(&self.dir, &self.m.url, fast_knobs()).unwrap()).unwrap()
    }
    pub(super) fn spec(&self) -> crate::sync::Spec {
        test_spec(&self.dir, &self.m.url, fast_knobs()).unwrap()
    }
    /// The same without the copy of the shop's bills: what is changed there is seen in the server's answer only.
    pub(super) fn online_without_the_copy(&self) -> SyncHandle {
        crate::sync::start(test_spec(&self.dir, &self.m.url, crate::sync::Knobs { shop_copy: false, timeout: Duration::from_secs(10), ..fast_knobs() }).unwrap()).unwrap()
    }
    /// The file as data version 9 left it: no GST way on a held bill, no price as the shop typed it.
    pub(super) fn as_version_9(&self) {
        self.file()
            .conn()
            .execute_batch(
                "ALTER TABLE held DROP COLUMN tax_mode; ALTER TABLE products DROP COLUMN price; ALTER TABLE products DROP COLUMN price_inclusive; ALTER TABLE products DROP COLUMN unit;
                 ALTER TABLE held_lines DROP COLUMN unit; ALTER TABLE bill_lines DROP COLUMN unit;
                 ALTER TABLE shop_sales DROP COLUMN gst_mode;
                 DROP INDEX outbox_sent_n; ALTER TABLE outbox DROP COLUMN sent_n;
                 DELETE FROM schema_migrations WHERE version >= 10; INSERT OR REPLACE INTO sync_marks (tbl, since) VALUES ('products', '2100-01-01T00:00:00Z')",
            )
            .unwrap();
    }
    /// The till as it starts, with somebody at it.
    pub(super) fn till(&self) -> Till {
        let mut t = Till::new(Box::new(self.file()), Rc::new(SystemClock { offset_minutes: 330 }), INR, GST);
        t.screen = Screen::Billing;
        tick(&mut t);
        t
    }
    pub(super) fn set_way(&self, way: &str) {
        self.m.with(|s| set_way(s, way));
    }
    /// Everything is sent. (bills on the server, of these with another total than the till's)
    pub(super) fn booked(&self) -> (usize, u64) {
        let (s, end) = (self.file(), Instant::now() + LONG);
        while owed(&s) > 0 && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(owed(&s), 0);
        self.m.with(|s| (s.sales.len(), s.total_differs))
    }
}

fn set_way(s: &mut State, way: &str) {
    s.tax_mode = way.into();
    s.upsert("business_profile", serde_json::json!({"id": TENANT, "tenant_id": TENANT, "name": "Mock Kirana", "tax_mode": way}));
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

pub(super) fn press(t: &mut Till, k: Key) {
    t.key(k, Mods::default());
}

/// As a scanner does: the digits and Enter.
pub(super) fn scan(t: &mut Till) {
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

pub(super) fn pay(t: &mut Till) {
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

/// A discount of the whole bill, in every GST way: booked as 0.00, with the server's own total the same.
#[test]
fn a_free_bill_is_booked_in_every_way() {
    for way in ["EXCLUSIVE", "INCLUSIVE", "NONE"] {
        let shop = Shop::with(&format!("free-{way}"), |s| set_way(s, way));
        let mut t = shop.till();
        scan(&mut t);
        let goods = t.bill.totals().gross / 100;
        discount(&mut t, &goods.to_string());
        assert_eq!((t.bill.mode.code(), t.bill.totals().total), (way, 0));
        pay(&mut t);
        assert_eq!(t.last_saved.as_ref().unwrap().payments, vec![]);
        drop(t);
        let h = shop.online();
        assert_eq!(shop.booked(), (1, 0), "{way}");
        h.stop();
    }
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
    shop.m.with(|s| s.heard = Some(Vec::new()));
    let _h = shop.online();
    until(&mut t, |t| t.dialog == Dialog::NewGst);
    assert_eq!(asked(&t), (11_800, 10_000));
    press(&mut t, Key::F(5));
    pay(&mut t);
    assert_eq!(shop.booked(), (2, 1));
    // each says in which way it was sold, and a return says the bill's way, not the shop's of today
    let first = t.store.recent_bills(9).iter().find(|b| b.totals.total == 11_800).unwrap().id.clone();
    shop.file().save_return(now(), &first, &[MILLI], Method::Cash).unwrap();
    shop.booked();
    let ways: Vec<String> = shop.m.with(|s| s.heard.take().unwrap().iter().filter_map(|x| x.2.pointer("/p_bill/tax_mode").or(x.2.pointer("/p_return/tax_mode")).map(|w| w.as_str().unwrap().to_string())).collect());
    assert_eq!(ways, ["EXCLUSIVE", "NONE", "EXCLUSIVE"]);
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
    shop.as_version_9();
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

/// GST on top to GST in the price, and the products cannot be read: not at the change and not after the
/// next start. The GST way and the 121 prices are one step, so at every look all prices are of the way
/// the till bills in: the new one at once where the till has the prices as the shop typed them, and the
/// old one, until they are read, where it has not (a file of data version 9).
#[test]
fn the_way_and_the_prices_are_never_apart_when_the_prices_cannot_be_read() {
    let items: Vec<(i64, i64, bool)> = (0..120).map(|n| (101 + n * 7_919 % 90_000, [0, 500, 1_200, 1_800, 2_800][n as usize % 5], n % 2 == 1)).collect();
    for version_9 in [false, true] {
        let shop = Shop::with(if version_9 { "unread-9" } else { "unread-10" }, |s| {
            for (n, (price, bp, incl)) in items.iter().enumerate() {
                let id = format!("i{n}");
                s.add_product(&id, &format!("Item {n}"), &format!("{}.{:02}", price / 100, price % 100), &(bp / 100).to_string(), None, "pcs", "9");
                s.touch_product(&id, "price_inclusive", (*incl).into());
            }
        });
        let s = shop.file();
        let ids: Vec<u32> = (0..items.len())
            .map(|n| s.conn().query_row("SELECT id FROM products WHERE server_id = ?1", [format!("i{n}")], |r| r.get(0)).unwrap())
            .collect();
        drop(s);
        let look = |s: &SqlStore| {
            let (mode, now) = s.priced(&ids);
            for ((price, bp, incl), p) in items.iter().zip(now) {
                let want = match (mode, incl) {
                    (TaxMode::Inclusive, false) => (price * (10_000 + bp) + 5_000) / 10_000,
                    (TaxMode::Exclusive, true) => (price * 10_000 + (10_000 + bp) / 2) / (10_000 + bp),
                    _ => *price,
                };
                assert_eq!(p.unwrap().rate, want, "{price} at {bp}, GST in it: {incl}, {mode:?}, version 9: {version_9}");
            }
            mode
        };
        assert_eq!(look(&shop.file()), TaxMode::Exclusive);
        if version_9 {
            shop.as_version_9();
        }
        shop.m.with(|s| s.broken = Some("products"));
        let held_back = if version_9 { TaxMode::Exclusive } else { TaxMode::Inclusive };
        for start in 0..2 {
            let before = shop.m.with(|s| s.reads.get("products").copied().unwrap_or(0));
            let (s, h) = (shop.file(), shop.online());
            if start == 0 {
                assert!(wait(&h, LONG, |st| st.phase == Phase::Linked));
                shop.set_way("INCLUSIVE"); // while the till runs
                shop.m.with(|s| s.touch_product("i0", "unit", "box".into())); // so that there is something to read
            }
            assert!(wait(&h, LONG, |_| look(&s) == held_back && s.gst_waits() == version_9 && shop.m.with(|m| m.reads["products"]) >= before + 2), "{:?}", h.status());
            assert_eq!(look(&s), held_back, "start {start}");
            // the standing line: also after the next start, and with no internet
            let line = if version_9 { Banner::GstWaits } else { Banner::None };
            assert_eq!(shop.till().offline_view().banner, line);
            h.stop();
            assert_eq!(shop.till().offline_view().banner, line);
        }
        shop.m.with(|s| s.broken = None);
        let mut t = shop.till();
        let (s, _h) = (shop.file(), shop.online());
        assert!(wait(&_h, LONG, |_| look(&s) == TaxMode::Inclusive));
        until(&mut t, |t| t.offline_view().banner == Banner::None);
    }
}

/// An item of 21.43 at 18 %: 25.29 with GST on top. A held bill and an open one keep that figure and
/// the way they were made in, on the PC too, until somebody at the till answers.
#[test]
fn a_bill_of_25_29_does_not_become_21_43_by_itself() {
    let p1 = |s: &mut State| s.add_product("p1", "Rice", "21.43", "18", Some("8900000000017"), "pcs", "100");
    for (way, mode, new) in [("INCLUSIVE", TaxMode::Inclusive, 2_529), ("NONE", TaxMode::None, 2_143)] {
        let shop = Shop::with(&format!("figures-{way}"), p1);
        let mut t = shop.till();
        scan(&mut t);
        press(&mut t, Key::F(8));
        scan(&mut t);
        shop.set_way(way);
        let h = shop.online();
        until(&mut t, |t| t.dialog == Dialog::NewGst);
        h.stop();
        let was = (2_529, TaxMode::Exclusive);
        for again in [false, true] {
            if again {
                drop(t);
                t = shop.till();
            }
            assert_eq!((asked(&t), t.new_gst.as_ref().unwrap().mode), ((2_529, new), mode));
            let (cart, held) = (t.store.load_cart().unwrap(), t.store.held());
            for b in [&t.bill, &cart, &held[0].bill] {
                assert_eq!((b.totals().total, b.mode), was, "{way}, after a start: {again}");
            }
        }
        press(&mut t, Key::F(5));
        assert_eq!((t.bill.totals().total, t.store.held()[0].bill.totals().total), (new, 2_529), "the answer is for the open bill only");
        let _h = shop.online();
        pay(&mut t);
        press(&mut t, Key::F(7));
        press(&mut t, Key::Enter);
        assert_eq!(asked(&t), (2_529, new));
        press(&mut t, Key::F(5));
        pay(&mut t);
        assert_eq!(shop.booked(), (2, 0));
    }
}

/// Sold with GST in the price and sent when the shop adds it on top: the server refuses the bill, and the
/// answer is lost. The till cannot know, so the very same text goes again. When the owner has it sent once
/// more, it is written anew. `old`: the first try was that of a till that knew no `tax_mode`.
#[test]
fn a_refusal_whose_answer_is_lost_is_repeated_as_it_was() {
    for old in [false, true] {
        let shop = Shop::new(if old { "lost-old" } else { "lost" });
        shop.set_way("INCLUSIVE");
        let h = shop.online();
        assert!(wait(&h, LONG, |_| shop.file().tax_mode() == TaxMode::Inclusive && owed(&shop.file()) == 0));
        h.stop();
        let mut t = shop.till();
        scan(&mut t);
        pay(&mut t);
        let s = shop.file();
        if old {
            s.conn().execute("UPDATE outbox SET state = 'unconfirmed', attempts = 1 WHERE kind = 'sale'", []).unwrap();
        }
        shop.set_way("EXCLUSIVE");
        shop.m.with(|m| {
            m.heard = Some(Vec::new());
            m.lose_sales = 2;
        });
        let texts = || -> Vec<String> { shop.m.with(|m| m.heard.as_ref().unwrap().iter().filter(|x| x.1 == "till_process_sale").map(|x| x.2.to_string()).collect()) };
        let h = shop.online();
        assert!(wait(&h, LONG, |_| s.refused().len() == 1), "{:?}", h.status());
        let said = texts();
        assert!(said.len() == 3 && said.iter().all(|x| *x == said[0]), "{said:?}");
        assert_eq!((said[0].contains("tax_mode"), s.refused()[0].code.as_str()), (!old, "TILL_UNPAID_NEEDS_CUSTOMER"));
        // the shop's way is the bill's again, and the owner has it sent
        shop.set_way("INCLUSIVE");
        h.retry_refused(None);
        assert!(wait(&h, LONG, |_| s.refused().is_empty()), "{:?}", h.status());
        assert_eq!(shop.booked(), (1, 0));
        assert!(texts().last().unwrap().contains(r#""tax_mode":"INCLUSIVE""#));
        h.stop();
    }
}
