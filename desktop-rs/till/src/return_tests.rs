//! Goods that came back on another till: asked before cash is paid, against the test server, with the
//! till's own network thread.
use super::gst_tests::{pay, press, scan, Shop};
use super::*;
use crate::shop;
use crate::store::SqlStore;
use crate::sync::{Phase, SyncHandle};
use serde_json::{json, Value};
use std::time::{Duration, Instant};

/// What the window does twice a second: hands on what was asked, brings the answer.
fn turn(t: &mut Till, h: &SyncHandle) {
    let st = h.status();
    t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, returned: st.returned, ..Default::default() });
    if let Some(bill) = t.to_ask.take() {
        h.ask_returned(bill);
    }
}

fn answered(t: &mut Till, h: &SyncHandle) {
    let end = Instant::now() + Duration::from_secs(10);
    while t.r_ask.is_some() {
        assert!(Instant::now() < end, "no answer");
        std::thread::sleep(Duration::from_millis(10));
        turn(t, h);
    }
}

/// `n` bills of three pieces, all of them on the server.
fn sold(shop: &Shop, t: &mut Till, h: &SyncHandle, n: usize) {
    for _ in 0..n {
        (0..3).for_each(|_| scan(t));
        pay(t);
    }
    h.wake();
    assert_eq!(shop.booked(), (n, 0));
    turn(t, h);
}

/// Another till gives `q` pieces of this bill back.
fn elsewhere(shop: &Shop, bill: &str, id: &str, q: &str) {
    shop.m.with(|s| {
        let body = json!({"p_return": {"return_id": id, "sale_id": bill, "returned_at": "2026-12-12T12:00:00+05:30", "reason": null, "lines": [{"product_id": "p1", "qty": q}], "client_total": null}});
        let (_, said) = s.answer("aaaaaaaa-0000-4000-8000-000000000001", "till_process_return", &body);
        assert_eq!(said["ok"], true, "{said}");
    });
}

fn open(t: &mut Till) {
    press(t, Key::F(9));
    press(t, Key::Enter);
    assert_eq!(t.dialog, Dialog::Return, "{:?}", t.msg);
}

#[test]
fn no_cash_for_goods_that_came_back_on_another_till() {
    let shop = Shop::new("elsewhere");
    let h = shop.online();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    elsewhere(&shop, &bill, "other-till-1", "2");
    // the key waits for the answer
    open(&mut t);
    press(&mut t, Key::Char("2".into()));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::AskingShop));
    answered(&mut t, &h);
    assert_eq!((t.r_before.clone(), t.r_left(), t.msg.0), (vec![2 * MILLI], vec![MILLI], Msg::None));
    // the two that were typed are one too many now; one can still come back
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.r_over()), (Dialog::Return, Some((0, MILLI))));
    press(&mut t, Key::Char("1".into()));
    press(&mut t, Key::Enter);
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.last_return.as_ref().map(|r| r.amount)), (Dialog::ReturnDone, Some(11_800)));
    h.wake();
    shop.booked();
    shop.m.with(|s| assert_eq!((s.returns.len(), s.refund_differs.len()), (2, 0)));
    // again: this till's own return is not counted twice, and all is back
    press(&mut t, Key::Enter);
    open(&mut t);
    answered(&mut t, &h);
    assert_eq!((t.r_before.clone(), t.msg.0), (vec![3 * MILLI], Msg::AllReturned));
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::Return);
    h.stop();
}

