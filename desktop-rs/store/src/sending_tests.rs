use super::*;
use crate::bill::{Bill, Line, TaxMode, MILLI};
use crate::store::{Cashier, MemoryStore, Method, Role, Shift, TillStore};

fn at(hour: u32) -> Stamp {
    Stamp::civil(2026, 12, 24, hour, 5, 330)
}

fn sell(s: &mut SqlStore, hour: u32, customer: Option<u32>) -> crate::store::SavedBill {
    let p = s.search_products("sugar 1", 1).0.remove(0);
    let l = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
    let b = Bill { lines: vec![l], discount: 0, customer_id: customer, mode: TaxMode::Inclusive };
    s.save_bill(at(hour), b, vec![(Method::Cash, 4_600)], 0).unwrap()
}

fn state(s: &SqlStore, what: &str, to: &str, done: i64) {
    let n = s.conn().execute("UPDATE outbox SET state = ?2, code = 'BILL_NO_TAKEN', last_error = 'taken', done_unix = ?3 WHERE op_id = ?1", params![what, to, done]).unwrap();
    assert_eq!(n, 1);
}

fn shop() -> SqlStore {
    let mut s = MemoryStore::sample();
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(9), opening_cash: 0, count_skipped: false }).unwrap();
    s
}

fn midnight() -> i64 {
    Stamp::civil(2026, 12, 24, 0, 0, 330).unix
}

fn list(s: &SqlStore, tab: SendTab) -> Vec<SendRow> {
    s.send_list(tab, midnight(), 330, 100).unwrap()
}

#[test]
fn what_waits_is_shown_in_the_order_it_is_sent() {
    let mut s = shop();
    let a = sell(&mut s, 10, None);
    let c = s.add_customer("Rahim Tea Shop", "9800000000", "", at(10)).unwrap();
    let b = sell(&mut s, 11, Some(c.id));
    let r = s.save_return(at(12), &b.id, &[MILLI], Method::Credit).unwrap();
    s.void_bill(&a.id, &Cashier { id: 1, name: "x".into(), role: Role::Owner }, "wrong", at(12)).unwrap();
    let rows = list(&s, SendTab::Waiting);
    let kinds: Vec<_> = rows.iter().map(|r| (r.kind, r.number.as_str(), r.customer.as_str(), r.amount)).collect();
    assert_eq!(
        kinds,
        [
            (SendKind::ShiftOpen, "", "", None),
            (SendKind::Bill, a.number.as_str(), "", Some(a.totals.total)),
            (SendKind::Customer, "", "Rahim Tea Shop", None),
            (SendKind::Bill, b.number.as_str(), "Rahim Tea Shop", Some(b.totals.total)),
            (SendKind::Return, r.number.as_str(), "Rahim Tea Shop", Some(r.amount)),
            (SendKind::Void, a.number.as_str(), "", Some(a.totals.total)),
        ]
    );
    assert_eq!((rows[4].of_bill.as_str(), rows[1].made), (b.number.as_str(), at(10)));
    let me = s.cashiers()[0].name.clone();
    assert!(rows.iter().all(|r| r.by == if r.kind == SendKind::Customer { "" } else { me.as_str() }), "{rows:?}");
    let f = s.send_figures(midnight()).unwrap();
    assert_eq!((f.waiting, f.refused, f.sent, f.last_sent_unix, f.last_read_unix), (6, 0, 0, None, None));
    assert_eq!(s.send_list(SendTab::Waiting, midnight(), 330, 2).unwrap().len(), 2);
}

#[test]
fn a_refused_one_says_what_waits_for_it() {
    let mut s = shop();
    let c = s.add_customer("Rahim Tea Shop", "9800000000", "", at(10)).unwrap();
    let a = sell(&mut s, 10, None);
    let b = sell(&mut s, 11, Some(c.id));
    s.save_return(at(12), &a.id, &[MILLI], Method::Cash).unwrap();
    s.save_return(at(12), &b.id, &[MILLI], Method::Credit).unwrap();
    let uid = s.conn().query_row("SELECT op_id FROM outbox WHERE kind = 'customer'", [], |r| r.get::<_, String>(0)).unwrap();
    state(&s, &a.id, "refused", 1);
    state(&s, &uid, "refused", 1);
    let refused = list(&s, SendTab::Refused);
    let seen: Vec<_> = refused.iter().map(|r| (r.kind, r.holds, r.held, r.code.as_str(), r.message.as_str())).collect();
    // the customer holds back the bill and its return
    assert_eq!(seen, [(SendKind::Customer, 2, false, "BILL_NO_TAKEN", "taken"), (SendKind::Bill, 1, false, "BILL_NO_TAKEN", "taken")]);
    let held: Vec<_> = list(&s, SendTab::Waiting).iter().map(|r| (r.kind, r.held)).collect();
    assert_eq!(held, [(SendKind::ShiftOpen, false), (SendKind::Bill, true), (SendKind::Return, true), (SendKind::Return, true)]);
}

#[test]
fn sent_today_begins_at_the_shops_midnight() {
    let mut s = shop();
    let (a, b, c) = (sell(&mut s, 10, None), sell(&mut s, 11, None), sell(&mut s, 12, None));
    state(&s, &a.id, "sent", midnight() - 1);
    state(&s, &b.id, "sent", midnight());
    state(&s, &c.id, "sent", midnight() + 60);
    let rows: Vec<_> = list(&s, SendTab::Sent).into_iter().map(|r| r.number).collect();
    assert_eq!(rows, [c.number, b.number], "the newest first");
    let f = s.send_figures(midnight()).unwrap();
    assert_eq!((f.sent, f.last_sent_unix), (2, Some(midnight() + 60)));
}

