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

/// The question was drawn after `since`, and from then on it takes no Enter for [`READING`]. The end of that is then
/// put an hour off: a PC with much to do would come to it between two steps of a test.
fn still_reading(d: &crate::drive::Driver, since: Instant) {
    let mut t = d.h.till.borrow_mut();
    let until = &mut t.r_drawn.as_mut().expect("the question").2;
    assert_eq!(READING, Duration::from_millis(600));
    assert!(*until >= since + READING);
    *until = Instant::now() + Duration::from_secs(3_600);
}

/// [`READING`] is over.
fn was_read(d: &crate::drive::Driver) {
    d.h.till.borrow_mut().r_drawn.as_mut().expect("the question").2 = Instant::now();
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
    let h = shop.online_without_the_copy();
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

/// One bill of the shop's copy, as the server sends it: every column, most of them empty.
fn copied(shop: &Shop, bill: &str, head: Value) {
    let mut s = shop.file();
    let row = |table: &str, say: Value| {
        let mut r: serde_json::Map<String, Value> = shop::columns(&s, table).unwrap().into_iter().map(|c| (c, Value::Null)).collect();
        r.extend(say.as_object().unwrap().clone());
        Value::Object(r)
    };
    let mut head = head;
    head["id"] = json!(bill);
    let (head, line) = (row("sales", head), row("sale_items", json!({"id": "line-1", "sale_id": bill, "line_no": 1, "product_id": "p1", "quantity": 3, "rate": "100"})));
    shop::save_page(&mut s, shop::table("sales").unwrap(), &[head], &[line], &[], &shop::Mark::default()).unwrap();
}

fn offline(t: &mut Till) {
    t.set_net(NetView { phase: Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
}

/// Pays nothing for the open bill, whatever is pressed, and says why.
fn pays_nothing(t: &mut Till, bill: &str, why: Msg) {
    let drawer = t.expected_cash();
    for k in [Key::Enter, Key::Char("1".into()), Key::Enter, Key::Enter, Key::Enter] {
        press(t, k);
        assert!(!matches!(t.dialog, Dialog::ReturnConfirm | Dialog::ReturnDone), "{:?}", t.dialog);
    }
    assert_eq!((t.msg.0, t.expected_cash(), t.store.returned_qty(bill)), (why, drawer, vec![0]));
    press(t, Key::Esc);
    press(t, Key::Esc);
}

/// The owner voids a bill in the web app, then the customer comes to the till with the receipt.
#[test]
fn a_bill_that_was_voided_on_the_web_is_not_paid_out() {
    let shop = Shop::new("webvoid");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    let at = "2026-12-12T12:00:00+05:30";
    let on_the_server = |field: &str, v: Value| {
        shop.m.with(|s| s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()[field] = v);
    };
    // deleted there is the same
    for field in ["voided_at", "deleted_at"] {
        on_the_server(field, json!(at));
        // the answer is there before the key
        open(&mut t);
        answered(&mut t, &h);
        assert_eq!((t.msg.0, t.r_can_pay()), (Msg::VoidedElsewhere, false), "{field}");
        pays_nothing(&mut t, &bill, Msg::VoidedElsewhere);
        // the question "Pay out?" is on the screen already
        open(&mut t);
        press(&mut t, Key::Char("3".into()));
        t.r_ask = Some(Instant::now());
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm);
        answered(&mut t, &h);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::VoidedElsewhere), "{field}");
        pays_nothing(&mut t, &bill, Msg::VoidedElsewhere);
        on_the_server(field, Value::Null);
    }
    // without internet: what the copy of the shop's bills says
    h.stop();
    offline(&mut t);
    for head in [json!({"status": "VOIDED", "voided_at": at}), json!({"deleted_at": at})] {
        copied(&shop, &bill, head);
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Bills, Msg::VoidedElsewhere));
        press(&mut t, Key::Esc);
    }
    // the copy hears of it while the question is on the screen
    copied(&shop, &bill, json!({"totalAmount": "354.00"}));
    open(&mut t);
    press(&mut t, Key::Char("3".into()));
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnConfirm);
    copied(&shop, &bill, json!({"totalAmount": "354.00", "voided_at": at}));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0, t.store.returned_qty(&bill)), (Dialog::Return, Msg::VoidedElsewhere, vec![0]));
    press(&mut t, Key::Esc);
    press(&mut t, Key::Esc);
    // not voided any more
    copied(&shop, &bill, json!({"totalAmount": "354.00"}));
    open(&mut t);
}

/// The same items at the same prices, and another total: the discount or the GST rate was changed there.
#[test]
fn a_bill_with_another_total_or_discount_on_the_web_is_not_returned_here() {
    let shop = Shop::new("webmoney");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    assert_eq!(t.last_saved.as_ref().unwrap().totals.total, 35_400);
    let heads = [
        ("the discount", json!({"totalAmount": "236.00", "discount": "100.00"}), Some(Msg::BillEdited)),
        ("the GST rate", json!({"totalAmount": "315.00", "discount": "0.00"}), Some(Msg::BillEdited)),
        ("both, the total is the same", json!({"totalAmount": "354.00", "discount": "20.00"}), Some(Msg::BillEdited)),
        ("half a paisa", json!({"totalAmount": "354.005", "discount": 0}), Some(Msg::BillEdited)),
        ("nothing", json!({"totalAmount": "354.00", "discount": "0.00"}), None),
        ("nothing, written shorter", json!({"totalAmount": 354, "discount": null}), None),
        ("no total: it is not known", json!({"totalAmount": null, "discount": null}), None),
    ];
    for (name, head, why) in &heads {
        shop.m.with(|s| {
            let row = s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap();
            head.as_object().unwrap().iter().for_each(|(k, v)| row[k] = v.clone());
        });
        open(&mut t);
        answered(&mut t, &h);
        press(&mut t, Key::Char("1".into()));
        assert_eq!(t.r_can_pay(), why.is_none(), "{name}");
        if let Some(why) = why {
            pays_nothing(&mut t, &bill, *why);
        } else {
            press(&mut t, Key::Enter);
            assert_eq!(t.dialog, Dialog::ReturnConfirm, "{name}");
            (0..3).for_each(|_| press(&mut t, Key::Esc));
        }
    }
    h.stop();
    offline(&mut t);
    for (name, head, why) in heads {
        copied(&shop, &bill, head);
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.msg.0), why.map_or((Dialog::Return, Msg::None), |w| (Dialog::Bills, w)), "{name}");
        press(&mut t, Key::Esc);
        press(&mut t, Key::Esc);
    }
}

/// A walk-in bill is given a customer in the web app: the server puts the refund on that account, so no cash
/// goes out here. When the customer is taken off the bill again it is paid as before.
#[test]
fn a_walk_in_bill_that_was_given_a_customer_on_the_web_is_not_paid_in_cash() {
    let shop = Shop::new("webname");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    let named = |c: Value| shop.m.with(|s| s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()["shopId"] = c);
    named(json!("client-1"));
    open(&mut t);
    answered(&mut t, &h);
    assert_eq!((t.msg.0, t.r_can_pay()), (Msg::NamedElsewhere, false));
    pays_nothing(&mut t, &bill, Msg::NamedElsewhere);
    // the question is on the screen already when the answer comes
    open(&mut t);
    press(&mut t, Key::Char("1".into()));
    t.r_ask = Some(Instant::now());
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnConfirm);
    answered(&mut t, &h);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::NamedElsewhere));
    pays_nothing(&mut t, &bill, Msg::NamedElsewhere);
    // taken off again
    for nobody in [Value::Null, json!(""), json!("WALKIN")] {
        named(nobody);
        open(&mut t);
        answered(&mut t, &h);
        press(&mut t, Key::Char("1".into()));
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.msg.0), (Dialog::ReturnConfirm, Msg::None));
        (0..3).for_each(|_| press(&mut t, Key::Esc));
    }
    // without internet
    h.stop();
    offline(&mut t);
    copied(&shop, &bill, json!({"totalAmount": "354.00", "shopId": "client-1"}));
    press(&mut t, Key::F(9));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Bills, Msg::NamedElsewhere));
    press(&mut t, Key::Esc);
    copied(&shop, &bill, json!({"totalAmount": "354.00", "shopId": null}));
    open(&mut t);
    press(&mut t, Key::Char("1".into()));
    press(&mut t, Key::Enter);
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.last_return.as_ref().map(|r| r.amount)), (Dialog::ReturnDone, Some(11_800)));
}

