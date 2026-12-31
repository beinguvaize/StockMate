//! The sync centre through the real window: a bill that the mock server refuses, sent again; and a
//! look at the page in each of its states, in every size.

use crate::app::NetView;
use crate::backups::BackupView;
use crate::bill::{Bill, Line, TaxMode, MILLI};
use crate::clock::{Clock, FixedClock, Stamp};
use crate::drive::{start, Driver};
use crate::fitcheck::{on_the_border, SIZES};
use crate::mock::Mock;
use crate::setupcheck::Run;
use crate::store::{MemoryStore, Method, Shift, SqlStore, TillStore};
use crate::sync::Phase;
use slint::platform::Key as SK;
use slint::Model;
use std::path::Path;
use std::rc::Rc;

/// The till stands at an empty bill and the server has everything.
pub(crate) fn live(r: &Run, m: &Mock, check: &mut dyn FnMut(&str, bool, String)) {
    let s = r.d.s();
    let now = || format!("screen={} tab={} waiting={} refused={} sent={} line={}", s.get_screen(), s.get_sy_tab(), s.get_sy_waiting(), s.get_sy_refused(), s.get_sy_sent(), s.get_sy_line());
    let number = r.d.h.till.borrow().store.peek_bill_number(&r.d.clock.now());
    m.with(|s| s.take_bill_no(&number));
    let sell = || {
        r.d.add("item 1");
        r.d.key(SK::F10);
        r.d.key(SK::Return);
    };
    sell();
    sell();
    check("a bill whose number is taken is refused, the next one goes", r.until(|r| r.d.h.till.borrow().store.waiting().refused == 1) && r.until(|_| m.with(|s| s.sales.len()) == 2), now());
    s.invoke_pick("sync".into(), 0);
    r.until(|_| s.get_sy_line() == 0);
    let row = s.get_sy_rows().row_data(0).unwrap_or_default();
    check("the sync centre shows it, with the reason", s.get_screen() == 9 && s.get_sy_tab() == 1 && s.get_sy_refused() == 1 && row.number == number.as_str() && row.why == 1, now());
    r.d.key(SK::F10);
    let again = || m.with(|s| s.refusals.len());
    check("F10 sends it again: still taken, refused again", r.until(|r| again() == 2 && r.d.h.till.borrow().store.waiting().refused == 1), format!("{} {}", now(), again()));
    m.with(|s| s.free_bill_no(&number));
    r.until(|_| s.get_sy_refused() == 1);
    r.d.key(SK::F10);
    check("once the number is free it goes", r.until(|_| m.with(|s| s.sales.len()) == 3 && s.get_sy_refused() == 0 && s.get_sy_waiting() == 0), now());
    r.d.key(SK::F4);
    check("and is on the list of today", (0..s.get_sy_rows().row_count()).any(|i| s.get_sy_rows().row_data(i).is_some_and(|r| r.number == number.as_str() && r.state == 2)), now());
    check("the shop's data has its time and its numbers", s.get_sy_last_read().when == 0 && s.get_sy_products() == "5", format!("{} {}", s.get_sy_last_read().when, s.get_sy_products()));
    r.d.key(SK::Escape);
    check("Esc: back to the bill", s.get_screen() == 2, now());
}

