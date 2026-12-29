//! The figures of the open shift and of the waiting list: what loading every bill gave, at
//! every step of made-up shifts, and read again only when something was written.

use crate::bill::{Bill, Line, TaxMode, MILLI};
use crate::clock::Stamp;
use crate::entries_tests::{folder, open, steps};
use crate::secure::{apply_key, DB_FILE};
use rusqlite::Connection;
use crate::store::{MemoryStore, Method, Shift, ShiftTakings, SqlStore, TillStore, Waiting};

struct Dice(u64);
impl Dice {
    fn to(&mut self, n: i64) -> i64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as i64
    }
}

const SUPERVISOR: &str = "9999";

fn at() -> Stamp {
    Stamp::civil(2026, 12, 12, 9, 2, 330)
}
fn open_shift(s: &mut SqlStore) {
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(), opening_cash: 50_000, count_skipped: false }).unwrap();
}

/// As the till worked them out before: every bill of the shift loaded with its lines and payments.
fn loaded(s: &SqlStore) -> ShiftTakings {
    let bills: Vec<_> = s.shift_bills().into_iter().filter(|b| !b.voided).collect();
    let back = s.shift_returns();
    let mut t = ShiftTakings {
        bills: bills.len(),
        sales: bills.iter().map(|b| b.totals.total).sum(),
        discounts: bills.iter().map(|b| b.totals.discount).sum(),
        returns: back.len(),
        ..Default::default()
    };
    for (m, a) in bills.iter().flat_map(|b| &b.payments) {
        t.by_method[*m as usize] += a;
    }
    for r in &back {
        t.refunds[r.method as usize] += r.amount;
    }
    t
}

fn counted(s: &SqlStore) -> Waiting {
    let n = |sql: &str| s.conn().query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap() as usize;
    let text = |sql: &str| s.conn().query_row(sql, [], |r| r.get::<_, String>(0)).unwrap_or_default();
    Waiting {
        bills: n("SELECT COUNT(*) FROM outbox WHERE kind IN ('sale','return','void') AND state IN ('waiting','unconfirmed')"),
        unconfirmed: n("SELECT COUNT(*) FROM outbox WHERE state = 'unconfirmed'"),
        refused: n("SELECT COUNT(*) FROM outbox WHERE state = 'refused'"),
        problem_number: text(
            "SELECT COALESCE(b.number, r.number, o.ref_id) FROM outbox o LEFT JOIN bills b ON b.id = o.ref_id AND o.kind IN ('sale','void')
               LEFT JOIN returns r ON r.id = o.op_id AND o.kind = 'return' WHERE o.state IN ('refused','unconfirmed') ORDER BY o.state = 'refused' DESC, o.seq LIMIT 1",
        ),
        problem_code: text("SELECT COALESCE(code, '') FROM outbox WHERE state = 'refused' ORDER BY seq LIMIT 1"),
    }
}

fn same(s: &SqlStore, when: &str) {
    for again in ["", ", asked again"] {
        let want = loaded(s);
        assert_eq!(s.shift_figures(), (want.sales, want.bills), "{when}{again}");
        assert_eq!(s.shift_takings(), want, "{when}{again}");
        assert_eq!(s.waiting(), counted(s), "{when}{again}");
    }
}

