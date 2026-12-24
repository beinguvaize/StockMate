//! Crash test (`--chaos N`): starts the till's own binary as a child that saves bills,
//! holds and recalls bills, voids and returns, as fast as it can on a real encrypted
//! database file, and kills it at a random moment, N times. After every kill the
//! parent reopens the file and checks:
//!
//! * no half-saved bill (every bill has all its lines and payments),
//! * bill numbers unique and gap-free per series and financial year,
//! * every saved bill has exactly one sale row on the waiting list, in number order,
//! * every bill the child had reported as saved is still there,
//! * every bill and return the child had reported is in `last-bill`, the file outside the
//!   database, and that file is never ahead of the database,
//! * held bills intact (all lines; none that was held and not recalled is missing).
//!
//! The child writes a plain journal line before and after each write ("B" / "C"), so a
//! kill that lands inside a save can be counted. A short pause between the writes of
//! one save (`CHAOS_PAUSE_US`) makes kills inside the transaction common.
//!
//! The database key comes from a key file in the test folder (`KeySource::TestFile`):
//! test-only, the till itself always uses the OS credential store.

use crate::bill::{Bill, Line, TaxMode, MILLI};
use crate::clock::{Clock, SystemClock};
use crate::secure::{open_till_store, KeySource};
use crate::store::{integrity_problems, Method, Shift, SqlStore, TillStore, CHAOS_PAUSE_US};
use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n.max(1)
    }
}

fn key_source(dir: &Path) -> KeySource {
    KeySource::TestFile(dir.join("test.key"))
}

fn open(dir: &Path) -> Result<SqlStore, String> {
    let now = SystemClock { offset_minutes: 330 }.now().unix;
    open_till_store(dir, &key_source(dir), now).map_err(|e| format!("{e:?}"))
}

// ---------------------------------------------------------------------------- child

/// The child: does till work forever until it is killed.
pub fn child(dir: &Path, seed: u64, pause_us: u64) -> i32 {
    CHAOS_PAUSE_US.store(pause_us, std::sync::atomic::Ordering::Relaxed);
    let mut s = match open(dir) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("chaos child: open failed: {e}");
            return 2;
        }
    };
    let clock = SystemClock { offset_minutes: 330 };
    let mut j = std::fs::OpenOptions::new().create(true).append(true).open(dir.join(format!("journal-{seed}.txt"))).expect("journal");
    let mut log = |line: String| {
        // Unbuffered append: survives a killed process (not a power cut, which this
        // test does not claim to model).
        let _ = j.write_all(line.as_bytes());
    };
    if s.shift().is_none() {
        let _ = s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: clock.now(), opening_cash: 100_000, count_skipped: false });
    }
    let products = s.product_count() as u64;
    let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
    loop {
        let op = rng.below(100);
        let now = clock.now();
        if op < 70 {
            // a sale of 1..8 lines
            let mut bill = Bill::default();
            for _ in 0..(1 + rng.below(8)) {
                let Some(p) = s.product(1 + rng.below(products) as u32) else { continue };
                let qty = if p.loose { 250 + rng.below(1750) as i64 } else { (1 + rng.below(4) as i64) * MILLI };
                bill.add(Line { product_id: p.id, name: p.name, code: p.code, qty, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost });
            }
            if rng.below(4) == 0 {
                bill.discount = (rng.below(50) as i64) * 100;
            }
            let total = bill.totals().total;
            let pays = if rng.below(3) == 0 && total > 1 { vec![(Method::Upi, total / 2), (Method::Cash, total - total / 2)] } else { vec![(Method::Cash, total)] };
            log("B sale\n".into());
            match s.save_bill(now, bill, pays, 0) {
                Ok(b) => log(format!("C sale {}\n", b.number)),
                Err(e) => log(format!("E sale {e:?}\n")),
            }
        } else if op < 80 {
            let Some(p) = s.product(1 + rng.below(products) as u32) else { continue };
            let bill = Bill { lines: vec![Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost }], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
            log("B hold\n".into());
            match s.hold(now, bill) {
                Ok(id) => log(format!("C hold {id}\n")),
                Err(e) => log(format!("E hold {e:?}\n")),
            }
        } else if op < 88 {
            let held = s.held();
            if held.is_empty() {
                continue;
            }
            let id = held[rng.below(held.len() as u64) as usize].id;
            log(format!("B take {id}\n"));
            match s.take_held(id) {
                Ok(Some(h)) => {
                    log(format!("C take {id}\n"));
                    let total = h.bill.totals().total;
                    log("B sale\n".into());
                    match s.save_bill(now, h.bill, vec![(Method::Card, total)], 0) {
                        Ok(b) => log(format!("C sale {}\n", b.number)),
                        Err(e) => log(format!("E sale {e:?}\n")),
                    }
                }
                Ok(None) => log(format!("C take-none {id}\n")),
                Err(e) => log(format!("E take {e:?}\n")),
            }
        } else if op < 94 {
            let bills = s.recent_bills(5);
            let Some(b) = bills.iter().find(|b| !b.voided) else { continue };
            let mut qty = vec![0; b.bill.lines.len()];
            let before = s.returned_qty(&b.id);
            if b.bill.lines[0].qty - before[0] <= 0 {
                continue;
            }
            qty[0] = (b.bill.lines[0].qty - before[0]).min(if b.bill.lines[0].loose { 100 } else { MILLI });
            log("B return\n".into());
            match s.save_return(now, &b.id, &qty, Method::Cash) {
                Ok(r) => log(format!("C return {}\n", r.number)),
                Err(e) => log(format!("E return {e:?}\n")),
            }
        } else {
            let bills = s.recent_bills(3);
            let Some(b) = bills.iter().find(|b| !b.voided && s.returned_qty(&b.id).iter().all(|q| *q == 0)) else { continue };
            let sup = s.supervisor_for_pin("9999").expect("sample supervisor");
            log("B void\n".into());
            match s.void_bill(&b.id, &sup, "chaos test", now) {
                Ok(()) => log(format!("C void {}\n", b.number)),
                Err(e) => log(format!("E void {e:?}\n")),
            }
        }
    }
}

