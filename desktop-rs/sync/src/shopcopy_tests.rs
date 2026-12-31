//! The copy against the loopback mock: after any changes, stops and deletions it holds the rows
//! the server holds, column by column.

use super::*;
use crate::auth::{Auth, FileSecret};
use crate::shop::columns_of;
use crate::synccheck::copy_differences;
use crate::mock::{Mock, ANON, EMAIL, PASSWORD, TENANT};
use serde_json::json;
use std::collections::HashMap;
use std::time::Duration;

#[path = "shopcopy_moment_tests.rs"]
mod moment;

struct Shop {
    m: Mock,
    s: SqlStore,
    api: Api,
    token: String,
    rt: tokio::runtime::Runtime,
    copy: ShopCopy,
    page: usize,
    dir: std::path::PathBuf,
    /// These tests keep the disk busy; another one measures how long a bill waits for it.
    _alone: std::sync::MutexGuard<'static, ()>,
}

impl Drop for Shop {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn shop(name: &str) -> Shop {
    let _alone = crate::alone();
    let dir = std::env::temp_dir().join(format!("till-shopcopy-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let s = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), 0).unwrap();
    let m = Mock::start(11);
    // Not this PC's day. What the mock began with is from before.
    m.with(|s| {
        s.set_time(Stamp::civil(2026, 12, 23, 12, 0, 330).unix);
        for x in ["business_profile", "inventory_locations"] {
            s.table_mut(x).iter_mut().for_each(|r| r["updated_at"] = json!("2026-01-01T00:00:00+00:00"));
        }
    });
    let cfg = crate::config::Config::new(&m.url, ANON).unwrap();
    let api = Api::new(&cfg, "dddddddd-0000-4000-8000-000000000001", Duration::from_secs(5)).unwrap();
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let auth = Auth::new(Box::new(FileSecret(dir.join("session.test"))));
    let token = rt.block_on(async {
        auth.sign_in(&api, EMAIL, PASSWORD).await.unwrap();
        auth.token(&api).await.unwrap()
    });
    Shop { m, s, api, token, rt, copy: ShopCopy::default(), page: 7, dir, _alone }
}

impl Shop {
    fn slice(&mut self) -> Result<Slice, PullError> {
        self.rt.block_on(self.copy.slice(&self.api, &self.token, &mut self.s, TENANT, self.page, 330))
    }

    fn round_with_problems(&mut self) -> Vec<String> {
        self.round_with_log().0
    }

    /// The problems for the screen, and the failed tables for the log.
    fn round_with_log(&mut self) -> (Vec<String>, Vec<String>) {
        for _ in 0..20_000 {
            if let Slice::Done { problems, failed } = self.slice().unwrap() {
                return (problems, failed);
            }
        }
        panic!("the round does not end");
    }

    fn arrival(&self, table: &str) -> shop::Arrival {
        shop::arrival(&self.s, shop::table(table).unwrap()).unwrap()
    }

    /// One whole round; the tables that were asked for.
    fn round(&mut self) -> HashMap<String, u64> {
        self.m.with(|s| s.reads.clear());
        for _ in 0..20_000 {
            if let Slice::Done { problems, .. } = self.slice().unwrap() {
                assert_eq!(problems, Vec::<String>::new());
                return self.m.with(|s| s.reads.clone());
            }
        }
        panic!("the round does not end");
    }

    fn put(&self, table: &str, row: Value) {
        let mut row = row;
        row["tenant_id"] = json!(TENANT);
        self.m.with(|s| s.upsert(table, row));
    }

    fn bill(&self, id: &str, n: usize, version: u64) {
        self.m.with(|s| s.put_bill(id, n, version));
    }

    fn clock(&self, secs: i64) {
        self.m.with(|s| s.clock_offset += secs);
    }

    fn ids(&self, table: &str) -> Vec<String> {
        self.s.conn().prepare(&format!("SELECT id FROM shop_{table} ORDER BY id")).unwrap().query_map([], |r| r.get(0)).unwrap().collect::<Result<_, _>>().unwrap()
    }

    fn differences(&self) -> Vec<String> {
        copy_differences(&self.m, &self.s, &Stamp::from_unix(self.m.with(|s| s.time()), 330))
    }

    fn same(&self) {
        assert_eq!(self.differences(), Vec::<String>::new());
    }

    /// Something in every table.
    fn fill(&self, n: usize) {
        self.m.seed_catalogue(n);
        self.m.seed_shop(n);
    }
}

#[test]
fn the_first_round_brings_everything_and_the_next_only_asks_for_changes() {
    let mut t = shop("first");
    t.fill(20);
    assert!(shop::arrivals(&t.s).unwrap().iter().all(|x| x.1 == shop::Arrival::Waiting));
    t.round();
    t.same();
    assert!(shop::arrivals(&t.s).unwrap().iter().all(|x| matches!(x.1, shop::Arrival::Here { .. })));
    // The overlap of two minutes would bring the same rows once more.
    t.clock(300);
    t.round();
    t.clock(300);
    let asked = t.round();
    for x in TABLES.iter().filter(|x| x.probed) {
        assert_eq!(asked.get(x.name), None, "{} did not change", x.name);
    }
    t.put("clients", json!({"id": "clients-0003", "name": "New name", "outstanding_balance": "12.345678"}));
    let asked = t.round();
    assert_eq!(asked.get("clients"), Some(&1));
    assert_eq!(asked.get("products"), None);
    t.same();
}

#[test]
fn many_rows_of_one_moment_are_all_read() {
    let mut t = shop("moment");
    for i in 0..50 {
        t.put("suppliers", json!({"id": format!("s\"{i}, (x)"), "updated_at": "2026-12-01T10:00:00.123456+00:00"}));
    }
    t.round();
    assert_eq!(t.ids("suppliers").len(), 50);
}

#[test]
fn a_row_without_a_time_is_read() {
    let mut t = shop("notime");
    t.fill(9);
    t.m.with(|s| s.table_mut("accounts").iter_mut().for_each(|r| r["updated_at"] = Value::Null));
    t.round();
    assert_eq!(t.ids("accounts").len(), 9);
    t.m.with(|s| s.table_mut("accounts")[4]["name"] = json!("Bank 2"));
    t.round();
    t.same();
}

#[test]
fn the_lines_of_an_edited_bill_are_the_new_ones_only() {
    let mut t = shop("lines");
    t.fill(5);
    t.round();
    t.bill("S0003", 2, 2);
    t.bill("S0002", 0, 2);
    t.round();
    assert_eq!(t.ids("sale_items").iter().filter(|i| i.starts_with("S0003")).cloned().collect::<Vec<_>>(), ["S0003-v2-0", "S0003-v2-1"]);
    t.same();
}

#[test]
fn a_bill_with_more_lines_than_one_answer_gives_is_complete() {
    let mut t = shop("long");
    t.bill("BIG", 2_300, 1);
    t.round();
    assert_eq!(t.ids("sale_items").len(), 2_300);
}

#[test]
fn a_row_deleted_for_good_goes_and_one_written_again_stays() {
    let mut t = shop("deleted");
    t.fill(6);
    t.round();
    t.m.with(|s| {
        s.delete_row("day_book", "day_book-0001");
        s.delete_row("sales_returns", "sales_returns-0002");
        s.delete_row("account_transactions", "account_transactions-0004");
    });
    t.put("account_transactions", json!({"id": "account_transactions-0004", "amount": 5}));
    t.round();
    assert!(t.ids("account_transactions").contains(&"account_transactions-0004".to_string()));
    t.same();
}

#[test]
fn too_many_deletions_to_be_told_are_found_by_a_whole_read() {
    let mut t = shop("more");
    t.fill(12);
    t.round();
    t.m.with(|s| {
        s.most_deletions = 3;
        for i in 0..9 {
            s.delete_row("product_batches", &format!("product_batches-{i:04}"));
        }
    });
    t.round();
    t.round();
    t.same();
}

#[test]
fn a_deletion_without_a_trace_is_found_within_the_day() {
    let mut t = shop("trace");
    t.fill(6);
    t.round();
    t.m.with(|s| {
        for x in ["supplier_payments", "accounts", "price_lists", "expenses"] {
            s.table_mut(x).remove(2);
        }
    });
    t.round();
    assert_eq!(t.differences().len(), 3, "accounts are read whole every time, the others not yet");
    t.clock(25 * 3600);
    t.round();
    t.same();
}

#[test]
fn after_a_restore_and_after_a_long_time_offline_everything_is_read_again() {
    let mut t = shop("restore");
    t.fill(6);
    t.round();
    // A restore: rows of long ago come back as they were, others go, no trace of either.
    t.m.with(|s| {
        s.restored_at = Some("2026-12-23T01:00:00+00:00".into());
        s.table_mut("products").truncate(3);
        s.table_mut("clients")[0]["name"] = json!("As it was");
    });
    t.round();
    t.same();
    // Offline for 20 days: the server has forgotten the deletions.
    t.clock(20 * 86_400);
    t.m.with(|s| s.table_mut("client_payments").truncate(2));
    t.round();
    t.same();
}

#[test]
fn a_login_that_was_switched_off_removes_nothing() {
    let mut t = shop("off");
    t.fill(6);
    t.round();
    let before = t.ids("supplier_payments");
    t.clock(25 * 3600);
    assert_eq!(t.slice().unwrap(), Slice::More); // the round has begun
    t.m.with(|s| s.switched_off = true);
    // on again before anyone asks whether the empty lists were true
    t.slice().unwrap();
    t.m.with(|s| s.switched_off = false);
    t.slice().unwrap();
    t.m.with(|s| s.switched_off = true);
    for _ in 0..200 {
        if matches!(t.slice(), Err(_) | Ok(Slice::Done { .. })) {
            break;
        }
    }
    assert_eq!(t.ids("supplier_payments"), before);
    t.m.with(|s| s.switched_off = false);
    t.copy = ShopCopy::default();
    // the tables whose lists came back empty are named and read once more
    while t.slice().unwrap() == Slice::More {}
    t.round();
    t.same();
}

#[test]
fn a_table_that_cannot_be_read_is_named_and_the_others_are_read() {
    let mut t = shop("bad");
    t.fill(6);
    t.m.with(|s| s.broken = Some("suppliers"));
    let (problems, failed) = t.round_with_log();
    assert_eq!(problems.len(), 1);
    assert_eq!(failed, ["suppliers: HTTP 400 (other)"]);
    assert!(problems[0].starts_with("suppliers: ") && problems[0].contains("HTTP 400"), "{problems:?}");
    assert!(t.arrival("suppliers") == shop::Arrival::Waiting && matches!(t.arrival("sales"), shop::Arrival::Here { .. }));
    t.m.with(|s| s.broken = None);
    t.round();
    t.same();
}

/// The data file on this PC refuses one table: no HTTP status, and still in the log.
#[test]
fn a_table_that_cannot_be_written_here_is_in_the_log() {
    let mut t = shop("nowrite");
    t.fill(6);
    t.s.conn().execute_batch("CREATE TEMP TRIGGER no BEFORE INSERT ON shop_suppliers BEGIN SELECT RAISE(ABORT, 'Kumar'); END").unwrap();
    let (problems, failed) = t.round_with_log();
    assert!(problems.iter().any(|p| p.starts_with("suppliers: ")), "{problems:?}");
    assert_eq!(failed, ["suppliers: an answer that does not fit, or the data file on this PC"]);
}

/// The till was closed in the middle of the first read, and a bill that was read by then edited.
#[test]
fn an_edit_during_a_long_read_is_there_when_it_ends() {
    let mut t = shop("during");
    t.fill(20);
    while t.ids("sales").len() < 10 {
        assert_eq!(t.slice().unwrap(), Slice::More);
    }
    t.copy = ShopCopy::default();
    t.clock(3600);
    t.bill("S0001", 3, 2);
    t.round();
    t.same();
}

/// Two of five answers are lost: a round still ends, it does not begin again each time.
#[test]
fn a_bad_line_costs_the_lost_answers_only() {
    let mut t = shop("line");
    t.fill(20);
    t.m.with(|s| s.faults = crate::mock::Faults { drop_before: 40, ..crate::mock::Faults::none() });
    let (mut lost, mut got) = (0, 0);
    loop {
        match t.slice() {
            Ok(Slice::Done { problems, .. }) => break assert_eq!(problems, Vec::<String>::new()),
            Ok(Slice::More) => got += 1,
            Err(_) => lost += 1,
        }
        assert!(lost + got < 600, "{lost} lost, {got} steps: the round does not end");
    }
    println!("{lost} lost, {got} steps");
    assert!(lost > 10);
    t.same();
}

#[test]
fn only_this_and_the_last_financial_year_are_kept() {
    let mut t = shop("years");
    t.fill(4);
    t.put("sales", json!({"id": "OLD", "date": "2025-03-30"}));
    t.put("sales", json!({"id": "KEPT", "date": "2025-04-01"}));
    t.put("invoices", json!({"id": "NODAY"}));
    t.round();
    assert!(!t.ids("sales").contains(&"OLD".into()) && t.ids("sales").contains(&"KEPT".into()));
    assert!(t.ids("invoices").contains(&"NODAY".into()));
    // a bill moved to an old day
    t.put("sales", json!({"id": "S0001", "date": "2024-05-05"}));
    t.round();
    assert!(!t.ids("sales").contains(&"S0001".into()));
    t.same();
    // 1 April
    t.m.with(|s| s.set_time(Stamp::civil(2027, 4, 1, 9, 0, 330).unix));
    t.round();
    assert!(!t.ids("sales").contains(&"KEPT".into()));
    t.same();
}

/// Changes, deletions, restores and stops (the till is closed: only the file is left) at any
/// place of a round, many times over.
#[test]
fn whatever_happens_between_two_pages_the_copy_ends_the_same() {
    let runs = std::env::var("TILL_COPY_RUNS").ok().and_then(|n| n.parse().ok()).unwrap_or(4u64);
    let (mut stops, mut changes) = (0, 0);
    for run in 0..runs {
        let mut t = shop(&format!("any{run}"));
        t.page = 3 + run as usize % 5;
        // every other time with a server that gives less than it is asked for
        t.m.with(|s| s.row_limit = if run % 2 == 1 { 4 } else { 0 });
        t.fill(15);
        let mut x = 0x9E37_79B9_7F4A_7C15u64.wrapping_mul(run + 1);
        let mut dice = |n: u64| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            (x >> 20) % n
        };
        for step in 0..600u64 {
            t.slice().unwrap();
            if dice(12) == 0 {
                t.copy = ShopCopy::default();
                stops += 1;
            }
            if dice(3) != 0 {
                continue;
            }
            changes += 1;
            let table = &TABLES[dice(TABLES.len() as u64) as usize];
            let id = format!("{}-{:04}", table.name, dice(25));
            match dice(10) {
                0..=3 => t.bill(&format!("S{:04}", dice(25)), dice(5) as usize, step + 2),
                4 if table.deletions && table.name != "business_profile" => t.m.with(|s| s.delete_row(table.name, &id)),
                5 if table.whole_every.is_some() => t.m.with(|s| s.table_mut(table.name).retain(|r| r["id"] != id.as_str())),
                6 => t.clock(1 + dice(400) as i64),
                7 if dice(8) == 0 => t.m.with(|s| {
                    s.restored_at = Some(format!("restore {step}"));
                    s.table_mut("clients").truncate(9);
                }),
                _ if table.name == "sales" || table.name == "business_profile" => {}
                _ => {
                    let mut r = json!({"id": id, "notes": step});
                    if let Some(d) = table.day {
                        r[d] = json!(if dice(9) == 0 { "2020-01-01" } else { "2026-12-02" });
                    }
                    t.put(table.name, r);
                }
            }
        }
        t.copy = ShopCopy::default();
        t.clock(25 * 3600);
        t.round();
        t.round();
        assert_eq!(t.differences(), Vec::<String>::new(), "run {run}");
    }
    println!("{runs} runs: {changes} changes between pages, {stops} stops");
    assert!(stops > 25 * runs && changes > 100 * runs);
}

/// Bills beside the copy at full speed: a real shop's sizes, 1,000 rows and 200 bills with their
/// lines at a time. Prints how long the cashier waits. `TILL_RACE_SECS=60` for a long run.
#[test]
fn bills_go_first_while_the_copy_is_written() {
    use crate::store::{Method, Shift, TillStore};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
    let secs = std::env::var("TILL_RACE_SECS").ok().and_then(|n| n.parse().ok()).unwrap_or(5u64);
    let mut t = shop("race");
    t.s.let_bills_go_first().unwrap();
    let mut till = crate::secure::open_till_store(&t.dir, &crate::synccheck::key_source(&t.dir), 0).unwrap();
    let at = Stamp::civil(2026, 12, 1, 12, 0, 330);
    drop(till.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at, opening_cash: 0, count_skipped: false }).unwrap());
    let p = till.search_products("sugar 1", 1).0;
    let full = |name: &'static str, id: String| {
        let mut r = Value::Object(columns_of(t.s.conn(), name).unwrap().iter().map(|c| (c.0.clone(), match c.1.as_str() { "BOOL_INT" => json!(true), "TEXT" => json!("some text"), "JSON_TEXT" => json!({"a": 1}), _ => json!(12.5) })).collect());
        r["id"] = json!(id);
        r
    };
    let (sales, moves) = (shop::table("sales").unwrap(), shop::table("movement_log").unwrap());
    let pages: Vec<(Vec<Value>, Vec<Value>, Vec<Value>)> = (0..40)
        .map(|k| {
            let docs: Vec<Value> = (0..200).map(|i| full("sales", format!("S{}", k * 200 + i))).collect();
            let lines = (0..1000).map(|i| { let mut l = full("sale_items", format!("L{}", k * 1000 + i)); l["sale_id"] = json!(format!("S{}", k * 200 + i / 5)); l }).collect();
            (docs, lines, (0..1000).map(|i| full("movement_log", format!("M{}", k * 1000 + i))).collect())
        })
        .collect();
    let (stop, written) = (AtomicBool::new(false), AtomicU64::new(0));
    let (mut times, mut refused, mut writes, mut longest) = (Vec::new(), 0, 0u64, Duration::ZERO);
    let s = &mut t.s;
    std::thread::scope(|scope| {
        let w = scope.spawn(|| {
            let (mut n, mut longest) = (0u64, Duration::ZERO);
            'all: loop {
                for (docs, lines, log) in &pages {
                    if stop.load(Relaxed) {
                        break 'all;
                    }
                    let next = Mark { gen: n as i64, ..Mark::default() };
                    for (table, rows, lines) in [(sales, docs, &lines[..]), (moves, log, &[][..])] {
                        let from = std::time::Instant::now();
                        shop::save_page(s, table, rows, lines, &[], &next).unwrap();
                        longest = longest.max(from.elapsed());
                        n += 1;
                        written.store(n, Relaxed);
                    }
                    s.fold_in_when_long();
                }
            }
            (n, longest)
        });
        // and on, on a PC with much else to do, until there was enough of both; a copy that stands still ends it too
        let from = std::time::Instant::now();
        let enough = |bills: usize| written.load(Relaxed) > 4 && bills > 20;
        while from.elapsed() < Duration::from_secs(secs) || (!enough(times.len()) && !w.is_finished() && from.elapsed() < Duration::from_secs(secs + 120)) {
            let b = crate::bill::Bill { lines: vec![crate::synccheck::line(&p[0], crate::bill::MILLI)], discount: 0, customer_id: None, mode: crate::bill::TaxMode::Inclusive };
            let total = b.totals().total;
            let from = std::time::Instant::now();
            refused += till.save_bill(at, b, vec![(Method::Cash, total)], 0).is_err() as u32;
            times.push(from.elapsed());
            std::thread::sleep(Duration::from_millis(times.len() as u64 % 7));
        }
        stop.store(true, Relaxed);
        (writes, longest) = w.join().unwrap();
    });
    times.sort();
    let median = times[times.len() / 2];
    // written past the test's capture, so a run that passes shows how close it was
    let _ = std::io::Write::write_all(&mut std::io::stderr(), format!("{} bills beside {writes} pages: {refused} refused, median {median:?} (limit 500 ms), 99% {:?}, longest {:?}; longest page {longest:?}\n", times.len(), times[times.len() * 99 / 100], times[times.len() - 1]).as_bytes());
    assert_eq!(refused, 0);
    // a stuck disk makes a few bills slow, not half of them
    assert!(median < Duration::from_millis(500), "half of the bills took {median:?} or longer");
    assert!(times[times.len() - 1] < Duration::from_secs(3), "a bill took {:?}", times[times.len() - 1]);
    assert!(writes > 4 && times.len() > 20);
}