/// A shop with two customers, and a bill of the first one that the server has.
fn sold_to_a_customer(tag: &str) -> (Shop, SyncHandle, Till, String) {
    let shop = Shop::with(tag, |s| {
        for (id, name) in [("client-1", "Anil Stores"), ("client-2", "Beena Stores")] {
            s.clients.insert(id.into(), json!({"id": id}));
            s.table_mut("clients").push(json!({"id": id, "tenant_id": crate::mock::TENANT, "name": name, "contact": "900000000", "outstanding_balance": "0", "deleted_at": null, "updated_at": "2026-12-12T00:00:00+05:30"}));
        }
    });
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    (0..3).for_each(|_| scan(&mut t));
    press(&mut t, Key::F(3));
    "Anil".chars().for_each(|c| press(&mut t, Key::Char(c.to_string())));
    press(&mut t, Key::Enter);
    assert!(t.bill.customer_id.is_some());
    pay(&mut t);
    h.wake();
    assert_eq!(shop.booked(), (1, 0));
    turn(&mut t, &h);
    let bill = t.last_saved.clone().unwrap().id;
    shop.m.with(|s| assert_eq!(s.table_mut("sales").iter().find(|r| r["id"] == bill.as_str()).unwrap()["shopId"], "client-1"));
    (shop, h, t, bill)
}

/// A bill of a customer is given to another one in the web app, or to nobody: the server would put the refund on
/// that account, so nothing is returned here. With its own customer again it is returned as before.
#[test]
fn a_bill_whose_customer_was_changed_on_the_web_is_not_returned_here() {
    let (shop, h, mut t, bill) = sold_to_a_customer("webother");
    let put = |c: &Value| shop.m.with(|s| s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()["shopId"] = c.clone());
    let others = [json!("client-2"), json!("unknown-here"), Value::Null, json!(""), json!("WALKIN")];
    for other in &others {
        put(other);
        open(&mut t);
        answered(&mut t, &h);
        assert_eq!((t.msg.0, t.r_can_pay()), (Msg::CustomerChanged, false), "{other}");
        // whose it is now, by name when this PC knows it
        let whose = [("client-2", Some("Beena Stores")), ("unknown-here", Some(""))].into_iter().find(|(id, _)| other == id).and_then(|(_, n)| n);
        assert_eq!(t.r_others.holder.as_deref(), whose, "{other}");
        pays_nothing(&mut t, &bill, Msg::CustomerChanged);
        // the question is on the screen already when the answer comes
        open(&mut t);
        press(&mut t, Key::Char("1".into()));
        t.r_ask = Some(Instant::now());
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm, "{other}");
        answered(&mut t, &h);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::CustomerChanged), "{other}");
        pays_nothing(&mut t, &bill, Msg::CustomerChanged);
        // said at once, also when what came back cannot be read
        shop.m.with(|s| s.broken = Some("sales_returns"));
        open(&mut t);
        answered(&mut t, &h);
        pays_nothing(&mut t, &bill, Msg::CustomerChanged);
        shop.m.with(|s| s.broken = None);
    }
    h.stop();
    // without internet: as far as this PC's copy knows
    offline(&mut t);
    for other in &others {
        copied(&shop, &bill, json!({"totalAmount": "354.00", "shopId": other}));
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Bills, Msg::CustomerChanged), "{other}");
        press(&mut t, Key::Esc);
    }
    // the copy hears of it while the question is on the screen
    copied(&shop, &bill, json!({"totalAmount": "354.00", "shopId": "client-1"}));
    open(&mut t);
    press(&mut t, Key::Char("1".into()));
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnConfirm);
    copied(&shop, &bill, json!({"totalAmount": "354.00", "shopId": "client-2"}));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0, t.store.returned_qty(&bill)), (Dialog::Return, Msg::CustomerChanged, vec![0]));
}

/// Once the server has another bill, the page takes nothing: no key and no click fills a box or picks a way to pay,
/// what was typed before is gone, and the red line stays until the page is left.
#[test]
fn a_stopped_return_takes_no_quantity() {
    let (shop, h, mut t, bill) = sold_to_a_customer("webstopped");
    let cases = [("shopId", json!("client-2"), Msg::CustomerChanged), ("totalAmount", json!("236.00"), Msg::BillEdited), ("voided_at", json!("2026-12-12T12:00:00+05:30"), Msg::VoidedElsewhere)];
    for (field, v, why) in &cases {
        let put = |v: Value| shop.m.with(|s| std::mem::replace(&mut s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()[*field], v));
        let was = put(v.clone());
        open(&mut t);
        press(&mut t, Key::Char("2".into()));
        answered(&mut t, &h);
        let same = |t: &Till, after: &str| assert_eq!((t.dialog, t.msg.0, t.r_total(), t.r_values(), t.r_can_pay()), (Dialog::Return, *why, 0, vec![0], false), "{field} {after}");
        same(&t, "the answer");
        for k in [Key::Char("1".into()), Key::Char("+".into()), Key::Char("-".into()), Key::Backspace, Key::Up, Key::Down, Key::Tab, Key::Enter] {
            press(&mut t, k.clone());
            same(&t, &format!("{k:?}"));
        }
        t.key(Key::Char("a".into()), Mods { ctrl: true, ..Default::default() });
        same(&t, "Ctrl A");
        for d in 1..=4 {
            t.key(Key::Char(d.to_string()), Mods { alt: true, ..Default::default() });
            same(&t, "Alt");
        }
        for (what, i) in [("ret-line", 0), ("ret-method", 0), ("ret-method", 3)] {
            t.pick(what, i);
            same(&t, what);
        }
        press(&mut t, Key::Esc);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Bills, Msg::None), "{field}");
        press(&mut t, Key::Esc);
        put(was);
    }
    h.stop();
}

/// "About this till" is for when nothing else is open: over a return, stopped or not, over the question before the
/// pay-out or over a payment it would take that away, and closing it would end on billing.
#[test]
fn about_does_not_open_over_a_return_or_a_payment() {
    let (shop, h, mut t, bill) = sold_to_a_customer("about");
    let about = |t: &mut Till| t.key(Key::Char("A".into()), Mods { ctrl: true, shift: true, ..Default::default() });
    about(&mut t);
    assert_eq!(t.dialog, Dialog::About, "from billing");
    about(&mut t);
    assert_eq!(t.dialog, Dialog::None);
    // a stopped return
    let mark = |v: Value| shop.m.with(|s| s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()["voided_at"] = v);
    mark(json!("2026-12-12T12:00:00+05:30"));
    open(&mut t);
    answered(&mut t, &h);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::VoidedElsewhere));
    about(&mut t);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::VoidedElsewhere), "a stopped return");
    (0..2).for_each(|_| press(&mut t, Key::Esc));
    mark(Value::Null);
    // one that goes on, and its question
    open(&mut t);
    answered(&mut t, &h);
    press(&mut t, Key::Char("1".into()));
    about(&mut t);
    assert_eq!((t.dialog, t.r_values()), (Dialog::Return, vec![MILLI]), "a return");
    press(&mut t, Key::Enter);
    about(&mut t);
    assert_eq!(t.dialog, Dialog::ReturnConfirm, "the question");
    (0..3).for_each(|_| press(&mut t, Key::Esc));
    // a payment
    scan(&mut t);
    press(&mut t, Key::F(10));
    about(&mut t);
    assert_eq!(t.dialog, Dialog::Pay);
    h.stop();
}

