//! The shop goes on while its copy is read. A table that says it is all here must be as the server
//! had it at one moment: half of a transfer adds up to money that was never there.

use super::*;
use crate::mock::{Faults, State};
use crate::shop::Arrival;
use crate::synccheck::{all_columns, here, on_server, Columns, Rows};
use std::collections::{BTreeMap, HashSet};
use std::sync::{Arc, Mutex};

const CASH: &str = "account_transactions";

/// The cash book's total as a screen would get it: only if it says that it is complete.
fn total(t: &Shop) -> Option<i64> {
    let sql = "SELECT COALESCE(SUM(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0) FROM shop_account_transactions";
    shop::look(&t.s, |l| l.rows(sql, [], |r| r.get::<_, i64>(0))).unwrap().complete().ok().map(|c| c.value[0] / 1_000_000)
}

fn entry(id: &str, direction: &str, amount: i64) -> Value {
    json!({"id": id, "direction": direction, "amount": amount, "account_id": "A", "tenant_id": TENANT})
}

/// 60 lines of 10: 600.
fn cash_shop(name: &str) -> Shop {
    let t = shop(name);
    t.fill(6);
    t.m.with(|s| s.table_mut(CASH).clear());
    for i in 0..60 {
        t.put(CASH, entry(&format!("c{i:04}"), "IN", 10));
    }
    t
}

fn until_half_read(t: &mut Shop) {
    for _ in 0..500 {
        t.slice().unwrap();
        let m = shop::mark(&t.s, CASH).unwrap();
        if m.whole == Whole::Reading && m.cursor.is_some_and(|c| c.1.as_str() > "c0020") {
            return;
        }
    }
    panic!("never half read");
}

/// To the end of the round and one more. Every total that was given on the way.
fn totals_to_the_end(t: &mut Shop) -> Vec<i64> {
    let mut seen = Vec::new();
    for _ in 0..2 {
        loop {
            let more = t.slice().unwrap() == Slice::More;
            seen.extend(total(t));
            if !more {
                break;
            }
        }
        assert!(matches!(t.arrival(CASH), Arrival::Here { .. }), "{:?}", t.arrival(CASH));
        t.clock(30);
    }
    t.same();
    seen.dedup();
    seen
}

fn restored(t: &Shop, when: &str) {
    t.m.with(|s| s.restored_at = Some(when.into()));
}

/// 500 from one account to another, at one moment, when the first of its two lines would be behind
/// the place where the read is.
#[test]
fn a_transfer_during_a_whole_read_is_there_with_both_its_lines_or_not_at_all() {
    for (name, refresh, restart, gap) in [("first", false, false, 0), ("refresh", true, false, 0), ("line-down", true, false, 3 * 3600), ("restart", true, true, 0), ("restart-later", true, true, 120)] {
        let mut t = cash_shop(&format!("transfer-{name}"));
        if refresh {
            t.round();
            assert_eq!(total(&t), Some(600));
            t.clock(3600);
            restored(&t, "r1");
        }
        until_half_read(&mut t);
        if gap > 0 && !restart {
            t.m.with(|s| s.faults = Faults { drop_before: 100, ..Faults::none() });
            assert!(t.slice().is_err());
            t.m.with(|s| s.faults = Faults::none());
        }
        t.put(CASH, entry("c0005-out", "OUT", 500));
        t.put(CASH, entry("z-in", "IN", 500));
        if restart {
            t.copy = ShopCopy::default();
        }
        t.clock(gap);
        assert_eq!(totals_to_the_end(&mut t), [600], "{name}");
    }
}

#[test]
fn a_second_restore_during_the_refresh_after_the_first() {
    let mut t = cash_shop("second-restore");
    t.round();
    t.clock(3600);
    restored(&t, "r1");
    until_half_read(&mut t);
    // a day with other amounts, and nothing in the rows tells that they were put back
    t.m.with(|s| {
        s.restored_at = Some("r2".into());
        s.table_mut(CASH).iter_mut().for_each(|r| r["amount"] = json!(1));
    });
    assert_eq!(totals_to_the_end(&mut t), [60]);
}