/// Billing begins while the old bills still come: what the counter needs is complete first, and a
/// table that is not complete says so, with how far it is, after a new start too.
#[test]
fn what_the_counter_needs_comes_first_and_the_rest_says_how_far_it_is() {
    use shop::Arrival::*;
    let mut t = shop("order");
    t.fill(30);
    let at = |t: &Shop, name: &str| shop::arrivals(&t.s).unwrap().into_iter().find(|a| a.0 == name).unwrap().1;
    assert!(shop::arrivals(&t.s).unwrap().iter().all(|a| a.1 == Waiting));
    while !matches!(at(&t, "sales"), Arriving { rows: 14.., .. }) {
        assert_eq!(t.slice().unwrap(), Slice::More);
    }
    t.copy = ShopCopy::default();
    assert_eq!(at(&t, "sales"), Arriving { rows: 14, of: Some(30) });
    for name in ["business_profile", "users", "products", "clients", "inventory_balances"] {
        assert!(matches!(at(&t, name), Here { .. }), "{name}");
    }
    assert_eq!(at(&t, "invoices"), Waiting);
    t.round();
    assert!(shop::arrivals(&t.s).unwrap().iter().all(|a| matches!(a.1, Here { .. })));
}

/// The disk is full in the middle: said as what it is, nothing lost, and it goes on from there.
#[test]
fn a_full_disk_is_said_and_the_copy_goes_on_when_there_is_room() {
    let mut t = shop("full");
    t.fill(200);
    t.page = 100;
    let pages: i64 = t.s.conn().query_row("PRAGMA page_count", [], |r| r.get(0)).unwrap();
    t.s.conn().pragma_update(None, "max_page_count", pages + 20).unwrap();
    let mut full = 0;
    for _ in 0..200 {
        match t.slice() {
            Err(PullError::DiskFull) => full += 1,
            r => assert!(matches!(r, Ok(Slice::More)), "{r:?}"),
        }
        if full == 3 {
            break;
        }
    }
    assert_eq!(full, 3);
    t.s.conn().pragma_update(None, "max_page_count", 1_000_000).unwrap();
    t.round();
    t.same();
}