// ---------------------------------------------------------------------------- parent

#[derive(Default, Debug)]
pub struct Report {
    pub iterations: usize,
    pub kills_in_a_write: usize,
    /// kills inside a save where the bill turned out fully saved / not saved at all
    pub save_kills_committed: usize,
    pub save_kills_rolled_back: usize,
    pub bills: i64,
    pub voids: i64,
    pub returns: i64,
    pub held: i64,
    pub write_errors: usize,
    /// kills after a bill was saved and before its number was in `last-bill`
    pub kills_before_last_bill: usize,
    pub problems: Vec<String>,
}

fn count(s: &SqlStore, sql: &str) -> i64 {
    s.conn().query_row(sql, [], |r| r.get(0)).unwrap_or(-1)
}

/// Runs `n` kill cycles in `dir` (wiped first). Returns the report.
pub fn run(n: usize, dir: &Path, pause_us: u64, quiet: bool) -> Report {
    let _ = std::fs::remove_dir_all(dir);
    std::fs::create_dir_all(dir).expect("chaos dir");
    let exe = std::env::current_exe().expect("own exe");
    let mut rep = Report::default();
    match open(dir) {
        Ok(_) => {}
        Err(e) => {
            rep.problems.push(format!("first open: {e}"));
            return rep;
        }
    }
    let mut rng = Rng(0x5EED_1234_ABCD_EF01);
    let mut saved_numbers: HashSet<String> = HashSet::new();
    let mut held_alive: HashSet<u64> = HashSet::new();
    let mut prev_bills = 0i64;
    let t0 = Instant::now();
    for i in 0..n {
        let seed = i as u64 + 1;
        let mut child = match std::process::Command::new(&exe)
            .arg("--chaos-child")
            .arg(dir)
            .arg(seed.to_string())
            .arg(pause_us.to_string())
            .stdout(std::process::Stdio::null())
            .spawn()
        {
            Ok(c) => c,
            Err(e) => {
                rep.problems.push(format!("spawn: {e}"));
                return rep;
            }
        };
        // a random moment: every 4th from before the database is open, the others from the
        // first write on, however long this PC takes to get there
        let journal = dir.join(format!("journal-{seed}.txt"));
        let t = Instant::now();
        while i % 4 != 3 && t.elapsed().as_secs() < 10 && !std::fs::metadata(&journal).is_ok_and(|m| m.len() > 0) {
            std::thread::sleep(Duration::from_millis(1));
        }
        std::thread::sleep(Duration::from_micros(2_000 + rng.below(60_000)));
        let _ = child.kill(); // SIGKILL / TerminateProcess: no clean-up runs
        let _ = child.wait();
        rep.iterations += 1;

        // what the child said it did
        let text = std::fs::read_to_string(dir.join(format!("journal-{seed}.txt"))).unwrap_or_default();
        let lines: Vec<&str> = text.lines().collect();
        let mut sale_c = 0i64;
        for l in &lines {
            let mut w = l.split_whitespace();
            match (w.next(), w.next(), w.next()) {
                (Some("C"), Some("sale"), Some(num)) => {
                    sale_c += 1;
                    saved_numbers.insert(num.to_string());
                }
                (Some("C"), Some("hold"), Some(id)) => {
                    held_alive.insert(id.parse().unwrap_or(0));
                }
                (Some("C"), Some("take"), Some(id)) => {
                    held_alive.remove(&id.parse().unwrap_or(0));
                }
                (Some("E"), _, _) => rep.write_errors += 1,
                _ => {}
            }
        }
        let last = lines.last().copied().unwrap_or("");
        let in_write = last.starts_with("B ");
        if in_write {
            rep.kills_in_a_write += 1;
        }

        // before the reopen, which would bring the file up to date
        let printed = bookledger_store::lastbill::read(dir).map(|p| p.numbers).unwrap_or_default();
        for l in &lines {
            let mut w = l.split_whitespace();
            let (Some("C"), Some("sale" | "return"), Some(num)) = (w.next(), w.next(), w.next()) else { continue };
            // C1/26-27/42 or C1/26-27/R7
            let f: Vec<&str> = num.split('/').collect();
            let (series, n) = f[2].strip_prefix('R').map_or((f[0].to_string(), f[2]), |n| (format!("{}R", f[0]), n));
            let has = printed.get(&(series, f[1].to_string())).copied().unwrap_or(0);
            if !n.parse::<i64>().is_ok_and(|n| n <= has) {
                rep.problems.push(format!("iteration {i}: {num} was reported and last-bill ends at {has}"));
            }
        }

        // reopen, as a restarted till would, and check everything
        let s = match open(dir) {
            Ok(s) => s,
            Err(e) => {
                rep.problems.push(format!("iteration {i}: reopen failed: {e}"));
                break;
            }
        };
        for p in integrity_problems(s.conn()) {
            rep.problems.push(format!("iteration {i}: {p}"));
        }
        let ahead: i64 = printed.iter().map(|((series, fy), n)| n - count(&s, &format!("SELECT last_n FROM series WHERE series = '{series}' AND fy = '{fy}'"))).max().unwrap_or(0);
        if ahead > 0 {
            rep.problems.push(format!("iteration {i}: last-bill is ahead of the database by {ahead}"));
        }
        let given: i64 = count(&s, "SELECT SUM(last_n) FROM series");
        rep.kills_before_last_bill += (given > printed.values().sum()) as usize;
        let bills = count(&s, "SELECT COUNT(*) FROM bills");
        if last == "B sale" {
            if bills == prev_bills + sale_c + 1 {
                rep.save_kills_committed += 1;
            } else if bills == prev_bills + sale_c {
                rep.save_kills_rolled_back += 1;
            } else {
                rep.problems.push(format!("iteration {i}: kill inside a save left {bills} bills, expected {} or {}", prev_bills + sale_c, prev_bills + sale_c + 1));
            }
        } else if bills != prev_bills + sale_c {
            rep.problems.push(format!("iteration {i}: {bills} bills on disk, the child reported {} saved", prev_bills + sale_c));
        }
        // every reported bill is still there (by number)
        let on_disk: HashSet<String> = {
            let mut st = s.conn().prepare("SELECT number FROM bills").expect("query");
            st.query_map([], |r| r.get::<_, String>(0)).expect("rows").filter_map(Result::ok).collect()
        };
        let lost = saved_numbers.difference(&on_disk).count();
        if lost > 0 {
            rep.problems.push(format!("iteration {i}: {lost} reported bills missing"));
        }
        saved_numbers = on_disk; // includes a bill committed just before the kill
        // every held bill reported as held (and not taken) is still held
        let held_ids: HashSet<u64> = s.held().iter().map(|h| h.id).collect();
        let pending_take: Option<u64> = last.strip_prefix("B take ").and_then(|x| x.parse().ok());
        for id in &held_alive {
            if !held_ids.contains(id) && Some(*id) != pending_take {
                rep.problems.push(format!("iteration {i}: held bill {id} lost"));
            }
        }
        if let Some(id) = pending_take {
            if !held_ids.contains(&id) {
                held_alive.remove(&id); // the take committed before the kill
            }
        }
        if last == "B hold" {
            // a hold that committed just before the kill: track it from now on
            let new: Vec<u64> = held_ids.iter().copied().filter(|id| !held_alive.contains(id)).collect();
            held_alive.extend(new);
        }
        prev_bills = bills;
        if !quiet && (i + 1) % 50 == 0 {
            println!("chaos: {} / {n} kills, {bills} bills, {} problems", i + 1, rep.problems.len());
        }
        if rep.problems.len() > 20 {
            break;
        }
    }
    if let Ok(s) = open(dir) {
        rep.bills = count(&s, "SELECT COUNT(*) FROM bills");
        rep.voids = count(&s, "SELECT COUNT(*) FROM bills WHERE status = 'void'");
        rep.returns = count(&s, "SELECT COUNT(*) FROM returns");
        rep.held = count(&s, "SELECT COUNT(*) FROM held WHERE kind = 'held'");
        let unique = count(&s, "SELECT COUNT(DISTINCT number) FROM bills");
        if unique != rep.bills {
            rep.problems.push("bill numbers not unique".into());
        }
        let wl = count(&s, "SELECT COUNT(*) FROM outbox WHERE kind = 'sale'");
        if wl != rep.bills {
            rep.problems.push(format!("{wl} sale rows on the waiting list for {} bills", rep.bills));
        }
    }
    if !quiet {
        println!("chaos: {} ms", t0.elapsed().as_millis());
        println!("chaos: {} kills between a saved bill and its number in last-bill", rep.kills_before_last_bill);
        let extra = dir.join("latency");
        if let Ok(us) = std::fs::create_dir_all(&extra).and_then(|()| bookledger_store::lastbill::measure(&extra, 500)) {
            println!("chaos: last-bill adds to each save, in us: median {}, 95% {}, 99% {}, longest {}", us[250], us[475], us[495], us[499]);
        }
    }
    rep
}