/// Bills of one morning. `refused`: the server did not take one of them, nor a new customer.
pub(crate) fn shop(refused: bool) -> SqlStore {
    let at = |hour, minute| Stamp::civil(2026, 12, 24, hour, minute, 330);
    let mut s = MemoryStore::sample();
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(9, 0), opening_cash: 0, count_skipped: true }).expect("shift");
    let p = s.search_products("sugar 1", 1).0.remove(0);
    let line = |n: i64| Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: n * MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
    let new = s.add_customer("Sree Lakshmi Provision Stores and Catering Service", "9800000000", "", at(9, 10)).expect("customer");
    let mut bills = Vec::new();
    for n in 0..24 {
        let customer = [None, Some(1), None, Some(new.id)][n % 4];
        let bill = Bill { lines: vec![line(if n == 5 { 90_000 } else { 1 + n as i64 })], discount: 0, customer_id: customer, mode: TaxMode::Inclusive };
        let total = bill.totals().total;
        bills.push(s.save_bill(at(9, 12 + n as u32), bill, vec![(Method::Cash, total)], 0).expect("bill"));
    }
    s.save_return(at(9, 50), &bills[2].id, &[MILLI], Method::Cash).expect("return");
    let mark = |id: &str, state: &str, code: &str, why: &str| {
        let done = at(9, 55).unix;
        let n = s.conn().execute("UPDATE outbox SET state = ?2, code = ?3, last_error = ?4, done_unix = ?5 WHERE op_id = ?1", [id, state, code, why, &done.to_string()]).expect("mark");
        assert_eq!(n, 1);
    };
    mark(&bills[0].id, "sent", "", "");
    mark(&bills[1].id, "unconfirmed", "", "");
    if refused {
        mark(&bills[2].id, "refused", "BILL_NO_TAKEN", &format!("BILL_NO_TAKEN: {} is on another bill", bills[2].number));
        let uid: String = s.conn().query_row("SELECT op_id FROM outbox WHERE kind = 'customer'", [], |r| r.get(0)).expect("customer");
        mark(&uid, "refused", "SERVER_REFUSED", "duplicate key value violates unique constraint \"clients_tenant_id_phone_active_key\" on this shop's list of customers");
    }
    s.set_setting(bookledger_store::sending::LAST_READ, &at(10, 51).unix.to_string()).expect("setting");
    s
}

/// The same morning with all of it sent. Of two returns, one kept as credit and one paid out, the server booked
/// less than the till gave.
fn shop_with_cuts() -> SqlStore {
    let mut s = shop(false);
    let at = |minute| Stamp::civil(2026, 12, 24, 10, minute, 330);
    let bills = s.recent_bills(24);
    for (n, named, method, booked) in [(2, false, Method::Cash, "0"), (1, true, Method::Credit, "38")] {
        // three pieces and more on the bill
        let b = bills.iter().filter(|b| b.bill.customer_id.is_some() == named && b.bill.lines[0].qty >= 4 * MILLI).nth(n).expect("bill");
        let r = s.save_return(at(20 + n as u32), &b.id, &[3 * MILLI], method).expect("return");
        s.conn().execute("UPDATE outbox SET result = ?2 WHERE op_id = ?1", [r.id, format!("{{\"ok\":true,\"total_amount\":{booked}}}")]).expect("answer");
    }
    s.conn().execute("UPDATE outbox SET state = 'sent', done_unix = ?1 + seq", [at(30).unix]).expect("sent");
    s
}