/// A PC clock that ran ahead for one round had thrown away the bills, and they stayed away.
#[test]
fn a_copy_that_was_emptied_by_a_wrong_first_day_is_filled_again() {
    let mut t = shop("ahead");
    t.fill(20);
    t.round();
    // past the overlap, in which every row comes once more anyhow
    t.clock(3600);
    t.round();
    t.clock(3600);
    // what such a round left behind
    let ids = t.ids("sales");
    let m = shop::mark(&t.s, "sales").unwrap();
    shop::remove(&mut t.s, shop::table("sales").unwrap(), &ids, &m).unwrap();
    t.s.set_setting(FIRST_DAY, "2028-03-31").unwrap();
    t.round();
    assert_eq!(t.ids("sales").len(), 20);
    t.same();
}

/// The server gives fewer rows than were asked for: that is not the end.
#[test]
fn a_short_answer_is_not_taken_for_the_end() {
    let mut t = shop("short");
    t.fill(20);
    t.bill("BIG", 230, 1);
    t.m.with(|s| s.row_limit = 5);
    for page in [7, 1000] {
        t.page = page;
        t.round();
        t.same();
        // changes too, more of them than one answer has
        for i in 0..13 {
            t.put("clients", json!({"id": format!("clients-{i:04}"), "name": format!("Page {page}")}));
        }
        t.round();
        t.same();
        // and a whole read that finds rows it does not know: the server still has them
        t.clock(25 * 3600);
        t.round();
        t.same();
    }
}