/// `--chaos N [DIR]`: runs and prints the report. Exit 0 only if no problem was found.
pub fn main(n: usize, dir: Option<PathBuf>) -> i32 {
    let dir = dir.unwrap_or_else(|| std::env::temp_dir().join(format!("bookledger-till-chaos-{}", std::process::id())));
    println!("chaos: {n} kills in {}", dir.display());
    let rep = run(n, &dir, 300, false);
    println!(
        "chaos: iterations={} kills_inside_a_write={} (saves: {} fully saved, {} fully rolled back) bills={} voids={} returns={} held={} write_errors={} problems={}",
        rep.iterations,
        rep.kills_in_a_write,
        rep.save_kills_committed,
        rep.save_kills_rolled_back,
        rep.bills,
        rep.voids,
        rep.returns,
        rep.held,
        rep.write_errors,
        rep.problems.len()
    );
    for p in &rep.problems {
        println!("chaos: PROBLEM {p}");
    }
    let ok = rep.problems.is_empty() && rep.iterations == n && rep.bills > 0 && rep.kills_in_a_write > 0;
    if ok {
        let _ = std::fs::remove_dir_all(&dir);
    }
    println!("chaos: {}", if ok { "PASS" } else { "FAIL" });
    if ok {
        0
    } else {
        1
    }
}