/// The server said that one came back elsewhere, then this PC's copy hears that the customer was changed: the page
/// stops, and still shows what is back and what is left as the server said it.
#[test]
fn a_stop_from_the_copy_keeps_what_came_back_elsewhere() {
    let (shop, h, mut t, bill) = sold_to_a_customer("keepback");
    elsewhere(&shop, &bill, "other-till-1", "1");
    open(&mut t);
    answered(&mut t, &h);
    assert_eq!((t.r_before.clone(), t.r_left()), (vec![MILLI], vec![2 * MILLI]));
    press(&mut t, Key::Char("1".into()));
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnConfirm);
    copied(&shop, &bill, json!({"totalAmount": "354.00", "shopId": "client-2"}));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::CustomerChanged));
    assert_eq!((t.r_holder(), t.r_others.goods.len(), t.r_others.given), (Some(Some("Beena Stores")), 1, 11_800), "all that is known of the bill");
    assert_eq!((t.r_before.clone(), t.r_left()), (vec![MILLI], vec![2 * MILLI]));
    h.stop();
}

/// The same customer there, or no word of the bill: the return is kept as credit, as before.
#[test]
fn a_bill_with_its_own_customer_is_returned_as_credit() {
    for silent in [false, true] {
        let (shop, h, mut t, bill) = sold_to_a_customer(if silent { "ownsilent" } else { "own" });
        shop.m.with(|s| s.broken = silent.then_some("sales"));
        open(&mut t);
        answered(&mut t, &h);
        assert_eq!(t.msg.0, Msg::None, "{silent}");
        press(&mut t, Key::Char("1".into()));
        press(&mut t, Key::Enter);
        press(&mut t, Key::Enter);
        let r = t.last_return.clone().expect("a return");
        assert_eq!((t.dialog, r.amount, r.method), (Dialog::ReturnDone, 11_800, Method::Credit), "{silent}");
        assert_eq!(t.store.returned_qty(&bill), vec![MILLI], "{silent}");
        h.stop();
    }
}

/// The server says "voided", "another amount" or "a customer", and what came back before it cannot say, or only
/// after the till has stopped waiting: what it said of the bill stands, and nothing is paid.
#[test]
fn what_the_server_said_of_the_bill_stands_when_the_other_reads_fail_or_are_late() {
    let shop = Shop::new("webhalf");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    // one piece came back elsewhere, so both tables are read
    elsewhere(&shop, &bill, "other-till-1", "1");
    let cases = [("voided_at", json!("2026-12-12T12:00:00+05:30"), Msg::VoidedElsewhere), ("totalAmount", json!("236.00"), Msg::BillEdited), ("shopId", json!("client-1"), Msg::NamedElsewhere)];
    let wait = crate::returned::WAIT;
    for table in ["sales_returns", "sales_return_items"] {
        for late in [false, true] {
            shop.m.with(|s| (s.broken, s.late) = if late { (None, Some((table, wait.as_millis() as u64 + 1_000))) } else { (Some(table), None) });
            for (field, v, why) in &cases {
                let put = |v: Value| shop.m.with(|s| std::mem::replace(&mut s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()[*field], v));
                let was = put(v.clone());
                let from = Instant::now();
                open(&mut t);
                answered(&mut t, &h);
                assert!(from.elapsed() < wait, "{table} {late} {field}: said at once, not after the other reads");
                assert_eq!((t.msg.0, t.r_can_pay()), (*why, false), "{table} {late} {field}");
                pays_nothing(&mut t, &bill, *why);
                put(was);
            }
            // the bill is as it was: as without an answer, the same as before
            open(&mut t);
            answered(&mut t, &h);
            assert_eq!((t.msg.0, t.r_left()), (Msg::None, vec![3 * MILLI]), "{table} {late}");
            (0..2).for_each(|_| press(&mut t, Key::Esc));
        }
    }
    h.stop();
}

/// The question before the pay-out says so when the server was not heard, or not to the end. It stops nothing.
#[test]
fn the_question_says_when_the_bill_was_not_checked() {
    let shop = Shop::new("unchecked");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    elsewhere(&shop, &bill, "other-till-1", "1");
    let question = |t: &mut Till| {
        press(t, Key::Char("1".into()));
        press(t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm, "{:?}", t.msg);
        let says = t.r_not_checked();
        (0..3).for_each(|_| press(t, Key::Esc));
        says
    };
    let wait = crate::returned::WAIT.as_millis() as u64;
    for table in ["sales", "sale_items", "sales_returns", "sales_return_items"] {
        for late in [false, true] {
            shop.m.with(|s| (s.broken, s.late) = if late { (None, Some((table, wait + 1_000))) } else { (Some(table), None) });
            open(&mut t);
            answered(&mut t, &h);
            assert!(question(&mut t), "{table} {late}");
        }
    }
    shop.m.with(|s| (s.broken, s.late) = (None, None));
    open(&mut t);
    answered(&mut t, &h);
    assert!(!question(&mut t), "all of it was said");
    // the question is there before the answer: the words go when it comes
    open(&mut t);
    press(&mut t, Key::Char("1".into()));
    t.r_ask = Some(Instant::now());
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.r_not_checked()), (Dialog::ReturnConfirm, true));
    answered(&mut t, &h);
    assert_eq!((t.dialog, t.r_not_checked()), (Dialog::ReturnConfirm, false));
    (0..3).for_each(|_| press(&mut t, Key::Esc));
    // no internet
    h.stop();
    offline(&mut t);
    copied(&shop, &bill, json!({"totalAmount": "354.00"}));
    open(&mut t);
    assert!(question(&mut t), "the copy may be behind");
    // a bill that never left this PC
    (0..3).for_each(|_| scan(&mut t));
    pay(&mut t);
    open(&mut t);
    assert!(!question(&mut t), "the server does not have it");
    // it is only said: the return is paid as before
    press(&mut t, Key::F(9));
    press(&mut t, Key::Down);
    press(&mut t, Key::Enter);
    press(&mut t, Key::Char("1".into()));
    press(&mut t, Key::Enter);
    assert!(t.r_not_checked());
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.store.returned_qty(&bill)), (Dialog::ReturnDone, vec![MILLI]));
}

/// Only the bill's own row is late or not read: what the other reads said counts.
#[test]
fn what_came_back_counts_when_the_bill_itself_is_not_read() {
    for late in [false, true] {
        let shop = Shop::new(&format!("ownrow-{late}"));
        let h = shop.online_without_the_copy();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 2);
        let bills: Vec<String> = t.store.recent_bills(2).iter().map(|b| b.id.clone()).collect();
        elsewhere(&shop, &bills[0], "other-till-1", "3");
        shop.m.with(|s| {
            s.table_mut("sale_items").iter_mut().find(|l| l["sale_id"] == bills[1].as_str()).unwrap()["rate"] = json!("90");
            (s.broken, s.late) = if late { (None, Some(("sales", crate::returned::WAIT.as_millis() as u64 + 1_000))) } else { (Some("sales"), None) };
        });
        let drawer = t.expected_cash();
        // all of it is back on another till
        open(&mut t);
        answered(&mut t, &h);
        assert_eq!((t.r_left(), t.msg.0, t.r_not_checked()), (vec![0], Msg::AllReturned, true), "late {late}");
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.expected_cash()), (Dialog::Return, drawer));
        (0..2).for_each(|_| press(&mut t, Key::Esc));
        // a line at another price
        press(&mut t, Key::F(9));
        press(&mut t, Key::Down);
        press(&mut t, Key::Enter);
        answered(&mut t, &h);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Return, Msg::BillEdited), "late {late}");
        pays_nothing(&mut t, &bills[1], Msg::BillEdited);
        h.stop();
    }
}