/// One value that cannot be kept leaves out its row, not its table, and it is said every round.
#[test]
fn a_row_that_cannot_be_kept_is_left_out_and_named() {
    let mut t = shop("nan");
    t.fill(20);
    t.m.with(|s| {
        s.table_mut("sales").iter_mut().find(|r| r["id"] == "S0004").unwrap()["totalAmount"] = json!("NaN");
        s.table_mut("sale_items").iter_mut().find(|r| r["id"] == "S0007-v1-1").unwrap()["quantity"] = json!("NaN");
    });
    for _ in 0..3 {
        let (problems, failed) = t.round_with_log();
        // the names and values in it are not for the log
        assert_eq!(failed, Vec::<String>::new());
        assert_eq!(problems.len(), 2, "{problems:?}");
        assert!(problems[0].contains("sales S0004") && problems[0].contains("totalAmount"), "{problems:?}");
        assert!(problems[1].contains("sales S0007") && problems[1].contains("quantity"), "{problems:?}");
        let ids = t.ids("sales");
        assert!(ids.len() == 18 && !ids.contains(&"S0004".into()) && !ids.contains(&"S0007".into()));
        assert!(!t.ids("sale_items").iter().any(|i| i.starts_with("S0007")), "no bill without all its lines");
        t.clock(3600);
    }
    assert!(matches!(t.arrival("sales"), shop::Arrival::Here { left_out: 2, .. }));
    // a whole read keeps saying it, and does not begin again for ever
    t.m.with(|s| s.restored_at = Some("a restore".into()));
    assert_eq!(t.round_with_problems().len(), 2);
    t.m.with(|s| s.reads.clear());
    assert_eq!(t.round_with_problems().len(), 2);
    assert!(t.m.with(|s| s.reads.get("sales").copied().unwrap_or(0)) <= 1);
    // put right on the server, or gone from it
    t.bill("S0004", 2, 2);
    t.m.with(|s| {
        s.restored_at = Some("another".into());
        s.table_mut("sales").retain(|r| r["id"] != "S0007");
        s.table_mut("sale_items").retain(|r| r["sale_id"] != "S0007");
    });
    t.round();
    assert!(matches!(t.arrival("sales"), shop::Arrival::Here { left_out: 0, .. }));
    t.same();
}

