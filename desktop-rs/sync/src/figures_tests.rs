use super::*;
use crate::clock::Stamp;
use crate::shop::{columns, layout, save_mark, save_page, table, Mark, Mixed, TABLES};
use crate::store::{Method, Shift, TillStore};
use serde_json::{json, Value};

const TODAY: Date = (2026, 12, 24);

struct Shop {
    s: SqlStore,
    dir: std::path::PathBuf,
}
impl Drop for Shop {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Shop {
    /// All tables here, and empty.
    fn new(name: &str) -> Shop {
        let dir = std::env::temp_dir().join(format!("till-figures-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let s = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), 0).unwrap();
        let mut t = Shop { s, dir };
        for x in TABLES {
            let m = t.here(x.name, "2026-12-24T10:00:00+00:00");
            save_mark(&mut t.s, x.name, &m).unwrap();
        }
        t
    }

    fn here(&self, name: &str, since: &str) -> Mark {
        Mark { since: Some(since.into()), layout: layout(&self.s, table(name).unwrap()).unwrap(), ..Mark::default() }
    }

    fn full(&self, table: &str, row: Value) -> Value {
        let mut all: serde_json::Map<String, Value> = columns(&self.s, table).unwrap().into_iter().map(|c| (c, Value::Null)).collect();
        for (k, v) in row.as_object().unwrap() {
            assert!(all.insert(k.clone(), v.clone()).is_some(), "{table} has no {k}");
        }
        Value::Object(all)
    }

    fn put(&mut self, name: &str, row: Value, lines: Vec<Value>) {
        let t = table(name).unwrap();
        let row = self.full(name, row);
        let lines: Vec<Value> = lines
            .into_iter()
            .enumerate()
            .map(|(i, mut l)| {
                let of = t.lines.as_ref().unwrap();
                l[of.of] = row["id"].clone();
                l["id"] = json!(format!("{}-{i}", row["id"].as_str().unwrap()));
                l["line_no"] = json!(i + 1);
                self.full(of.name, l)
            })
            .collect();
        let m = self.here(t.name, "2026-12-24T10:00:00+00:00");
        save_page(&mut self.s, t, &[row], &lines, &[], &m).unwrap();
    }

    fn pl(&self) -> Pl {
        match pl(&self.s, (2026, 12, 1), (2026, 12, 31)).unwrap() {
            Figure::Ready { value, .. } => value,
            other => panic!("{other:?}"),
        }
    }

    fn day(&self) -> (Day, Unsent) {
        match day(&self.s, TODAY).unwrap() {
            Figure::Ready { value, unsent, .. } => (value, unsent),
            other => panic!("{other:?}"),
        }
    }
}

/// Worked out by hand.
#[test]
fn profit_and_loss_of_a_month() {
    let mut t = Shop::new("pl");
    t.put("business_profile", json!({"id": "b", "tax_mode": "EXCLUSIVE"}), vec![]);
    // 200 + 100, 30 off: shares 20 and 10; GST 18% of 180 + 5% of 90 = 36.90; total 306.90
    t.put("sales", json!({"id": "a", "date": "2026-12-24", "totalAmount": "306.90", "totalCogs": 150.5, "discount": 30, "gst_after_discount": true}),
        vec![json!({"line_total": 200, "tax_rate": 18}), json!({"line_total": "100", "tax_rate": 5})]);
    // the same without the mark: GST 41, nothing taken off first
    t.put("sales", json!({"id": "b", "date": "2026-12-01T01:00:00Z", "totalAmount": 311, "discount": 30}),
        vec![json!({"line_total": 200, "tax_rate": 18}), json!({"line_total": 100, "tax_rate": 5}), json!({"line_total": 999, "tax_rate": 28, "deleted_at": "x"})]);
    for (id, more) in [("void", json!({"voided_at": "x"})), ("status", json!({"status": "Cancelled"})), ("gone", json!({"deleted_at": "x"})), ("nov", json!({"date": "2026-11-30"})), ("jan", json!({"date": "2027-01-01"}))] {
        let mut row = json!({"id": id, "date": "2026-12-24", "totalAmount": 1000, "totalCogs": 1});
        more.as_object().unwrap().iter().for_each(|(k, v)| row[k] = v.clone());
        t.put("sales", row, vec![]);
    }
    // half of the first line of "a" back: 100 less 10 = 90, GST 16.20
    t.put("sales_returns", json!({"id": "r", "sale_id": "a", "date": "2026-12-31", "total_amount": 106.2}), vec![json!({"line_total": 100, "tax_rate": 18, "discount_share": 10, "quantity": 0.5, "cost_price": 61.01})]);
    t.put("sales_returns", json!({"id": "of-void", "sale_id": "void", "date": "2026-12-31", "total_amount": 50}), vec![]);
    t.put("sales_returns", json!({"id": "of-old", "sale_id": "not here", "date": "2026-12-31", "total_amount": 5}), vec![]);
    t.put("expenses", json!({"id": "e", "date": "2026-12-02", "amount": 40}), vec![]);
    t.put("expenses", json!({"id": "pay", "date": "2026-12-02", "amount": 5000, "exclude_from_pl": true}), vec![]);
    // sales 617.90, GST 77.90; returns 111.20, GST 16.20; cost 150.50 - 30.505
    assert_eq!(t.pl(), Pl { revenue_net: 44_500, output_gst: 6_170, cogs: 12_000, returns_total: 11_120, expenses: 4_000, gross_profit: 32_501, net_profit: 28_501 });
}

#[test]
fn the_dashboards_day() {
    let mut t = Shop::new("day");
    for (id, date, total) in [("in", "2026-12-24", 10), ("night", "2026-12-23T19:00:00Z", 20), ("tomorrow", "2026-12-24T19:00:00Z", 40), ("yesterday", "2026-12-23", 80)] {
        t.put("sales", json!({"id": id, "date": date, "totalAmount": total}), vec![]);
    }
    t.put("expenses", json!({"id": "e", "date": "2026-12-24", "amount": 7}), vec![]);
    t.put("purchases", json!({"id": "p", "date": "2026-12-24", "total_amount": 9}), vec![]);
    t.put("clients", json!({"id": "c", "outstanding_balance": -3.5}), vec![]);
    t.put("clients", json!({"id": "d", "outstanding_balance": 100}), vec![]);
    // low at its places though not in its own figure; low on the shelf; a service; deleted
    for (id, row) in [("a", json!({"stock": 50})), ("b", json!({"stock": 4, "lowStockThreshold": 5})), ("c", json!({"stock": 0, "product_type": "SERVICE"})), ("d", json!({"stock": 0, "deleted_at": "x"}))] {
        let mut row = row;
        row["id"] = json!(id);
        t.put("products", row, vec![]);
    }
    t.put("inventory_balances", json!({"id": "x", "product_id": "a", "quantity": 6}), vec![]);
    t.put("inventory_balances", json!({"id": "y", "product_id": "a", "quantity": 4}), vec![]);
    assert_eq!(t.day(), (Day { sales: 3_000, expenses: 700, purchases: 900, outstanding: 9_650, products: 3, low_stock: 2, low_on_shelf: 1 }, Unsent::default()));
}

#[test]
fn no_figure_from_half_a_table() {
    let mut t = Shop::new("half");
    let (from, to) = ((2026, 12, 1), (2026, 12, 31));
    save_mark(&mut t.s, "sales", &Mark { cursor: Some(("x".into(), "y".into())), ..Mark::default() }).unwrap();
    assert_eq!(pl(&t.s, from, to).unwrap(), Figure::NotYet(vec!["sales"]));
    let here = t.here("sales", "2026-12-24T09:00:00+00:00");
    save_mark(&mut t.s, "sales", &Mark { mixed: Mixed::Reading, ..here.clone() }).unwrap();
    assert_eq!(pl(&t.s, from, to).unwrap(), Figure::NotYet(vec!["sales"]), "being read again");
    save_mark(&mut t.s, "sales", &Mark { denied: true, ..here.clone() }).unwrap();
    assert_eq!(pl(&t.s, from, to).unwrap(), Figure::NotAllowed(vec!["sales"]));
    assert_eq!(day(&t.s, TODAY).unwrap(), Figure::NotAllowed(vec!["sales"]));
    save_mark(&mut t.s, "sales", &here).unwrap();
    assert!(matches!(pl(&t.s, from, to).unwrap(), Figure::Ready { as_of, one_round: false, .. } if as_of.contains("T09")), "the oldest of its tables, and the others are ahead");
    for name in ["sales", "sales_returns", "expenses", "business_profile"] {
        let here = t.here(name, "2026-12-24T11:00:00+00:00");
        save_mark(&mut t.s, name, &here).unwrap();
    }
    assert!(matches!(pl(&t.s, from, to).unwrap(), Figure::Ready { as_of, one_round: true, .. } if as_of.contains("T11")));
    t.s.set_setting(FIRST_DAY, "2025-03-31").unwrap();
    assert_eq!(pl(&t.s, (2025, 3, 1), to).unwrap(), Figure::TooOld { first_day: "2025-03-31".into() });
    assert!(matches!(pl(&t.s, (2025, 4, 1), to).unwrap(), Figure::Ready { .. }));
    // the server's own function fails on this one
    t.put("expenses", json!({"id": "bad", "date": "24/12/2020", "amount": 1}), vec![]);
    assert_eq!(pl(&t.s, from, to).unwrap(), Figure::Unreadable("expenses bad: the date".into()));
}

#[test]
fn what_is_not_sent_is_told_beside_the_figure() {
    let mut t = Shop::new("unsent");
    let at = |day: u32, hour: u32| Stamp::civil(2026, 12, day, hour, 0, 330);
    t.s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(24, 0), opening_cash: 0, count_skipped: false }).unwrap();
    let p = t.s.search_products("sugar 1", 1).0.remove(0);
    let mut sell = |t: &mut Shop, when: Stamp| {
        let b = crate::bill::Bill { lines: vec![crate::synccheck::line(&p, crate::bill::MILLI)], discount: 0, customer_id: None, mode: crate::bill::TaxMode::Inclusive };
        let total = b.totals().total;
        t.s.save_bill(when, b, vec![(Method::Cash, total)], 0).unwrap();
        let id: String = t.s.conn().query_row("SELECT id FROM bills ORDER BY rowid DESC LIMIT 1", [], |r| r.get(0)).unwrap();
        (id, total)
    };
    let (one, total) = sell(&mut t, at(24, 1));
    let (two, _) = sell(&mut t, at(24, 23));
    sell(&mut t, at(25, 0));
    t.s.save_return(at(24, 23), &one, &[crate::bill::MILLI], Method::Cash).unwrap();
    assert_eq!(t.day().1, Unsent { bills: 2, sales: 2 * total, returns: 1, returned: total, ..Unsent::default() });
    // one has come back: it is in the figure, and not beside it too
    t.put("sales", json!({"id": one, "date": "2026-12-24", "totalAmount": total as f64 / 100.0}), vec![]);
    let (day, beside) = t.day();
    assert_eq!((day.sales, beside.bills, beside.sales), (total, 1, total));
    // voided here before the server knows
    t.s.conn().execute("UPDATE bills SET status = 'void' WHERE id IN (?1, ?2)", [&one, &two]).unwrap();
    assert_eq!(t.day().1, Unsent { voids: 1, voided: total, returns: 1, returned: total, ..Unsent::default() });
    t.put("sales", json!({"id": one, "date": "2026-12-24", "totalAmount": total as f64 / 100.0, "voided_at": "x"}), vec![]);
    let (day, beside) = t.day();
    assert_eq!((day.sales, beside.voids), (0, 0));
}

/// A year of a busy shop.
#[test]
fn a_year_is_quick() {
    let _alone = crate::alone();
    let mut t = Shop::new("year");
    let sale = t.full("sales", json!({"date": "2026-12-24", "totalAmount": 236, "totalCogs": 150, "discount": 0}));
    let line = t.full("sale_items", json!({"line_total": 100, "tax_rate": 18}));
    let n = 50_000;
    for k in (0..n).step_by(1000) {
        let docs: Vec<Value> = (k..k + 1000).map(|i| { let mut r = sale.clone(); r["id"] = json!(format!("s{i}")); r["date"] = json!(format!("2026-{:02}-{:02}", 4 + i % 9, 1 + i % 28)); r }).collect();
        let lines: Vec<Value> = (0..4000).map(|i| { let mut l = line.clone(); l["id"] = json!(format!("l{}", k * 4 + i)); l["sale_id"] = docs[i / 4]["id"].clone(); l["line_no"] = json!(i % 4); l }).collect();
        let m = t.here("sales", "2026-12-24T10:00:00+00:00");
        save_page(&mut t.s, table("sales").unwrap(), &docs, &lines, &[], &m).unwrap();
    }
    for (what, from) in [("a year", (2026, 4, 1)), ("a month", (2026, 12, 1))] {
        let began = std::time::Instant::now();
        let Figure::Ready { value, .. } = pl(&t.s, from, (2027, 3, 31)).unwrap() else { panic!() };
        println!("{what} of {n} bills, 4 lines each: {:?}", began.elapsed());
        assert!(value.revenue_net > 0);
    }
    let began = std::time::Instant::now();
    t.day();
    println!("a day: {:?}", began.elapsed());
}