/// A restore while only changes are read, between the page and the last question.
#[test]
fn a_restore_during_a_read_of_changes() {
    let mut t = cash_shop("restore-changes");
    t.round();
    t.clock(3600);
    t.round();
    t.put(CASH, entry("new", "IN", 40));
    let mut asked = false;
    t.m.with(|s| {
        s.before = Some(Box::new(move |s, path| {
            // the deletions are asked for after the page
            if path.ends_with("/sync_deletions") && !asked {
                asked = true;
                s.restored_at = Some("r1".into());
                s.table_mut(CASH).truncate(10);
            }
        }))
    });
    assert_eq!(totals_to_the_end(&mut t), [600, 100]);
}

/// What the server does when a refund to a customer is edited (20270187): the line of cash is deleted
/// and written anew, in one step. Here after the cash book was read in this round.
#[test]
fn a_line_of_cash_that_is_written_anew_after_the_cash_book_was_read() {
    let mut t = cash_shop("anew");
    t.round();
    t.clock(3600);
    t.round();
    t.bill("S0001", 2, 5);
    let mut read = false;
    t.m.with(|s| {
        s.before = Some(Box::new(move |s, path| {
            // bills are read after the cash book
            if path.ends_with("/sales") && !read {
                read = true;
                s.delete_row(CASH, "c0010");
                s.upsert(CASH, entry("c0010-new", "IN", 10));
            }
        }))
    });
    assert_eq!(totals_to_the_end(&mut t), [600]);
}

/// The line drops right after a round has found a deleted row: the table is as it was, or as it is.
#[test]
fn a_line_that_drops_at_any_request_leaves_no_half_of_a_change() {
    for after in 0..40 {
        let mut t = cash_shop(&format!("drop-{after}"));
        t.round();
        t.clock(3600);
        t.round();
        t.m.with(|s| {
            s.delete_row(CASH, "c0010");
            s.upsert(CASH, entry("c0010-new", "IN", 10));
        });
        let mut left = after;
        t.m.with(|s| {
            s.before = Some(Box::new(move |s, _| {
                left -= 1;
                if left < 0 {
                    s.faults = Faults { drop_before: 100, ..Faults::none() };
                }
            }))
        });
        let over = loop {
            match t.slice() {
                Ok(Slice::More) => assert_eq!(total(&t), Some(600)),
                Ok(_) => break true,
                Err(_) => break false,
            }
        };
        assert_eq!(total(&t), Some(600), "after {after} requests");
        t.m.with(|s| (s.before, s.faults) = (None, Faults::none()));
        assert_eq!(totals_to_the_end(&mut t), [600]);
        if over {
            assert!(after > 5);
            return;
        }
    }
    panic!("the round never got through");
}

/// A bill and its lines are read with two requests, and the bill is edited between them.
#[test]
fn a_bill_that_is_edited_between_it_and_its_lines() {
    for refresh in [false, true] {
        let mut t = shop(&format!("bill-lines-{refresh}"));
        t.fill(6);
        t.round();
        t.clock(3600);
        t.round();
        let before = t.ids("sale_items").iter().filter(|i| i.starts_with("S0002")).count() as i64;
        t.bill("S0002", 1, 2);
        if refresh {
            restored(&t, "r1");
        }
        let mut version = 3;
        t.m.with(|s| {
            s.before = Some(Box::new(move |s, path| {
                if path.ends_with("/sale_items") && version < 6 {
                    s.put_bill("S0002", version as usize, version);
                    version += 1;
                }
            }))
        });
        loop {
            let more = t.slice().unwrap() == Slice::More;
            let bill = |l: &shop::Look| l.rows("SELECT s.totalAmount / 1000000, (SELECT COUNT(*) FROM shop_sale_items i WHERE i.sale_id = s.id) FROM shop_sales s WHERE s.id = 'S0002'", [], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)));
            if let Ok(c) = shop::look(&t.s, bill).unwrap().complete() {
                // version 2 has one line, the later ones as many as their number
                assert!([(1, before), (2, 1), (3, 3), (4, 4), (5, 5)].contains(&c.value[0]), "{:?}", c.value);
            }
            if !more {
                break;
            }
        }
        t.same();
    }
}