/// A login that may not read a table gets no error and no rows.
#[test]
fn a_table_this_login_may_not_read_is_not_an_empty_one() {
    use shop::Arrival::*;
    let mut t = shop("hidden");
    t.fill(20);
    t.m.with(|s| {
        s.table_mut("purchases").clear();
        s.hidden.extend(["sales".to_string(), "expenses".into()]);
        // a shop that only has old ones
        s.table_mut("invoices").iter_mut().for_each(|r| r["date"] = json!("2020-01-01"));
    });
    for _ in 0..3 {
        t.round();
        assert_eq!((t.arrival("sales"), t.arrival("expenses")), (NotAllowed { as_of: None }, NotAllowed { as_of: None }));
        assert!(matches!(t.arrival("purchases"), Here { .. }), "really empty");
        assert!(matches!(t.arrival("invoices"), Here { .. }), "none of these years");
        t.clock(3600);
    }
    // the right is given later: the old bills come too
    t.m.with(|s| s.hidden.clear());
    t.round();
    assert!(matches!(t.arrival("sales"), Here { .. }));
    t.same();
    // and taken away: what is here is not thrown away as deleted, but it is not up to date
    t.clock(25 * 3600);
    t.m.with(|s| s.hidden.extend(["sales".to_string(), "expenses".into()]));
    t.bill("S0001", 1, 5);
    t.round();
    // what is here is still that of the last time
    assert!(matches!((t.arrival("sales"), t.arrival("expenses")), (NotAllowed { as_of: Some(_) }, NotAllowed { as_of: Some(_) })));
    assert_eq!((t.ids("sales").len(), t.ids("expenses").len()), (20, 20));
    t.m.with(|s| s.hidden.clear());
    t.round();
    t.same();
}