/// What the server said counts as soon as it said it, while the rest is still waited for.
#[test]
fn a_part_of_the_answer_is_there_before_the_end_of_it() {
    for all_back in [false, true] {
        let shop = Shop::new(&format!("part-{all_back}"));
        let h = shop.online_without_the_copy();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 1);
        let bill = t.last_saved.clone().unwrap().id;
        if all_back {
            elsewhere(&shop, &bill, "other-till-1", "3");
        }
        shop.m.with(|s| {
            if !all_back {
                s.table_mut("sale_items").iter_mut().find(|l| l["sale_id"] == bill.as_str()).unwrap()["rate"] = json!("90");
            }
            s.late = Some(("sales", 60_000));
        });
        open(&mut t);
        let why = if all_back { Msg::AllReturned } else { Msg::BillEdited };
        while t.msg.0 != why {
            assert!(t.r_ask.is_some_and(|until| Instant::now() < until), "all back {all_back}: not told before the end");
            turn(&mut t, &h);
            std::thread::sleep(Duration::from_millis(5));
        }
        let drawer = t.expected_cash();
        (0..5).for_each(|_| press(&mut t, Key::Enter));
        assert_eq!((t.dialog, t.expected_cash()), (Dialog::Return, drawer), "all back {all_back}");
        // the end brings no other word
        answered(&mut t, &h);
        (0..5).for_each(|_| press(&mut t, Key::Enter));
        assert_eq!((t.dialog, t.expected_cash()), (Dialog::Return, drawer), "all back {all_back}");
        h.stop();
    }
}

/// The real window on the shop's file, at an empty bill.
fn window(shop: &Shop, h: Option<SyncHandle>, online: bool) -> crate::drive::Driver {
    let d = crate::drive::start_with(Box::new(shop.file()), crate::drive::sample_clock(), h, None);
    {
        let mut t = d.h.till.borrow_mut();
        t.screen = Screen::Billing;
        t.set_net(NetView { phase: Phase::Linked, online, ready: true, linked: true, ..Default::default() });
    }
    d.h.after();
    d
}

/// "Items / Qty" on the slip and "items, units" on the screen are the same two numbers, for weighed goods too.
#[test]
fn the_screen_and_the_slip_count_the_goods_alike() {
    use slint::platform::Key as SK;
    let shop = Shop::with("units", |s| {
        s.add_product("w1", "Weighed 1", "40.00", "0", None, "kg", "100");
        s.add_product("w2", "Weighed 2", "60.00", "0", None, "kg", "100");
    });
    {
        let mut t = shop.till();
        let line = |t: &Till, name: &str, qty: i64, loose: bool| {
            let p = t.store.search_products(name, 1).0.remove(0);
            crate::bill::Line { product_id: p.id, name: p.name, code: p.code, qty, loose, rate: 4_000, tax_bp: 0, cost: 0 }
        };
        let lines = vec![line(&t, "Rice", 9_000, false), line(&t, "Weighed 1", 9_000, true), line(&t, "Weighed 2", 9_000, true)];
        let b = crate::bill::Bill { lines, discount: 0, customer_id: None, mode: crate::bill::TaxMode::Exclusive };
        let (at, total) = (t.clock.now(), b.totals().total);
        t.store.save_bill(at, b, vec![(Method::Cash, total)], 0).unwrap();
    }
    let d = window(&shop, None, false);
    for (typed, says) in [(["2", "", ""], "1 / 2"), (["", "0.5", ""], "1 / 0.5"), (["2", "0.5", ""], "2 / 2.5"), (["1", "1.25", "0.755"], "3 / 3.005"), (["", "2", "1"], "2 / 3")] {
        d.key(SK::F9);
        d.key(SK::Return);
        d.h.till.borrow_mut().r_qty = typed.iter().map(|q| q.to_string()).collect();
        d.h.after();
        let screen = |at: &str| assert_eq!(format!("{} / {}", d.s().get_r_items(), d.s().get_r_units()), says, "{at} {typed:?}");
        screen("the page");
        d.key(SK::Return);
        assert_eq!(d.h.till.borrow().dialog, Dialog::ReturnConfirm, "{typed:?}");
        screen("the question");
        std::thread::sleep(READING);
        d.key(SK::Return);
        let t = d.h.till.borrow();
        assert_eq!(t.dialog, Dialog::ReturnDone, "{typed:?}");
        let r = t.store.return_receipt(&t.last_return.as_ref().unwrap().id).unwrap();
        let w = crate::receipt::Words::english();
        let slip = crate::receipt::rows(&r, &w, &t.cur, t.tax.label).into_iter().find_map(|r| match r {
            crate::receipt::Row::Pair { left, right, .. } if left == w.items_qty => Some(right),
            _ => None,
        });
        assert_eq!(slip.as_deref(), Some(says), "the slip {typed:?}");
        drop(t);
        d.key(SK::Escape);
    }
}

/// Without an answer nobody knows whether the bill is still this customer's, and the question says so by name. With
/// one it says that the customer was looked at too. A walk-in bill has no customer to speak of.
#[test]
fn the_question_says_when_the_customer_was_not_checked() {
    use crate::returned::Returned;
    use slint::{platform::Key as SK, ComponentHandle};
    let (shop, h, t, bill_id) = sold_to_a_customer("askwhose");
    h.stop();
    drop(t);
    let d = window(&shop, None, false);
    let ask = |d: &crate::drive::Driver| {
        d.key(SK::F9);
        d.key(SK::Return);
        d.text("1");
        d.key(SK::Return);
        assert_eq!(d.h.till.borrow().dialog, Dialog::ReturnConfirm);
        assert_eq!((d.s().get_r_not_checked(), d.s().get_r_checked()), (true, false));
        d.ui.global::<crate::Words>().invoke_r_unchecked_words()
    };
    let says = ask(&d);
    assert!(says.contains("Anil Stores may not be the customer on this bill any more"), "{says}");
    assert!(says.contains("changed or cancelled") && says.contains("back already"), "{says}");
    {
        let mut t = d.h.till.borrow_mut();
        t.ask_again();
        let others = Some(Elsewhere { checked: true, ..Default::default() });
        t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, returned: Some(Returned { bill_id, others, ended: true }), ..Default::default() });
    }
    d.h.after();
    assert_eq!((d.s().get_r_not_checked(), d.s().get_r_checked()), (false, true));
    let says = d.ui.global::<crate::Words>().invoke_r_checked_words();
    assert!(says.contains("customer, items and total"), "{says}");

    let shop = Shop::new("askwalkin");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    h.stop();
    drop(t);
    let d = window(&shop, None, false);
    let says = ask(&d);
    assert!(says.contains("changed or cancelled") && !says.contains("customer"), "{says}");
    assert!(!d.ui.global::<crate::Words>().invoke_r_checked_words().contains("customer"));
}

/// The answer comes while the question is open, and the window has not looked since: Enter pays nothing.
#[test]
fn enter_on_the_question_counts_only_after_the_news() {
    use slint::platform::Key as SK;
    for all_back in [false, true] {
        let shop = Shop::new(&format!("news-{all_back}"));
        let h = shop.online_without_the_copy();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 1);
        drop(t);
        let bill = shop.file().recent_bills(1).remove(0).id;
        if all_back {
            elsewhere(&shop, &bill, "other-till-1", "3");
        }
        shop.m.with(|s| {
            if !all_back {
                s.table_mut("sale_items").iter_mut().find(|l| l["sale_id"] == bill.as_str()).unwrap()["rate"] = json!("90");
            }
            s.late = Some((if all_back { "sales_returns" } else { "sale_items" }, 1_500));
        });
        let d = window(&shop, Some(h), true);
        let drawer = d.h.till.borrow().expected_cash();
        let state = || {
            let t = d.h.till.borrow();
            (t.dialog, t.msg.0, t.expected_cash())
        };
        d.key(SK::F9);
        d.key(SK::Return);
        d.text("3");
        // as if the wait were over
        d.h.till.borrow_mut().r_ask = Some(Instant::now());
        d.key(SK::Return);
        assert_eq!(state(), (Dialog::ReturnConfirm, Msg::None, drawer), "all back {all_back}");
        std::thread::sleep(Duration::from_millis(2_500));
        d.key(SK::Return);
        assert_eq!(state(), (Dialog::Return, if all_back { Msg::AllReturned } else { Msg::BillEdited }, drawer), "all back {all_back}");
        (0..3).for_each(|_| d.key(SK::Return));
        assert_eq!((state().0, state().2), (Dialog::Return, drawer), "all back {all_back}");
        d.h.sync.as_ref().unwrap().shutdown(Duration::from_secs(10));
    }
}