/// Nothing is read again yet, all rows are the old ones; still no table may be called complete.
#[test]
fn after_a_restore_all_tables_say_so_at_once() {
    let mut t = shop("at-once");
    t.fill(10);
    t.round();
    restored(&t, "r1");
    t.m.with(|s| s.before = Some(Box::new(|s, path| {
        if !path.contains("phone_sync_probe") {
            s.faults = Faults { drop_before: 100, ..Faults::none() };
        }
    })));
    // the round begins, and the first table is all that is read
    while t.slice().is_ok() {}
    for (n, (name, state)) in shop::arrivals(&t.s).unwrap().into_iter().enumerate() {
        assert!(n == 0 || matches!(state, Arrival::Refreshing { .. }), "{name}: {state:?}");
    }
}

struct Dice(u64);

impl Dice {
    fn roll(&mut self, n: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 20) % n
    }
}

/// The server, and all that each of its tables ever was.
struct World {
    dice: Dice,
    cols: Columns,
    past: Vec<HashSet<Rows>>,
    n: u64,
    restores: bool,
    rights: bool,
    last: String,
    changes: u64,
}

impl World {
    fn remember(&mut self, s: &mut State) {
        for (i, x) in TABLES.iter().enumerate() {
            self.past[i].insert(on_server(s, x, &self.cols));
        }
    }

    /// Something that the shop's other PCs and phones do, each in one step.
    fn change(&mut self, s: &mut State) {
        self.n += 1;
        self.changes += 1;
        let n = self.n;
        let mut x = &TABLES[self.dice.roll(TABLES.len() as u64) as usize];
        if n % 3 == 0 {
            x = shop::table(["account_transactions", "client_payments", "sales_returns"][n as usize / 3 % 3]).unwrap();
        }
        let id = format!("{}-{:04}", x.name, self.dice.roll(20));
        let row = |id: &str| {
            let mut r = json!({"id": id, "notes": n, "new_one": "x", "tenant_id": TENANT});
            if let Some(d) = x.day {
                r[d] = json!("2026-12-02");
            }
            r
        };
        self.last = match self.dice.roll(12) {
            0 | 1 => {
                s.put_bill(&format!("S{:04}", self.dice.roll(20)), self.dice.roll(5) as usize, n + 2);
                "a bill".into()
            }
            // one that is there; many of the tables have no deletions
            2..=4 if x.deletions && x.name != "business_profile" && !s.table_mut(x.name).is_empty() => {
                let rows = s.table_mut(x.name);
                let id = rows[self.dice.roll(rows.len() as u64) as usize]["id"].as_str().unwrap().to_string();
                s.delete_row(x.name, &id);
                // half of the time under the same id
                let new = if n % 2 == 0 { id } else { format!("{}-r{n}", x.name) };
                s.upsert(x.name, row(&new));
                format!("{} written anew", x.name)
            }
            5 => {
                s.clock_offset += 1 + self.dice.roll(4000) as i64;
                "time".into()
            }
            6 if self.restores && self.dice.roll(4) == 0 => {
                s.restored_at = Some(format!("restore {n}"));
                for x in TABLES {
                    let rows = s.table_mut(x.name);
                    rows.truncate((rows.len() - rows.len() / 4).max(4));
                }
                "a restore".into()
            }
            7 if self.rights && !x.probed => {
                if !s.hidden.remove(x.name) {
                    s.hidden.insert(x.name.into());
                }
                format!("the right to {}", x.name)
            }
            _ if x.name == "sales" || x.name == "business_profile" => return,
            _ => {
                s.upsert(x.name, row(&id));
                format!("a row of {}", x.name)
            }
        };
        self.remember(s);
    }
}