/// A right that is taken away in the middle of a whole read, at any of its steps: the answers are
/// empty from then on, and that is not a deletion. `purchases`: the probe counts its rows.
/// `supplier_payments`: nothing does.
#[test]
fn a_right_taken_away_during_a_whole_read_removes_nothing() {
    for table in ["purchases", "supplier_payments"] {
        for first_read in [false, true] {
            for after in 0..40 {
                let mut t = shop(&format!("taken-{table}-{first_read}-{after}"));
                t.fill(30);
                t.put(table, json!({"id": "gone"}));
                if !first_read {
                    t.round();
                    // one row is really gone, so there is something to remove
                    t.m.with(|s| {
                        s.table_mut(table).retain(|r| r["id"] != "gone");
                        s.restored_at = Some("a restore".into());
                    });
                }
                // `after` steps of this table's whole read
                let mut steps = 0;
                let mut over = false;
                while steps < after && !over {
                    let before = shop::mark(&t.s, table).unwrap();
                    over = matches!(t.slice().unwrap(), Slice::Done { .. });
                    steps += (shop::mark(&t.s, table).unwrap() != before) as u32;
                }
                if over {
                    assert!(after > 5, "{table}: the read had only {steps} steps");
                    break;
                }
                let had = t.ids(table).len();
                t.m.with(|s| s.hidden.insert(table.into()));
                // all rows came before
                let done = steps > 0 && shop::mark(&t.s, table).unwrap().whole != Whole::Reading;
                for _ in 0..2 {
                    while t.slice().unwrap() == Slice::More {}
                    let at = format!("{table}, first read {first_read}, after {steps} steps");
                    assert!(t.ids(table).len() >= had.min(30), "{at}: {} rows of {had}", t.ids(table).len());
                    // only a table that nothing tells about, and of which nothing came, looks empty
                    let nothing_tells = table == "supplier_payments" && had == 0;
                    assert!(done || nothing_tells || matches!(t.arrival(table), shop::Arrival::NotAllowed { .. }), "{at}: {:?}", t.arrival(table));
                    t.clock(7 * 3600);
                }
                t.m.with(|s| s.hidden.clear());
                t.round();
                t.same();
            }
        }
    }
}

/// The server gives fewer rows than a page, and others add rows while the first read goes on: the
/// count of its beginning is reached before its end.
#[test]
fn rows_added_during_the_first_read_do_not_end_it() {
    for run in 0..12 {
        let mut t = shop(&format!("added-{run}"));
        t.fill(30);
        // long ago: a read of changes does not bring them
        t.clock(3600);
        t.m.with(|s| s.row_limit = 2 + run % 4);
        let mut n = 0;
        while t.slice().unwrap() == Slice::More {
            for table in ["purchases", "supplier_payments", "clients"] {
                // right behind the place where the read is, so it comes with the next page
                if let Some((_, id)) = shop::mark(&t.s, table).unwrap().cursor.filter(|_| n < 60) {
                    t.put(table, json!({"id": format!("{id}x{n:02}")}));
                    n += 1;
                }
            }
        }
        assert!(n > 10, "{n} rows added");
        t.clock(300);
        t.round();
        t.same();
    }
}

