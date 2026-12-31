//! How long the till takes per item with many bills behind it.
use super::*;
use crate::drive::{sample_clock, start, Driver};
use crate::store::SqlStore;
use slint::platform::Key as SK;
use std::time::{Duration, Instant};

fn sell(s: &mut SqlStore, at: Stamp, qty: i64) {
    let p = s.search_products("sugar 1", 1).0.remove(0);
    let line = Line { product_id: p.id, name: p.name, code: p.code, qty, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: 0 };
    let b = Bill { lines: vec![line], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
    let total = b.totals().total;
    s.save_bill(at, b, vec![(Method::Cash, total)], 0).unwrap();
}

/// `closed` bills in ten closed shifts, then `open` in the one that is open.
fn shop(mut s: SqlStore, closed: usize, open: usize) -> SqlStore {
    let at = Stamp::civil(2026, 12, 12, 8, 30, 330);
    let shift = || crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: at, opening_cash: 0, count_skipped: true };
    if closed > 0 {
        for _ in 0..10 {
            s.open_shift(shift()).unwrap();
            (0..closed / 10).for_each(|i| sell(&mut s, at, 1 + i as i64 % 3 * MILLI + MILLI - 1));
            s.close_shift(0, "", at).unwrap();
        }
    }
    s.open_shift(shift()).unwrap();
    (0..open).for_each(|_| sell(&mut s, at, MILLI));
    s
}

fn signed_in(s: SqlStore) -> Driver {
    let d = start(Box::new(s), sample_clock());
    d.typ("11111");
    d.key(SK::Return);
    assert_eq!(d.h.till.borrow().screen, Screen::Billing);
    d
}

fn middle(n: usize, mut f: impl FnMut()) -> String {
    let mut v: Vec<Duration> = (0..n)
        .map(|_| {
            let t = Instant::now();
            f();
            t.elapsed()
        })
        .collect();
    v.sort();
    format!("{:.2} ms (slowest {:.2})", v[n / 2].as_secs_f64() * 1e3, v[n - 1].as_secs_f64() * 1e3)
}

/// cargo test --release -p bookledger-till --lib how_long_an_item_takes -- --ignored --nocapture
#[test]
#[ignore]
fn how_long_an_item_takes_with_many_bills() {
    for (what, closed, open, sent, file) in [
        ("empty", 0, 0, false, false),
        ("2,000 waiting, in closed shifts", 2_000, 0, false, false),
        ("2,000 waiting, in the open shift", 0, 2_000, false, false),
        ("2,000 sent, in the open shift", 0, 2_000, true, false),
        ("20,000 waiting, in closed shifts", 20_000, 0, false, false),
        ("20,000 sent, in closed shifts", 20_000, 0, true, false),
        ("empty, on the disk", 0, 0, false, true),
        ("20,000 sent in closed shifts and 500 waiting in the open one, on the disk", 20_000, 500, true, true),
    ] {
        let dir = std::env::temp_dir().join(format!("till-many-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let s = if file {
            let mut s = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), sample_clock().now().unix).unwrap();
            s.seed_if_empty(sample_clock().now().unix).unwrap();
            s
        } else {
            crate::store::MemoryStore::sample()
        };
        let s = shop(s, closed, open);
        if sent {
            let keep = if closed > 0 { open } else { 0 };
            s.conn().execute("UPDATE outbox SET state = 'sent', done_unix = created_unix WHERE seq <= (SELECT MAX(seq) FROM outbox) - ?1", [keep as i64]).unwrap();
        }
        let d = signed_in(s);
        println!("== {what}");
        println!("  item (sugar 1, Enter):  {}", middle(41, || d.add("sugar 1")));
        {
            let t = d.h.till.borrow();
            println!("  shift figures:          {}", middle(21, || { std::hint::black_box(t.shift_figures()); }));
            println!("  waiting:                {}", middle(21, || { std::hint::black_box(t.store.waiting()); }));
            println!("  offline view:           {}", middle(21, || { std::hint::black_box(t.offline_view()); }));
            println!("  search products:        {}", middle(21, || { std::hint::black_box(t.store.search_products("sugar 1", 20)); }));
            println!("  close shift summary:    {}", middle(5, || { std::hint::black_box(t.shift_summary()); }));
        }
        drop(d);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