/// One to five lines, packets and weighed, now and then a discount as large as the goods or
/// larger; paid in one way or in parts.
fn sell(s: &mut SqlStore, d: &mut Dice, mode: TaxMode) {
    let goods = ["sugar 1", "tomato loose", "Sunrise cream biscuit"];
    let lines: Vec<Line> = (0..1 + d.to(5))
        .map(|_| {
            let p = s.search_products(goods[d.to(3) as usize], 1).0.remove(0);
            let qty = if p.loose { 1 + d.to(9_999) } else { (1 + d.to(12)) * MILLI };
            Line { product_id: p.id, name: p.name, code: p.code, qty, loose: p.loose, rate: 1 + d.to(60_000), tax_bp: [0, 25, 500, 1_800, 4_000][d.to(5) as usize], cost: 0 }
        })
        .collect();
    let mut b = Bill { lines, discount: 0, customer_id: (d.to(4) == 0).then_some(1), mode };
    b.discount = match d.to(6) {
        0 => b.totals().total,
        1 => b.totals().total + 7,
        2 | 3 => d.to(5_000),
        _ => 0,
    };
    let total = b.totals().total;
    let credit = b.customer_id.is_some() && d.to(2) == 0;
    let part = d.to(total.max(0) + 1);
    let pays = match d.to(4) {
        0 if total > 0 && part > 0 => vec![(Method::Upi, part), (if credit { Method::Credit } else { Method::Cash }, total - part)],
        1 => vec![(Method::Card, total)],
        2 => vec![(Method::Upi, total)],
        _ => vec![(if credit { Method::Credit } else { Method::Cash }, total)],
    };
    let saved = s.save_bill(at(), b, pays, 0);
    assert!(saved.is_ok() || total <= 0, "{saved:?}");
}

#[test]
fn the_open_shifts_figures_are_those_of_its_bills_at_every_step() {
    for (seed, mode) in [(3, TaxMode::Inclusive), (5, TaxMode::Exclusive), (8, TaxMode::None)] {
        let mut d = Dice(0x9E37_79B9_7F4A_7C15 + seed);
        let mut s = MemoryStore::sample();
        s.set_setting("tax_mode", mode.code()).unwrap();
        let owner = s.supervisor_for_pin(SUPERVISOR).unwrap();
        same(&s, "no shift yet");
        open_shift(&mut s);
        let (mut voids, mut returns, mut shifts, mut discounts) = (0, 0, 0, 0);
        for i in 0..400 {
            let bills = s.shift_bills();
            let what = match d.to(20) {
                0..=2 if !bills.is_empty() => {
                    let b = &bills[d.to(bills.len() as i64) as usize];
                    voids += i32::from(s.void_bill(&b.id, &owner, "wrong", at()).is_ok());
                    "a void"
                }
                3..=7 if !bills.is_empty() => {
                    let b = &bills[d.to(bills.len() as i64) as usize];
                    let qty: Vec<i64> = b.bill.lines.iter().map(|l| if l.loose { d.to(l.qty + 1) } else { d.to(l.qty / MILLI + 1) * MILLI }).collect();
                    let way = if b.bill.customer_id.is_some() { Method::Credit } else { Method::Cash };
                    returns += i32::from(s.save_return(at(), &b.id, &qty, way).is_ok());
                    "a return"
                }
                8 => {
                    s.conn().execute("UPDATE outbox SET state = 'refused', code = 'X1' WHERE seq = (SELECT MIN(seq) FROM outbox WHERE state = 'waiting')", []).unwrap();
                    "a refusal"
                }
                9 => {
                    s.conn().execute("UPDATE outbox SET state = 'sent' WHERE seq IN (SELECT seq FROM outbox WHERE state <> 'sent' ORDER BY seq LIMIT 5)", []).unwrap();
                    "five sent"
                }
                10 if d.to(6) == 0 => {
                    s.close_shift(s.expected_cash(), "", at()).unwrap();
                    same(&s, "no shift");
                    open_shift(&mut s);
                    shifts += 1;
                    "a new shift"
                }
                _ => {
                    sell(&mut s, &mut d, mode);
                    "a sale"
                }
            };
            same(&s, &format!("{mode:?}, step {i}: {what}"));
            discounts += i32::from(s.shift_takings().discounts > 0);
        }
        println!("{mode:?}: {voids} voids, {returns} returns, {shifts} new shifts");
        assert!(voids > 5 && returns > 10 && shifts > 0 && discounts > 100, "{voids} {returns} {shifts} {discounts}");
    }
}