/// Every step of a refresh, with a stop after it: a table that says it is all here is all as it was
/// before, or all as the server has it now. A cash book half of each adds up to nothing true.
#[test]
fn a_table_that_is_half_read_never_says_it_is_here() {
    let rows = |t: &Shop, name: &str| -> Vec<String> {
        let x = shop::table(name).unwrap();
        let mut all = Vec::new();
        for (table, of) in std::iter::once((name, "id")).chain(x.lines.as_ref().map(|l| (l.name, l.of))) {
            let names = shop::columns(&t.s, table).unwrap().iter().map(|c| format!("quote(\"{c}\")")).collect::<Vec<_>>().join("||'|'||");
            all.extend(t.s.conn().prepare(&format!("SELECT {names} FROM shop_{table} ORDER BY {of}, id")).unwrap().query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<String>, _>>().unwrap());
        }
        all
    };
    let everything = |t: &Shop| TABLES.iter().map(|x| (x.name, rows(t, x.name))).collect::<HashMap<_, _>>();
    // what happens on the server
    let restore = |t: &Shop| {
        t.m.with(|s| {
            s.restored_at = Some("2026-12-23T01:00:00+00:00".into());
            for x in TABLES {
                let rows = s.table_mut(x.name);
                rows.truncate(rows.len().div_ceil(3));
            }
        })
    };
    let day = |t: &Shop| {
        // edits of many rows, new ones, and some that are gone
        t.clock(25 * 3600);
        for n in 0..18 {
            t.bill(&format!("S{n:04}"), 2, 7);
        }
        t.m.with(|s| {
            let now = iso(s.time(), 0);
            for x in TABLES {
                for (n, r) in s.table_mut(x.name).iter_mut().enumerate() {
                    if n % 2 == 0 && x.name != "sales" {
                        r["updated_at"] = json!(now);
                        r["deleted_at"] = json!(now);
                    }
                }
            }
        });
        for x in ["account_transactions", "day_book", "client_payments", "inventory_balances"] {
            t.m.with(|s| {
                let id = s.table_mut(x)[3]["id"].as_str().unwrap().to_string();
                s.delete_row(x, &id);
            });
        }
    };
    for (what, change) in [("restore", &restore as &dyn Fn(&Shop)), ("day", &day)] {
        let mut t = shop(&format!("half-{what}"));
        t.fill(30);
        t.round();
        let before = everything(&t);
        change(&t);
        // the same change on another PC, to its end
        let mut steps = Vec::new();
        loop {
            // closed and started again a few times, always further on
            if [1, 3, 10, 30, 60, 100].contains(&steps.len()) {
                t.copy = ShopCopy::default();
            }
            let done = matches!(t.slice().unwrap(), Slice::Done { .. });
            steps.push(TABLES.iter().filter(|x| matches!(t.arrival(x.name), shop::Arrival::Here { .. })).map(|x| (x.name, rows(&t, x.name))).collect::<Vec<_>>());
            if done {
                break;
            }
            assert!(steps.len() < 2000, "no end");
        }
        t.same();
        let after = everything(&t);
        let mut wrong = Vec::new();
        for (n, here) in steps.iter().enumerate() {
            for (name, rows) in here {
                if *rows != before[name] && *rows != after[name] {
                    wrong.push(format!("step {n}: {name} says Here with {} rows; {} before, {} after", rows.len(), before[name].len(), after[name].len()));
                }
            }
        }
        assert!(wrong.is_empty(), "{what}: {} of {} steps:\n{}", wrong.len(), steps.len(), wrong[..wrong.len().min(12)].join("\n"));
        assert_eq!(steps.last().unwrap().len(), TABLES.len());
    }
}

/// The Tester's case: 4,000 lines of cash restored to 400, and the line drops on the way.
#[test]
fn a_restore_that_is_cut_off_says_so_also_after_a_new_start() {
    let mut t = shop("cut-restore");
    t.fill(100);
    t.round();
    t.m.with(|s| {
        s.restored_at = Some("2026-12-23T01:00:00+00:00".into());
        s.table_mut("account_transactions").truncate(20);
    });
    while t.ids("account_transactions").len() > 60 {
        t.slice().unwrap();
    }
    t.copy = ShopCopy::default();
    assert!(matches!(t.arrival("account_transactions"), shop::Arrival::Refreshing { .. }));
    let sum = |t: &Shop| shop::look(&t.s, |l| l.rows("SELECT COALESCE(SUM(amount), 0) FROM shop_account_transactions", [], |r| r.get::<_, i64>(0))).unwrap().complete();
    assert!(matches!(&sum(&t).unwrap_err()[..], [("account_transactions", shop::Arrival::Refreshing { .. })]));
    t.round();
    assert!(sum(&t).unwrap().as_of.is_some());
    t.same();
}

/// A later version of the till keeps one more column: all rows get it, not only those that change.
#[test]
fn a_new_column_is_filled_in_all_rows() {
    let mut t = shop("new-column");
    t.fill(20);
    t.m.with(|s| {
        for table in ["sale_items", "suppliers"] {
            s.table_mut(table).iter_mut().for_each(|r| r["new_one"] = json!("x"));
        }
    });
    t.round();
    t.s.conn().execute_batch("ALTER TABLE shop_sale_items ADD COLUMN new_one TEXT; ALTER TABLE shop_suppliers ADD COLUMN new_one TEXT").unwrap();
    t.copy = ShopCopy::default();
    for name in ["sales", "suppliers"] {
        assert!(matches!(t.arrival(name), shop::Arrival::Refreshing { .. }), "{name}");
    }
    assert!(matches!(t.arrival("clients"), shop::Arrival::Here { .. }), "nothing new there");
    t.round();
    for name in ["sales", "suppliers"] {
        assert!(matches!(t.arrival(name), shop::Arrival::Here { .. }), "{name}");
    }
    t.same();
}