/// Enter held a moment too long: it neither opens the question, nor answers it, nor closes the page after it.
#[test]
fn a_held_enter_pays_nothing_out() {
    use slint::platform::{Key as SK, WindowEvent};
    for online in [false, true] {
        let shop = Shop::new(&format!("held-{online}"));
        let h = shop.online_without_the_copy();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 1);
        h.stop();
        drop(t);
        // online: the server never answers
        let d = window(&shop, None, online);
        let dialog = || d.h.till.borrow().dialog;
        let hold = || {
            let end = Instant::now() + crate::returned::WAIT + Duration::from_millis(500);
            while Instant::now() < end {
                d.win.dispatch_event(WindowEvent::KeyPressRepeated { text: SK::Return.into() });
                std::thread::sleep(Duration::from_millis(33));
            }
            d.ev(SK::Return.into(), false);
        };
        d.key(SK::F9);
        d.key(SK::Return);
        d.text("1");
        // the wait begins with the page: held over its end
        d.ev(SK::Return.into(), true);
        let first = dialog();
        assert_eq!(first, if online { Dialog::Return } else { Dialog::ReturnConfirm });
        hold();
        assert_eq!(dialog(), first, "online {online}");
        if online {
            d.ev(SK::Return.into(), true);
            hold();
        }
        assert_eq!((dialog(), d.h.till.borrow().last_return.is_none()), (Dialog::ReturnConfirm, true), "online {online}");
        // pressed anew: it is the answer, and the page with the amount to give stays
        d.ev(SK::Return.into(), true);
        hold();
        assert_eq!(dialog(), Dialog::ReturnDone, "online {online}");
        d.key(SK::Return);
        assert_eq!(dialog(), Dialog::None, "online {online}");
    }
}

/// Two presses of an impatient hand: the second one was meant for the page before the question.
#[test]
fn a_fast_second_enter_pays_nothing_out() {
    use slint::platform::Key as SK;
    let shop = Shop::new("fast");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    h.stop();
    drop(t);
    let d = window(&shop, None, false);
    let enter = || {
        d.ev(SK::Return.into(), true);
        d.ev(SK::Return.into(), false);
    };
    let asks = || {
        let t = d.h.till.borrow();
        (t.dialog, t.last_return.is_none(), d.s().get_r_early())
    };
    d.key(SK::F9);
    d.key(SK::Return);
    d.text("1");
    for time in [1, 2] {
        let since = Instant::now();
        enter();
        assert_eq!(asks(), (Dialog::ReturnConfirm, true, false), "time {time}");
        still_reading(&d, since);
        enter();
        assert_eq!(asks(), (Dialog::ReturnConfirm, true, true), "time {time}: not taken, and it says so");
        // a double click ends on the button of the question
        d.s().invoke_press("Enter".into());
        assert_eq!(asks(), (Dialog::ReturnConfirm, true, true), "time {time}: the mouse");
        // back at once, and the next question says nothing of it
        d.key(SK::Escape);
        assert_eq!(asks(), (Dialog::Return, true, false), "time {time}");
    }
    let since = Instant::now();
    enter();
    still_reading(&d, since);
    let until = d.h.till.borrow().r_drawn;
    enter();
    // not taken, and the time does not begin again with it
    assert_eq!((asks(), d.h.till.borrow().r_drawn), ((Dialog::ReturnConfirm, true, true), until));
    was_read(&d);
    enter();
    assert_eq!((d.h.till.borrow().dialog, d.h.till.borrow().last_return.as_ref().map(|r| r.amount)), (Dialog::ReturnDone, Some(11_800)));
}

/// The amount changes while the question is open: the Enter that was on its way was meant for the old one.
#[test]
fn an_enter_right_after_the_amount_changed_pays_nothing_out() {
    use crate::returned::Returned;
    use slint::platform::Key as SK;
    let shop = Shop::new("amount");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    h.stop();
    drop(t);
    let d = window(&shop, None, true);
    let enter = || {
        d.ev(SK::Return.into(), true);
        d.ev(SK::Return.into(), false);
    };
    let bill_id = d.h.till.borrow().store.recent_bills(1).remove(0).id;
    let given = |given: i64| {
        {
            let mut t = d.h.till.borrow_mut();
            t.ask_again();
            let others = Some(Elsewhere { checked: true, given, ..Default::default() });
            t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, returned: Some(Returned { bill_id: bill_id.clone(), others, ended: true }), ..Default::default() });
        }
        d.h.after();
    };
    let asks = || {
        let t = d.h.till.borrow();
        (t.dialog, t.r_total(), t.last_return.is_none(), t.r_was(), t.r_early)
    };
    d.key(SK::F9);
    d.key(SK::Return);
    d.h.till.borrow_mut().ask_again();
    d.text("2");
    enter();
    was_read(&d);
    let since = Instant::now();
    given(23_400);
    assert_eq!(asks(), (Dialog::ReturnConfirm, 12_000, true, Some(23_600), false));
    still_reading(&d, since);
    enter();
    assert_eq!(asks(), (Dialog::ReturnConfirm, 12_000, true, Some(23_600), true));
    // another one: it says the amount that was asked first
    given(25_400);
    assert_eq!(asks(), (Dialog::ReturnConfirm, 10_000, true, Some(23_600), false));
    // the same answer again starts nothing anew
    was_read(&d);
    given(25_400);
    assert_eq!(asks(), (Dialog::ReturnConfirm, 10_000, true, Some(23_600), false));
    enter();
    assert_eq!((d.h.till.borrow().dialog, d.h.till.borrow().last_return.as_ref().map(|r| r.amount)), (Dialog::ReturnDone, Some(10_000)));
}