/// The red line over the bill names a bill and, beside it, the Ref of the oldest refused entry: they are the same one,
/// also when an older bill is not confirmed yet.
#[test]
fn the_bill_that_is_named_is_the_refused_one_its_ref_is_of() {
    let f = folder("named-refused");
    std::fs::remove_file(f.0.join("test.key")).unwrap(); // a new till makes its own
    let mut s = open(&f.0);
    s.seed_if_empty(at().unix).unwrap();
    open_shift(&mut s);
    let mut sale = || {
        let p = s.search_products("sugar 1", 1).0.remove(0);
        let bill = Bill { lines: vec![Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost }], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let total = bill.totals().total;
        s.save_bill(at(), bill, vec![(Method::Cash, total)], 0).unwrap().number
    };
    let bills = [sale(), sale(), sale(), sale()];
    let is = |state: &str, n: usize| {
        let done = s.conn().execute("UPDATE outbox SET state = ?1, code = 'X1' WHERE kind = 'sale' AND ref_id = (SELECT id FROM bills WHERE number = ?2)", [state, &bills[n]]).unwrap();
        assert_eq!(done, 1);
    };
    assert_eq!(s.waiting().problem_number, "");
    // the oldest one that is not confirmed, while none is refused
    is("unconfirmed", 1);
    is("unconfirmed", 0);
    assert_eq!(s.waiting().problem_number, bills[0]);
    // refused ones come first, the oldest of them
    is("refused", 3);
    assert_eq!((s.waiting().problem_number, s.refused()[0].number.clone()), (bills[3].clone(), bills[3].clone()));
    is("refused", 2);
    assert_eq!((s.waiting().problem_number, s.refused()[0].number.clone()), (bills[2].clone(), bills[2].clone()));
    same(&s, "an older one not confirmed");
}

/// The server link writes on a connection of its own.
#[test]
fn what_another_connection_writes_is_seen_at_once() {
    let f = folder("kept");
    std::fs::remove_file(f.0.join("test.key")).unwrap(); // a new till makes its own
    let mut s = open(&f.0);
    s.seed_if_empty(at().unix).unwrap();
    open_shift(&mut s);
    let mut d = Dice(77);
    (0..6).for_each(|_| sell(&mut s, &mut d, TaxMode::Inclusive));
    same(&s, "before");
    let had = s.waiting();
    let link = Connection::open(f.0.join(DB_FILE)).unwrap();
    apply_key(&link, std::fs::read_to_string(f.0.join("test.key")).unwrap().trim()).unwrap();
    link.execute("UPDATE outbox SET state = 'sent' WHERE kind = 'sale' AND seq = (SELECT MIN(seq) FROM outbox WHERE kind = 'sale')", []).unwrap();
    assert_eq!(s.waiting().bills, had.bills - 1);
    link.execute("UPDATE outbox SET state = 'refused', code = 'E9' WHERE seq = (SELECT MAX(seq) FROM outbox)", []).unwrap();
    assert_eq!((s.waiting().refused, s.waiting().problem_code), (1, "E9".to_string()));
    same(&s, "after");
}

#[test]
fn nothing_is_read_twice_and_a_reading_that_failed_is_not_kept() {
    let mut s = MemoryStore::sample();
    open_shift(&mut s);
    let mut d = Dice(99);
    (0..600).for_each(|_| sell(&mut s, &mut d, TaxMode::Inclusive));
    let ask = |s: &SqlStore| (s.shift_figures(), s.shift_takings(), s.waiting());
    let first = steps(s.conn(), || { std::hint::black_box(ask(&s)); });
    let second = steps(s.conn(), || { std::hint::black_box(ask(&s)); });
    assert!(first > 20 && second == 0, "{first} hundred steps, then {second}");
    // the figures of a table that cannot be read are 0, as before, and only for as long as that lasts
    let had = ask(&s);
    s.conn().execute_batch("UPDATE settings SET value = value; ALTER TABLE bills RENAME TO away").unwrap();
    assert_eq!(s.shift_figures(), (0, 0));
    s.conn().execute_batch("ALTER TABLE away RENAME TO bills").unwrap();
    assert_eq!(ask(&s), had);
}