/// The GST way of a bill is kept here before the server has it. Without it nothing is missing or
/// said; when it comes, all bills are read again once, those that did not change too; and when it goes
/// again, the bills still come.
#[test]
fn a_column_the_server_gets_later_is_filled_by_itself() {
    let mut t = shop("awaited");
    t.fill(20);
    let ways = |t: &Shop| -> Vec<Option<String>> { t.s.conn().prepare("SELECT DISTINCT gst_mode FROM shop_sales ORDER BY 1").unwrap().query_map([], |r| r.get(0)).unwrap().collect::<Result<_, _>>().unwrap() };
    t.round();
    t.clock(300);
    t.round();
    t.clock(300);
    assert_eq!((t.round().get("sales"), ways(&t)), (None, vec![None]));
    assert!(matches!(t.arrival("sales"), shop::Arrival::Here { .. }));
    t.same();

    // the migration: no bill gets another `updated_at` from it
    t.m.with(|s| {
        s.bill_gst_way = true;
        s.table_mut("sales").iter_mut().for_each(|r| r["gst_mode"] = json!("INCLUSIVE"));
    });
    assert!(t.round()["sales"] > 1);
    assert_eq!(ways(&t), [Some("INCLUSIVE".into())]);
    assert!(matches!(t.arrival("sales"), shop::Arrival::Here { .. }));
    t.same();
    t.clock(300);
    t.round();
    t.clock(300);
    assert_eq!(t.round().get("sales"), None, "read again once, and asked for once");

    // undone on the server: one round says so, the next goes on without it
    t.m.with(|s| s.bill_gst_way = false);
    t.bill("S0003", 2, 9);
    assert_eq!(t.round_with_problems().len(), 1);
    assert_eq!(t.round_with_problems(), Vec::<String>::new());
    assert!(matches!(t.arrival("sales"), shop::Arrival::Here { .. }));
    t.same();
}

/// Whatever comes back when only that column is asked for: the round goes on without it, everything
/// else is read, and it is asked for again in the next round.
#[test]
fn the_question_for_a_new_column_never_stops_a_round() {
    let mut t = shop("awaited-answers");
    t.fill(20);
    t.round();
    let odd = [
        (500, ""),
        (502, "<html>Bad Gateway</html>"),
        (503, "{}"),
        (408, ""),
        (429, r#"{"message": "too many requests"}"#),
        (401, r#"{"message": "no"}"#),
        (403, r#"{"code": "42501", "message": "permission denied"}"#),
        (0, ""),
        (1, ""),
        (200, ""),
        (200, "<html>sign in</html>"),
        (200, "{}"),
        (200, "null"),
        (200, r#"{"gst_mode": "INCLUSIVE"}"#),
        (200, "[1]"),
        (200, r#"[{"id": "S0001"}]"#),
    ];
    for (i, (code, text)) in odd.iter().enumerate() {
        t.m.with(|s| s.way_answer = Some((*code, text.to_string())));
        t.clock(300);
        t.bill("S0003", 2, 10 + i as u64);
        assert!(t.round().contains_key("sales"), "{code} {text}");
        assert!(matches!(t.arrival("sales"), shop::Arrival::Here { .. }), "{code} {text}");
        assert_eq!(t.m.with(|s| s.way_asked), 2 + i as u64, "asked once a round: {code} {text}");
        assert!(!shop::columns(&t.s, "sales").unwrap().contains(&"gst_mode".to_string()), "{code} {text}");
        t.same();
    }
    t.m.with(|s| {
        s.way_answer = None;
        s.bill_gst_way = true;
        s.table_mut("sales").iter_mut().for_each(|r| r["gst_mode"] = json!("NONE"));
    });
    t.round();
    assert!(shop::columns(&t.s, "sales").unwrap().contains(&"gst_mode".to_string()));
    t.same();
}

/// A server that says yes when only the column is asked for, and gives no rows with it: one round
/// says so, the next reads all bills without it, and then they are not read from the start again
/// every round. A day later the same once more.
#[test]
fn a_column_that_is_there_and_is_not_has_the_bills_read_once_a_day() {
    let mut t = shop("awaited-both");
    t.fill(20);
    t.round();
    t.m.with(|s| s.way_answer = Some((200, r#"[{"gst_mode": "INCLUSIVE"}]"#.into())));
    let mut asked = 1;
    for day in 0..2 {
        t.clock(if day == 0 { 300 } else { 86_400 });
        assert_eq!(t.round_with_problems().len(), 1, "day {day}");
        asked += 1;
        t.clock(300);
        assert!(t.round()["sales"] > 1, "read whole without it, day {day}");
        assert!(matches!(t.arrival("sales"), shop::Arrival::Here { .. }), "day {day}");
        t.same();
        t.clock(300);
        t.round();
        for _ in 0..5 {
            t.clock(300);
            assert_eq!(t.round().get("sales"), None, "nothing changed, day {day}");
        }
        assert_eq!(t.m.with(|s| s.way_asked), asked, "day {day}");
    }
}

/// A right that is lost between two rounds, of a table that nothing counts: said at the next round,
/// and what changed meanwhile comes when the right is back. An empty table too.
#[test]
fn a_right_lost_between_rounds_is_seen_at_the_next() {
    let uncounted: Vec<&str> = TABLES.iter().filter(|t| !t.probed).map(|t| t.name).collect();
    assert!(uncounted.len() == 8 && uncounted.contains(&"movement_log"), "{uncounted:?}");
    let mut t = shop("lost-right");
    t.fill(10);
    t.m.with(|s| s.table_mut("estimates").clear());
    t.round();
    t.clock(600);
    t.round();
    t.m.with(|s| s.hidden.extend(uncounted.iter().map(|x| x.to_string())));
    for table in &uncounted {
        t.put(table, json!({"id": "while-hidden"}));
    }
    for _ in 0..3 {
        t.clock(600);
        t.round();
        for table in uncounted.iter().filter(|x| **x != "estimates") {
            assert!(matches!(t.arrival(table), shop::Arrival::NotAllowed { as_of: Some(_) }), "{table}: {:?}", t.arrival(table));
            assert_eq!(t.ids(table).len(), 10, "{table}");
        }
    }
    t.m.with(|s| s.hidden.clear());
    t.round();
    assert!(shop::arrivals(&t.s).unwrap().iter().all(|x| matches!(x.1, shop::Arrival::Here { .. })));
    t.same();
}