/// The lines "Too fast" and "The amount has changed" come under the buttons, and "Checked with the server"
/// takes the place of "Not checked with the server": a click on the same place hits the pay-out button, in the smallest window too.
#[test]
fn a_line_that_comes_does_not_move_the_button() {
    use crate::returned::Returned;
    use slint::platform::{Key as SK, PointerEventButton, WindowEvent};
    let shop = Shop::new("place");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    h.stop();
    drop(t);
    for (w, high) in [(1280, 720), (1366, 768)] {
        let mut d = window(&shop, None, true);
        d.size(w, high);
        // the rows where the button's colour is drawn, left of its text
        let button = |d: &crate::drive::Driver| {
            let px = crate::fitcheck::pixels(d);
            let amber = |y: &u32| {
                let p = px[(y * d.w + d.w / 2 + 24) as usize];
                i32::from(p.0) - i32::from(p.2) > 120
            };
            let rows: Vec<u32> = (150..d.h_px).filter(amber).collect();
            (*rows.first().expect("the button"), *rows.last().unwrap())
        };
        let click = |d: &crate::drive::Driver, y: u32| {
            let position = slint::LogicalPosition::new((d.w / 2 + 24) as f32, y as f32);
            d.win.dispatch_event(WindowEvent::PointerMoved { position });
            d.win.dispatch_event(WindowEvent::PointerPressed { position, button: PointerEventButton::Left });
            d.win.dispatch_event(WindowEvent::PointerReleased { position, button: PointerEventButton::Left });
        };
        d.key(SK::F9);
        d.key(SK::Return);
        d.h.till.borrow_mut().ask_again();
        d.text("1");
        d.key(SK::Return);
        let at = button(&d);
        assert!((30..=44).contains(&(at.1 - at.0)), "{w}: only the button: {at:?}");
        let answer = |given: i64| {
            {
                let mut t = d.h.till.borrow_mut();
                t.ask_again();
                let bill_id = t.r_bill.as_ref().unwrap().id.clone();
                let others = Some(Elsewhere { checked: true, given, ..Default::default() });
                t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, returned: Some(Returned { bill_id, others, ended: true }), ..Default::default() });
            }
            d.h.after();
            let t = d.h.till.borrow();
            (t.r_not_checked(), t.r_total(), t.r_was())
        };
        // the red line was there; the server says that nothing changed: another line in the same place
        let warned = crate::fitcheck::pixels(&d);
        assert_eq!((d.s().get_r_not_checked(), d.s().get_r_checked()), (true, false), "{w}");
        assert_eq!(answer(0), (false, 11_800, None), "{w}");
        assert!(crate::fitcheck::pixels(&d) != warned, "{w}: the red line is gone");
        assert_eq!((d.s().get_r_not_checked(), d.s().get_r_checked()), (false, true), "{w}");
        assert_eq!(button(&d), at, "{w}: checked");
        // then, that a part was paid out already
        let since = Instant::now();
        assert_eq!(answer(29_500), (false, 5_900, Some(11_800)), "{w}");
        still_reading(&d, since);
        assert_eq!(button(&d), at, "{w}: the amount has changed");
        click(&d, at.0 + 4);
        assert!(d.s().get_r_early(), "{w}");
        assert_eq!(button(&d), at, "{w}: too fast");
        was_read(&d);
        if w == 1280 {
            d.key(SK::Escape);
            continue;
        }
        click(&d, at.0 + 4);
        assert_eq!(d.h.till.borrow().dialog, Dialog::ReturnDone, "{w}: the same place pays out");
    }
}

/// An answer that is none: a login that may not read the lines gets a list without any. And a network part that
/// did not start says nothing of a shop, but the till's data does.
#[test]
fn a_bill_that_is_not_known_is_not_called_checked() {
    let shop = Shop::new("unknown");
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    let says = |t: &mut Till| {
        open(t);
        answered(t, &h);
        let says = t.r_not_checked();
        press(t, Key::Esc);
        press(t, Key::Esc);
        says
    };
    assert!(!says(&mut t));
    let hide = |table: Option<&str>| shop.m.with(|s| s.hidden = table.into_iter().map(String::from).collect());
    for table in ["sales", "sale_items"] {
        hide(Some(table));
        assert!(says(&mut t), "{table}");
    }
    hide(None);
    elsewhere(&shop, &bill, "other-till-1", "1");
    assert!(!says(&mut t));
    hide(Some("sales_return_items"));
    assert!(says(&mut t), "money without goods");
    hide(None);
    // of two returns the goods of one are there
    elsewhere(&shop, &bill, "other-till-2", "1");
    shop.m.with(|s| s.table_mut("sales_return_items").retain(|l| l["return_id"] != "other-till-2"));
    assert!(says(&mut t), "the goods of one of two");
    h.stop();
    t.set_net(NetView { phase: Phase::Failed, error: "x".into(), ..Default::default() });
    open(&mut t);
    assert!(t.r_not_checked(), "the network part did not start");
}

/// A server that does not give the bill itself, or does not have it yet: the rest of the answer counts.
#[test]
fn a_bill_that_is_not_read_is_returned_as_before() {
    let shop = Shop::new("nohead");
    let h = shop.online();
    let mut t = shop.till();
    sold(&shop, &mut t, &h, 1);
    let bill = t.last_saved.clone().unwrap().id;
    elsewhere(&shop, &bill, "other-till-1", "2");
    for gone in [false, true] {
        shop.m.with(|s| if gone { s.broken = None; s.table_mut("sales").clear() } else { s.broken = Some("sales") });
        open(&mut t);
        answered(&mut t, &h);
        assert_eq!((t.r_left(), t.msg.0), (vec![MILLI], Msg::None), "gone {gone}");
        press(&mut t, Key::Esc);
        press(&mut t, Key::Esc);
    }
    h.stop();
}