/// The server has the return and booked `total` of it, `done` is when it said so.
fn answered(s: &SqlStore, id: &str, answer: &str, done: i64) {
    let n = s.conn().execute("UPDATE outbox SET state = 'sent', result = ?2, done_unix = ?3 WHERE op_id = ?1", params![id, answer, done]).unwrap();
    assert_eq!(n, 1);
}

#[test]
fn a_return_booked_with_less_says_so_from_over_a_rupee() {
    // 46.00 is given each time
    for (answer, booked) in [
        (r#"{"ok":true,"total_amount":46.00}"#, None),
        (r#"{"ok":true,"total_amount":45.00}"#, None),
        (r#"{"ok":true,"total_amount":44.99}"#, Some(4_499)),
        (r#"{"ok":true,"total_amount":"16.05"}"#, Some(1_605)),
        (r#"{"ok":true,"duplicate":true,"total_amount":0}"#, Some(0)),
        (r#"{"ok":true,"total_amount":50}"#, None),
        // nothing is known of the figure, so nothing is said
        (r#"{"ok":true}"#, None),
        (r#"{"ok":true,"total_amount":null}"#, None),
        ("null", None),
        ("", None),
        ("cut off {", None),
        // no number: not booked with 0.00
        (r#"{"ok":true,"total_amount":-5}"#, None),
        (r#"{"ok":true,"total_amount":-0.01}"#, None),
        (r#"{"ok":true,"total_amount":"-5"}"#, None),
        (r#"{"ok":true,"total_amount":""}"#, None),
        (r#"{"ok":true,"total_amount":" "}"#, None),
        (r#"{"ok":true,"total_amount":"none"}"#, None),
        (r#"{"ok":true,"total_amount":"1.2.3"}"#, None),
        (r#"{"ok":true,"total_amount":"16 or so"}"#, None),
        (r#"{"ok":true,"total_amount":{}}"#, None),
        (r#"{"ok":true,"total_amount":[]}"#, None),
        (r#"{"ok":true,"total_amount":false}"#, None),
        ("[]", None),
    ] {
        let mut s = shop();
        let b = sell(&mut s, 10, None);
        let r = s.save_return(at(11), &b.id, &[MILLI], Method::Cash).unwrap();
        assert_eq!(r.amount, 4_600);
        answered(&s, &r.id, answer, at(11).unix);
        let rows = list(&s, SendTab::Sent);
        assert_eq!((rows.len(), rows[0].booked, rows[0].credit, rows[0].amount), (1, booked, false, Some(4_600)), "{answer}");
    }
}

#[test]
fn a_return_booked_with_less_stays_in_sight_for_five_days() {
    let mut s = shop();
    let c = s.add_customer("Rahim Tea Shop", "9800000000", "", at(10)).unwrap();
    let (a, b, d) = (sell(&mut s, 10, None), sell(&mut s, 10, Some(c.id)), sell(&mut s, 11, None));
    let cash = s.save_return(at(11), &a.id, &[MILLI], Method::Cash).unwrap();
    let credit = s.save_return(at(11), &b.id, &[MILLI], Method::Credit).unwrap();
    let whole = s.save_return(at(11), &d.id, &[MILLI], Method::Cash).unwrap();
    let less = r#"{"ok":true,"total_amount":16}"#;
    answered(&s, &cash.id, less, at(11).unix);
    answered(&s, &credit.id, less, at(12).unix);
    answered(&s, &whole.id, r#"{"ok":true,"total_amount":46}"#, at(12).unix);
    for (n, id) in [&a.id, &b.id, &d.id].into_iter().enumerate() {
        state(&s, id, "sent", at(13).unix + n as i64);
    }
    let shown = |s: &SqlStore, midnight: i64, limit: usize| s.send_list(SendTab::Sent, midnight, 330, limit).unwrap().into_iter().map(|r| (r.number, r.booked, r.credit)).collect::<Vec<_>>();
    let first = [(credit.number.clone(), Some(1_600), true), (cash.number.clone(), Some(1_600), false)];
    // before all that went after them, also when the list is full
    let all = shown(&s, midnight(), 100);
    assert_eq!(all[..2], first);
    assert_eq!(all[2..].iter().map(|r| (r.0.clone(), r.1)).collect::<Vec<_>>(), [(d.number.clone(), None), (b.number.clone(), None), (a.number.clone(), None), (whole.number.clone(), None)]);
    assert_eq!(shown(&s, midnight(), 2), first);
    assert_eq!(shown(&s, midnight(), 1), first[..1]);
    assert_eq!(s.send_figures(midnight()).unwrap().sent, 6);
    // the shift closes and the day ends: the rest of today leaves the list, these two stay five days
    s.close_shift(s.expected_cash(), "", at(22)).unwrap();
    for day in 1..5 {
        let then = midnight() + day * 86_400;
        assert_eq!((shown(&s, then, 100), s.send_figures(then).unwrap().sent), (first.to_vec(), 2), "{day}");
    }
    let after = midnight() + 5 * 86_400;
    assert_eq!((shown(&s, after, 100), s.send_figures(after).unwrap().sent), (vec![], 0));
}

#[test]
fn a_list_that_cannot_be_read_is_no_empty_list() {
    let s = shop();
    s.conn().execute_batch("ALTER TABLE outbox RENAME TO gone").unwrap();
    assert!(s.send_figures(midnight()).is_err());
    assert!(s.send_list(SendTab::Waiting, midnight(), 330, 9).is_err());
}