/// Changes at any time, also between two requests of one step, lost answers and new starts. After
/// every step each table that says it is here is compared with all that the server's ever was.
fn always_of_one_moment(rights: bool, restores: bool, seed: u64) {
    let runs = std::env::var("TILL_COPY_RUNS").ok().and_then(|n| n.parse().ok()).unwrap_or(4u64);
    let mut wrong: BTreeMap<&str, (u64, String)> = BTreeMap::new();
    let (mut checks, mut changes, mut not_here) = (0u64, 0u64, 0u64);
    for run in 0..runs {
        let mut t = shop(&format!("moment-{rights}-{restores}-{run}"));
        t.page = 3 + run as usize % 5;
        t.fill(15);
        let mut dice = Dice(0xA5A5_79B9_7F4A_7C15u64.wrapping_mul(run + seed));
        let world = World { dice: Dice(dice.0 ^ 0x1234_5678), cols: all_columns(&t.s), past: vec![HashSet::new(); TABLES.len()], n: 0, restores, rights, last: String::new(), changes: 0 };
        let world = Arc::new(Mutex::new(world));
        let others = world.clone();
        t.m.with(|s| {
            s.row_limit = if run % 4 == 3 { 5 } else { 0 };
            others.lock().unwrap().remember(s);
            s.before = Some(Box::new(move |s, _| {
                let mut w = others.lock().unwrap();
                if w.dice.roll(6) == 0 {
                    w.change(s);
                }
                s.faults.drop_before = if w.dice.roll(12) == 0 { 100 } else { 0 };
            }));
        });
        for step in 0..500 {
            if dice.roll(3) == 0 {
                t.m.with(|s| world.lock().unwrap().change(s));
            }
            if step == 150 {
                // a later version of the till with one more column
                t.m.with(|s| s.table_mut("suppliers").iter_mut().for_each(|r| r["new_one"] = json!("x")));
                t.s.conn().execute_batch("ALTER TABLE shop_suppliers ADD COLUMN new_one TEXT").unwrap();
                t.copy = ShopCopy::default();
                let mut w = world.lock().unwrap();
                w.cols = all_columns(&t.s);
                w.past[TABLES.iter().position(|x| x.name == "suppliers").unwrap()].clear();
                t.m.with(|s| w.remember(s));
            }
            if let Err(e) = t.slice() {
                assert!(matches!(e, PullError::Transport(_)), "{e:?}");
                t.m.with(|s| s.faults.drop_before = 0);
            }
            if dice.roll(15) == 0 {
                t.copy = ShopCopy::default();
            }
            let w = world.lock().unwrap();
            for (i, x) in TABLES.iter().enumerate() {
                if !matches!(t.arrival(x.name), Arrival::Here { .. }) {
                    not_here += 1;
                    continue;
                }
                checks += 1;
                let rows = here(&t.s, x, &w.cols);
                if rights && !x.probed && rows.is_empty() {
                    continue; // nothing on the server tells an empty table from a forbidden one
                }
                if !w.past[i].contains(&rows) {
                    wrong.entry(x.name).or_insert((0, format!("run {run} step {step} after {}, {} rows", w.last, rows.len()))).0 += 1;
                }
            }
        }
        t.m.with(|s| {
            s.before = None;
            s.faults = Faults::none();
            s.hidden.clear();
        });
        t.copy = ShopCopy::default();
        t.clock(25 * 3600);
        t.round_with_problems();
        t.round();
        t.same();
        assert!(shop::arrivals(&t.s).unwrap().iter().all(|a| matches!(a.1, Arrival::Here { .. })));
        changes += world.lock().unwrap().changes;
    }
    println!("rights {rights}, restores {restores}: {changes} changes, {checks} times Here, {not_here} times not, wrong {wrong:?}");
    assert!(wrong.is_empty(), "{wrong:?}");
    assert!(checks > 1000 * runs, "{checks}");
}

#[test]
fn here_is_always_one_moment_of_the_server() {
    always_of_one_moment(false, false, 3);
}

#[test]
fn here_is_one_moment_also_with_restores_and_rights_that_come_and_go() {
    always_of_one_moment(true, true, 7);
}