/// Two bills from the runs against the server's real functions (seeds 9001 and 77003, with 20270253 and 20270295):
/// one product at two prices, and a return on the web first. The figures are those the server booked. The third
/// has one price on two lines with another between, and an old return at a price that is not on the bill: the
/// server takes it off both lines of the first price before the one between.
#[test]
fn goods_that_came_back_on_the_web_are_taken_off_the_line_with_their_price() {
    // (product, quantity, price, GST rate); (line, quantity, price, GST rate) on the web and what it gave;
    // then what this till takes back (quantities as typed) and pays
    type Lines = &'static [(usize, i64, i64, u32)];
    type Parts = &'static [(&'static [&'static str], i64)];
    let cases: [(&str, i64, i64, Lines, &'static [(usize, &str, &str, &str)], (&str, i64), &'static [i64], Parts, i64); 3] = [
        (
            "EXCLUSIVE",
            89_152,
            188_339,
            &[(1, 3_000, 28_300, 25), (2, 2_000, 14_400, 0), (1, 2_981, 33_129, 500), (3, 5_000, 11_000, 1800)],
            &[(1, "1.399", "283", "0.25"), (3, "4.812", "110", "18"), (1, "2.925", "331.29", "5"), (2, "1.401", "144", "0")],
            ("1493.81", 149_381),
            &[1_399, 1_401, 2_925, 4_812],
            &[(&["1.601", "0.04", "0.056", ""], 31_964), (&["", "0.559", "", "0.188"], 6_994)],
            188_339,
        ),
        (
            "NONE",
            9,
            187,
            &[(1, 1_487, 132, 1200), (1, 1_761, 0, 0)],
            &[(1, "0.855", "1.32", "12"), (1, "1.495", "0", "0")],
            ("1.08", 108),
            &[855, 1_495],
            &[(&["0.441", ""], 56), (&["0.191", "0.266"], 23)],
            187,
        ),
        (
            "INCLUSIVE",
            0,
            123_005,
            &[(1, 1_970, 31_497, 500), (1, 2_664, 11_058, 500), (1, 1_000, 31_497, 500)],
            &[(1, "4.963", "286.47", "5")],
            ("1018.70", 101_870),
            &[1_970, 1_993, 1_000],
            &[(&["", "0.671", ""], 7_420)],
            109_290,
        ),
    ];
    for (way, discount, total, lines, web, (gave, given), before, parts, all) in cases {
        let shop = Shop::with(&format!("two-prices-{way}"), |s| {
            s.bill_gst_way = true;
            s.tax_mode = way.into();
            for i in 1..=3 {
                s.add_product(&format!("w{i}"), &format!("Weighed {i}"), "10.00", "0", None, "kg", "100");
            }
        });
        let h = shop.online_without_the_copy();
        let mut t = shop.till();
        let line = |t: &Till, (n, qty, rate, tax_bp): (usize, i64, i64, u32)| {
            let p = t.store.search_products(&format!("Weighed {n}"), 1).0.remove(0);
            crate::bill::Line { product_id: p.id, name: p.name, code: p.code, qty, loose: true, rate, tax_bp, cost: 0 }
        };
        let b = crate::bill::Bill { lines: lines.iter().map(|l| line(&t, *l)).collect(), discount, customer_id: None, mode: crate::bill::TaxMode::parse(way) };
        assert_eq!(b.totals().total, total, "{way}");
        let at = t.clock.now();
        let bill = t.store.save_bill(at, b, vec![(Method::Cash, total)], 0).unwrap().id;
        h.wake();
        assert_eq!(shop.booked(), (1, 0), "{way}");
        turn(&mut t, &h);
        shop.m.with(|s| {
            s.table_mut("sales_returns").push(json!({"id": "web-1", "tenant_id": crate::mock::TENANT, "sale_id": bill, "total_amount": gave, "deleted_at": null}));
            for (i, (n, q, rate, tax)) in web.iter().enumerate() {
                s.table_mut("sales_return_items").push(json!({"id": format!("web-1-{i}"), "tenant_id": crate::mock::TENANT, "return_id": "web-1", "product_id": format!("w{n}"), "quantity": q, "rate": rate, "tax_rate": tax, "deleted_at": null}));
            }
        });
        let mut paid = given;
        for (n, (typed, pays)) in parts.iter().enumerate() {
            open(&mut t);
            answered(&mut t, &h);
            if n == 0 {
                assert_eq!(t.r_before, before, "{way}");
            }
            t.r_qty = typed.iter().map(|q| q.to_string()).collect();
            assert_eq!((t.r_over(), t.r_total()), (None, *pays), "{way} part {n}");
            press(&mut t, Key::Enter);
            press(&mut t, Key::Enter);
            assert_eq!((t.dialog, t.last_return.as_ref().map(|r| r.amount)), (Dialog::ReturnDone, Some(*pays)), "{way} part {n}");
            press(&mut t, Key::Enter);
            paid += pays;
        }
        assert_eq!(paid, all, "{way}: what the customer got back in all");
        h.stop();
    }
}

/// Where a returned line goes: price within half a paisa and the same GST rate, else from the top as before.
#[test]
fn a_returned_line_goes_to_its_price_or_from_the_top() {
    let shop = Shop::with("which-line", |s| s.add_product("w1", "Weighed 1", "10.00", "0", None, "kg", "100"));
    let h = shop.online_without_the_copy();
    let mut t = shop.till();
    let p = t.store.search_products("Weighed 1", 1).0.remove(0);
    let line = |rate, tax_bp| crate::bill::Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: 2 * MILLI, loose: true, rate, tax_bp, cost: 0 };
    let mut before = |lines: Vec<crate::bill::Line>, back: &[(i64, i64, i64)]| {
        let b = crate::bill::Bill { lines, discount: 0, customer_id: None, mode: crate::bill::TaxMode::Exclusive };
        let (at, total) = (t.clock.now(), b.totals().total);
        let bill = t.store.save_bill(at, b, vec![(Method::Cash, total)], 0).unwrap().id;
        let back: Vec<_> = back.iter().map(|(q, rate, tax_bp)| crate::store::Back { product: "w1".into(), qty: q * MILLI, rate: *rate, tax_bp: *tax_bp }).collect();
        t.store.returned_with(&bill, &back).iter().map(|q| q / MILLI).collect::<Vec<_>>()
    };
    let two = || vec![line(1_000, 500), line(1_200, 500)];
    assert_eq!(before(two(), &[(1, 12_000_000, 500)]), [0, 1]);
    assert_eq!(before(two(), &[(1, 12_005_000, 500)]), [0, 1], "half a paisa");
    assert_eq!(before(two(), &[(1, 11_000_000, 500)]), [1, 0], "no such price");
    assert_eq!(before(two(), &[(1, 12_000_000, 1800)]), [1, 0], "no such GST rate");
    assert_eq!(before(two(), &[(1, 0, 0)]), [1, 0], "no price there");
    assert_eq!(before(two(), &[(3, 12_000_000, 500)]), [1, 2], "more than that line had");
    assert_eq!(before(two(), &[(1, 9_000_000, 500), (2, 10_000_000, 500)]), [2, 1], "a known price first");
    assert_eq!(before(two(), &[(9, 12_000_000, 500)]), [2, 2], "never more than was sold");
    assert_eq!(before(vec![line(1_000, 500), line(1_000, 1800)], &[(1, 10_000_000, 1800)]), [0, 1], "two GST rates");
    // one price on two lines: from the top, as before
    assert_eq!(before(vec![line(1_000, 500), line(1_000, 500)], &[(1, 10_000_000, 500)]), [1, 0]);
    assert_eq!(before(vec![line(1_000, 500), line(1_000, 500)], &[(3, 10_000_000, 500)]), [2, 1]);
    // one price on two lines with another between: the server counts those two as one, in the first one's place
    let aba = || vec![line(1_000, 500), line(1_200, 500), line(1_000, 500)];
    assert_eq!(before(aba(), &[(3, 9_000_000, 500)]), [2, 0, 1], "no such price");
    assert_eq!(before(aba(), &[(5, 9_000_000, 500)]), [2, 1, 2]);
    assert_eq!(before(aba(), &[(1, 12_000_000, 500), (4, 9_000_000, 500)]), [2, 1, 2], "a known price first");
    assert_eq!(before(aba(), &[(5, 10_000_000, 500)]), [2, 1, 2], "more than was sold at that price");
    assert_eq!(before(vec![line(1_000, 500), line(1_200, 500), line(1_000, 1800)], &[(3, 9_000_000, 500)]), [2, 1, 0], "another GST rate is not one with it");
    // prices a paisa apart, returned half a paisa between them: both lines of the first price, then the next
    let near = || vec![line(1_000, 500), line(1_001, 500), line(1_000, 500)];
    assert_eq!(before(near(), &[(3, 10_005_000, 500)]), [2, 0, 1]);
    // the lower price is placed first, whichever row comes first: only the higher one also fits 10.01
    let four = vec![line(500, 500), line(1_000, 500), line(1_000, 500), line(1_001, 500)];
    assert_eq!(before(four, &[(2, 10_005_000, 500), (4, 9_995_000, 500)]), [0, 2, 2, 2]);
    h.stop();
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

/// The web edited the walk-in bill to less money received. The till does not hear of that yet and pays 118.00; the
/// server books no more than was paid.
#[test]
fn a_return_on_a_bill_with_less_money_received_is_booked_with_that() {
    for (paid, status, booked, cut) in [("60.00", "PARTIAL", 6_000, 1), ("0", "UNPAID", 0, 1), ("354.00", "PAID", 11_800, 0)] {
        let shop = Shop::new(&format!("less-{status}"));
        let h = shop.online();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 1);
        let bill = t.last_saved.clone().unwrap().id;
        shop.m.with(|s| {
            let row = s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap();
            (row["paidAmount"], row["paymentStatus"]) = (json!(paid), json!(status));
        });
        open(&mut t);
        answered(&mut t, &h);
        press(&mut t, Key::Char("1".into()));
        press(&mut t, Key::Enter);
        press(&mut t, Key::Enter);
        let id = t.last_return.clone().expect("a return").id;
        h.wake();
        assert_eq!(shop.booked(), (1, 0), "{status}");
        shop.m.with(|s| assert_eq!((s.refunds[&id], s.refund_cuts.len(), s.refusals.len()), (booked, cut, 0), "{status}: {:?}", s.refund_cuts));
        h.stop();
    }
}