pub fn looks(shots: Option<&Path>, check: &mut dyn FnMut(&str, bool, String)) {
    let clock = || Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330)));
    let mut cut: Vec<String> = Vec::new();
    let mut look = |d: &mut Driver, name: &str| {
        d.h.till.borrow_mut().hide_toast();
        d.h.after();
        for (w, h) in SIZES {
            d.size(w, h);
            cut.extend(on_the_border(d).map(|why| format!("{w} x {h}, {name}: {why}")));
            if let (Some(dir), true) = (shots, w != 1920) {
                d.shot(dir, &format!("90-{name}-{w}"));
            }
        }
    };
    let net = |d: &Driver, v: NetView| d.h.till.borrow_mut().set_net(v);
    let good = NetView { phase: Phase::Linked, online: true, ready: true, linked: true, ..Default::default() };
    // four minutes from now: 10:56
    let next = || Some(std::time::Instant::now() + std::time::Duration::from_secs(290));
    let begin = |s: SqlStore| {
        let d = start(Box::new(s), clock());
        net(&d, good.clone());
        let done = Some(Stamp::civil(2026, 12, 23, 21, 30, 330).unix);
        d.h.till.borrow_mut().set_backup(BackupView { at: crate::autobackup::DEFAULT_AT, chosen: true, done, good: Some("2026-12-23 21:30".into()), days: 1, ..Default::default() });
        d.text("1");
        d.typ("1111");
        d.key(SK::Return);
        d
    };
    let mut d = begin(shop(false));
    look(&mut d, "00-billing-with-its-words-at-the-top");
    d.ctrl_shift("S");
    look(&mut d, "01-waiting");
    net(&d, NetView { sending: Some((1, 25)), ..good.clone() });
    look(&mut d, "02-sending");
    net(&d, NetView { online: false, error: "could not connect".into(), next_try: next(), ..good.clone() });
    look(&mut d, "03-no-contact");
    let shown = |d: &Driver| (d.s().get_sy_next().when, d.s().get_sy_next().min);
    let before = shown(&d);
    d.clock.set(Stamp::civil(2026, 12, 24, 12, 52, 330));
    d.h.poll_sync();
    let after = shown(&d);
    d.clock.set(Stamp::civil(2026, 12, 24, 10, 52, 330));
    check("the PC's clock is set two hours on: so is the time of the next try", before == (0, 10 * 60 + 56) && after == (0, 12 * 60 + 56), format!("{before:?} {after:?}"));
    net(&d, NetView { error: "HTTP 503: upstream connect error or disconnect/reset before headers".into(), next_try: next(), ..good.clone() });
    look(&mut d, "04-busy");
    net(&d, NetView { error: "till_sale: Access denied".into(), stopped: "till_sale: Access denied".into(), next_try: next(), ..good.clone() });
    look(&mut d, "05-stopped");
    net(&d, NetView { phase: Phase::SignedOut, ..good.clone() });
    look(&mut d, "06-signed-out");
    net(&d, good.clone());
    d.key(SK::F3);
    look(&mut d, "07-nothing-refused");
    d.key(SK::F4);
    look(&mut d, "08-sent-today");
    let mut d = begin(shop_with_cuts());
    d.ctrl_shift("S");
    d.key(SK::F4);
    look(&mut d, "08b-sent-today-two-returns-booked-with-less");
    let rows: Vec<_> = (0..3).map(|i| d.s().get_sy_rows().row_data(i).unwrap_or_default()).map(|r| (r.amount.to_string(), r.booked.to_string(), r.credit)).collect();
    let is = |i: usize, amount: &str, booked: &str, credit: bool| rows[i] == (amount.to_string(), booked.to_string(), credit);
    check("a return booked with less stands first and says so", is(0, "₹138.00", "₹38.00", true) && is(1, "₹138.00", "₹0.00", false) && rows[2].1.is_empty(), format!("{rows:?}"));
    let mut d = begin(shop(true));
    d.ctrl_shift("S");
    look(&mut d, "09-refused");
    d.key(SK::DownArrow);
    look(&mut d, "10-refused-the-second");
    net(&d, NetView { phase: Phase::SignedOut, ..good.clone() });
    look(&mut d, "10-refused-and-signed-out");
    net(&d, good.clone());
    d.key(SK::F2);
    look(&mut d, "11-held-back");
    d.h.till.borrow_mut().set_backup(BackupView { at: crate::autobackup::DEFAULT_AT, alarm: true, ..Default::default() });
    look(&mut d, "12-no-backup-place");
    let mut d = begin(MemoryStore::sample());
    d.key(SK::Escape);
    d.ctrl_shift("S");
    d.h.after();
    let waiting = d.s().get_sy_waiting();
    look(&mut d, "13-first-shift");
    check("the opened shift waits too", waiting == 1, format!("{waiting}"));
    let s = shop(false);
    let yesterday = Stamp::civil(2026, 12, 23, 20, 40, 330).unix;
    s.conn().execute("UPDATE outbox SET state = 'sent', done_unix = ?1", [yesterday]).expect("sent");
    let mut d = begin(s);
    d.ctrl_shift("S");
    look(&mut d, "14-everything-sent");
    d.key(SK::F4);
    look(&mut d, "15-nothing-sent-today");
    check("the sync centre fits in every size", cut.is_empty(), cut.join("; "));
}