#[test]
fn an_answer_that_is_late_or_none_does_not_hold_the_till() {
    let shop = Shop::new("late");
    let h = shop.online();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    // a server that does not say: as offline
    shop.m.with(|s| s.broken = Some("sales_returns"));
    open(&mut t);
    answered(&mut t, &h);
    assert_eq!((t.r_left(), t.msg.0), (vec![3 * MILLI], Msg::None));
    press(&mut t, Key::Esc);
    shop.m.with(|s| s.broken = None);
    press(&mut t, Key::Esc);
    // the wait is over before the answer: on to the question, and there the answer still counts
    elsewhere(&shop, &bill, "other-till-1", "3");
    open(&mut t);
    t.r_ask = Some(Instant::now());
    press(&mut t, Key::Char("1".into()));
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnConfirm);
    answered(&mut t, &h);
    assert_eq!((t.dialog, t.r_over()), (Dialog::Return, Some((0, 0))), "back to the page, nothing paid");
    assert_eq!(t.store.returned_qty(&bill), vec![0]);
    press(&mut t, Key::Esc);
    press(&mut t, Key::Esc);
    // no internet: not asked at all
    h.stop();
    t.set_net(NetView { phase: Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
    open(&mut t);
    assert_eq!((t.to_ask.take(), t.r_ask), (None, None));
}

/// A bill edited on the web: the numbers of its lines are other ones there, so nothing is paid here. Seen in
/// the answer of the server, and without internet in the copy of the shop's data.
#[test]
fn a_bill_that_was_edited_on_the_web_is_not_returned_here() {
    let shop = Shop::new("edited");
    let h = shop.online();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    let put = |lines: &[(&str, &str, &str)]| {
        shop.m.with(|s| {
            s.table_mut("sale_items").retain(|l| l["sale_id"] != bill.as_str());
            for (n, (p, q, rate)) in lines.iter().enumerate() {
                // not in the order of the ids
                s.table_mut("sale_items").push(json!({"id": format!("line-{}", 9 - n), "tenant_id": crate::mock::TENANT, "sale_id": bill, "line_no": n + 1, "product_id": p, "quantity": q, "rate": rate}));
            }
        })
    };
    let mut asked = |lines: &[(&str, &str, &str)]| {
        put(lines);
        open(&mut t);
        press(&mut t, Key::Char("1".into()));
        // the question may be on the screen already when the answer comes
        t.r_ask = Some(Instant::now());
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm);
        answered(&mut t, &h);
        let is = (t.dialog, t.msg.0, t.r_can_pay());
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog == Dialog::ReturnDone, is.2);
        press(&mut t, Key::Esc);
        press(&mut t, Key::Esc);
        is
    };
    let no = (Dialog::Return, Msg::BillEdited, false);
    assert_eq!(asked(&[("p1", "2", "100")]), no, "fewer");
    assert_eq!(asked(&[("p1", "3", "90.00")]), no, "another price");
    assert_eq!(asked(&[("p2", "3", "0"), ("p1", "3", "100")]), no, "a line before it");
    assert_eq!(asked(&[("p1", "3.000", "100")]), (Dialog::ReturnConfirm, Msg::None, true), "as it was sent");
    assert_eq!(t.store.returned_qty(&bill), vec![MILLI]);
    h.stop();
    // without internet
    let mut s = shop.file();
    let mut copy = |rate: &str| {
        // a row as the server sends it: every column, most of them empty
        let row = |s: &SqlStore, table: &str, say: Value| {
            let mut r: serde_json::Map<String, Value> = shop::columns(s, table).unwrap().into_iter().map(|c| (c, Value::Null)).collect();
            r.extend(say.as_object().unwrap().clone());
            Value::Object(r)
        };
        let (head, line) = (row(&s, "sales", json!({"id": bill})), row(&s, "sale_items", json!({"id": "line-1", "sale_id": bill, "line_no": 1, "product_id": "p1", "quantity": 3, "rate": rate})));
        shop::save_page(&mut s, shop::table("sales").unwrap(), &[head], &[line], &[], &shop::Mark::default()).unwrap();
    };
    t.set_net(NetView { phase: Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
    copy("90.00");
    press(&mut t, Key::F(9));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog == Dialog::Return, t.msg.0), (false, Msg::BillEdited));
    press(&mut t, Key::Esc);
    copy("100");
    open(&mut t);
}

/// 25.00 for three at a discount: 8.33 each time, and 0.01 is left over. A server that settles it with the
/// last return (20270295) and one that does not: each books what the till paid, also when a piece came back elsewhere.
#[test]
fn the_last_return_of_a_bill_is_paid_as_the_server_books_it() {
    for (closes, there) in [(false, false), (true, false), (true, true)] {
        let shop = Shop::with(&format!("closes-{closes}-{there}"), |s| {
            s.bill_gst_way = closes;
            s.tax_mode = "NONE".into();
            s.add_product("p2", "Jaggery", "10.00", "0", Some("8900000000024"), "pcs", "100");
        });
        let h = shop.online();
        let mut t = shop.till();
        let p = t.store.search_products("Jaggery", 1).0.remove(0);
        let l = crate::bill::Line { product_id: p.id, name: p.name, code: p.code, qty: 3 * MILLI, loose: false, rate: 1_000, tax_bp: 0, cost: 0 };
        let b = crate::bill::Bill { lines: vec![l], discount: 500, customer_id: None, mode: crate::bill::TaxMode::None };
        let at = t.clock.now();
        let bill = t.store.save_bill(at, b, vec![(Method::Cash, 2_500)], 0).unwrap().id;
        h.wake();
        assert_eq!(shop.booked().0, 1);
        turn(&mut t, &h);
        let mut paid = Vec::new();
        for n in 0..3 {
            if there && n == 1 {
                shop.m.with(|s| {
                    let body = json!({"p_return": {"return_id": "elsewhere-1", "sale_id": bill, "returned_at": "2026-12-12T12:00:00+05:30", "reason": null, "lines": [{"product_id": "p2", "qty": "1"}], "client_total": null}});
                    assert_eq!(s.answer("aaaaaaaa-0000-4000-8000-000000000001", "till_process_return", &body).1["ok"], true);
                });
                continue;
            }
            open(&mut t);
            answered(&mut t, &h);
            press(&mut t, Key::Char("1".into()));
            let shown = t.r_total();
            press(&mut t, Key::Enter);
            press(&mut t, Key::Enter);
            assert_eq!((t.dialog, t.last_return.as_ref().map(|r| r.amount)), (Dialog::ReturnDone, Some(shown)));
            paid.push(shown);
            press(&mut t, Key::Enter);
            h.wake();
            shop.booked();
            turn(&mut t, &h);
        }
        let want: &[i64] = match (closes, there) {
            (false, _) => &[833, 833, 833],
            (true, false) => &[833, 833, 834],
            (true, true) => &[833, 834],
        };
        assert_eq!(paid, want, "closes {closes}, elsewhere {there}");
        shop.m.with(|s| assert_eq!((s.returns.len(), s.refund_differs.clone()), (3, vec![])));
        h.stop();
    }
}