/// Never refused for the money has one exception: the bill got a customer on the web who owes, the till did not hear
/// of it and paid cash. With 20270291 that return is refused whole, and the drawer is short of it.
#[test]
fn cash_paid_to_a_customer_who_owes_is_refused_whole() {
    for (owes, refused) in [(0, false), (35_400, true)] {
        let shop = Shop::new(&format!("owes-{owes}"));
        let h = shop.online();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 1);
        let bill = t.last_saved.clone().unwrap().id;
        shop.m.with(|s| {
            s.table_mut("sales").iter_mut().find(|r| r["id"] == bill.as_str()).unwrap()["shopId"] = json!("client-1");
            s.pays_back = Some([("client-1".to_string(), owes)].into());
            s.broken = Some("sales");
        });
        open(&mut t);
        answered(&mut t, &h);
        press(&mut t, Key::Char("3".into()));
        press(&mut t, Key::Enter);
        press(&mut t, Key::Enter);
        let paid = t.last_return.clone().expect("a return");
        assert_eq!((t.dialog, paid.amount), (Dialog::ReturnDone, 35_400), "{owes}");
        h.wake();
        shop.booked();
        shop.m.with(|s| {
            let said: Vec<_> = s.refusals.iter().map(|r| (r.1.as_str(), r.2.as_str())).collect();
            assert_eq!(said, if refused { vec![(paid.id.as_str(), "REFUND_OVER_CREDIT")] } else { vec![] }, "{owes}");
            assert_eq!(s.sales[&bill].returned.values().sum::<i64>(), if refused { 0 } else { 3 * MILLI }, "{owes}: the goods");
            assert_eq!(s.refunds.get(&paid.id).copied(), (!refused).then_some(35_400), "{owes}");
        });
        h.stop();
    }
}

/// The till has paid when the server answers, so its return is booked and not refused for the money: with
/// what the bill has left when that is less, down to nothing. The goods are back either way.
#[test]
fn a_return_worth_more_than_the_bill_has_left_is_booked_with_the_rest() {
    // given back on the web before, what the server books of the 354.00, and whether the owner is told of a cut
    for (web, booked, cut) in [("0.60", 35_340, false), ("1.00", 35_300, false), ("1.01", 35_299, true), ("300.00", 5_400, true), ("354.00", 0, true)] {
        let shop = Shop::new(&format!("cut-{web}"));
        let h = shop.online();
        let mut t = shop.till();
        sold(&shop, &mut t, &h, 1);
        let bill = t.last_saved.clone().unwrap().id;
        shop.m.with(|s| {
            s.table_mut("sales_returns").push(json!({"id": "web-1", "tenant_id": crate::mock::TENANT, "sale_id": bill, "total_amount": web, "deleted_at": null}));
            // the till does not hear of it
            s.broken = Some("sales_returns");
        });
        open(&mut t);
        answered(&mut t, &h);
        press(&mut t, Key::Char("3".into()));
        press(&mut t, Key::Enter);
        press(&mut t, Key::Enter);
        let paid = t.last_return.clone().expect("a return");
        assert_eq!((t.dialog, paid.amount), (Dialog::ReturnDone, 35_400), "{web}");
        let drawer = t.expected_cash();
        h.wake();
        // `booked`: nothing waits and nothing was refused
        assert_eq!(shop.booked(), (1, 0), "{web}");
        shop.m.with(|s| {
            assert_eq!((s.refunds[&paid.id], s.refunds.len(), s.refusals.len()), (booked, 1, 0), "{web}");
            assert_eq!((s.refund_differs.len(), s.refund_cuts.len()), (1, cut as usize), "{web}: {:?} {:?}", s.refund_differs, s.refund_cuts);
            assert_eq!(s.sales[&bill].returned.values().sum::<i64>(), 3 * MILLI, "{web}: the goods");
        });
        // under "Sent today" the entry says so from over a rupee; the drawer stays without the cash that left it
        press(&mut t, Key::Enter);
        t.centre_tab(bookledger_store::sending::SendTab::Sent);
        let rows = t.centre().unwrap_or_else(|e| panic!("{web}: {e:?}")).rows;
        let row = rows.iter().find(|r| r.number == paid.number).expect("the return");
        assert_eq!((row.booked, row.amount, row.credit), (cut.then_some(booked), Some(35_400), false), "{web}");
        assert!(!cut || rows[0].seq == row.seq, "{web}: it stands first");
        assert_eq!(t.expected_cash(), drawer, "{web}");
        h.stop();
    }
}

/// The buttons of the question are inside the smallest window, however many items come back and however long the
/// names are, with every line under them too; and the question still says all of the items, units and the amount.
#[test]
fn the_buttons_of_the_question_are_always_in_the_window() {
    use slint::platform::Key as SK;
    let whos = [
        ("short", "Anil Stores".to_string()),
        ("long", "Sree Padmanabha Traders and Wholesale Provision Merchants, Chalai Bazaar, Thiruvananthapuram East Fort Branch".to_string()),
        ("malayalam", "ശ്രീ പത്മനാഭ ട്രേഡേഴ്സ് ആൻഡ് ഹോൾസെയിൽ പ്രൊവിഷൻ മർച്ചന്റ്സ് തിരുവനന്തപുരം ചാല കമ്പോളം കിഴക്കേക്കോട്ട".to_string()),
        ("no space", "ZzqxSreePadmanabhaTradersWholesaleProvisionMerchantsThiruvananthapuramChalaiBazaarEastFort".to_string()),
        // typed or copied into the web app with Enter in it: names of the customer and of the items
        ("line breaks", "Anil\nStores\r\nChalai\n\n\nBazaar\u{2028}East\nFort".to_string()),
    ];
    let mut wrong = Vec::new();
    for (who, name) in &whos {
        for n in [1, 10, 40, 50, 120] {
            let item = |i: usize| if *who == "malayalam" { format!("കുത്തരി മട്ട അരി പ്രത്യേക കുടുംബ പാക്കറ്റ് {i}") } else if *who == "line breaks" { format!("Tea\n\n{i}\r\n250 g\n") } else { format!("Extra item number {i} family pack") };
            let d = crate::drive::sold_many(name, n, &item);
            for online in [false, true] {
                let since = Instant::now();
                crate::drive::ask_all_back(&d, online);
                let case = format!("{who}, {n} items, {}", if online { "online" } else { "offline" });
                assert_eq!(d.h.till.borrow().dialog, Dialog::ReturnConfirm, "{case}");
                assert!(d.s().get_r_not_checked(), "{case}: the long warning is there");
                if online {
                    let mut t = d.h.till.borrow_mut();
                    let bill_id = t.r_bill.as_ref().unwrap().id.clone();
                    let others = Some(Elsewhere { checked: true, ..Default::default() });
                    t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, returned: Some(crate::returned::Returned { bill_id, others, ended: true }), ..Default::default() });
                    drop(t);
                    d.h.after();
                    assert!(d.s().get_r_checked(), "{case}");
                }
                assert_eq!((d.s().get_r_items(), d.s().get_r_units().to_string()), (n as i32, (2 * n).to_string()), "{case}");
                // too fast: one more line under the buttons
                still_reading(&d, since);
                d.s().invoke_press("Enter".into());
                assert!(d.s().get_r_early(), "{case}");
                let px = crate::fitcheck::pixels(&d);
                let at = |x: u32, y: u32| px[(y * d.w + x) as usize];
                // the button's colour, left of its text; the card's white in the margin under all lines
                let amber = |y: &u32| {
                    let p = at(d.w / 2 + 24, *y);
                    i32::from(p.0) - i32::from(p.2) > 120
                };
                let rows: Vec<u32> = (150..d.h_px).filter(amber).collect();
                let card = (0..d.h_px).filter(|y| at(d.w / 2, *y) == (255, 255, 255)).last().unwrap_or(0);
                match (rows.first(), rows.last()) {
                    (Some(a), Some(b)) if (30..=44).contains(&(b - a)) && card <= d.h_px - 10 => {}
                    (a, b) => wrong.push(format!("{case}: the button is at {a:?} to {b:?}, the card ends at {card}")),
                }
                // nothing is drawn over the card's right edge: 8 px inside it there is only the card, above its round corner
                let edge = d.w / 2 + 270 - 8;
                if let Some(y) = (150..card - 24).find(|y| at(edge, *y) != (255, 255, 255)) {
                    wrong.push(format!("{case}: something is drawn on the card's right edge at {y}"));
                }
                d.key(SK::Escape);
                d.key(SK::Escape);
                d.key(SK::Escape);
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}
