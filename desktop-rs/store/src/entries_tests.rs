//! Data version 9, the indexes on the waiting list: the same numbers as before, no slower
//! with many entries, and a file that is brought up to it whole or not at all.

use crate::secure::{apply_key, open_till_store, KeySource, DB_FILE};
use crate::sending::{SendFigures, SendRow, SendTab, LAST_READ};
use crate::store::{prepare_to, schema_version, SqlStore, TillStore};
use rusqlite::{params, Connection};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const MIDNIGHT: i64 = 1_798_050_600;
const INDEXES: [&str; 2] = ["outbox_recheck", "outbox_state"];

pub(crate) struct Folder(pub(crate) PathBuf);

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub(crate) fn folder(name: &str) -> Folder {
    let d = std::env::temp_dir().join(format!("till-entries-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    std::fs::write(d.join("test.key"), "11".repeat(32)).unwrap();
    Folder(d)
}

fn raw(d: &Path) -> Connection {
    let c = Connection::open(d.join(DB_FILE)).unwrap();
    apply_key(&c, &"11".repeat(32)).unwrap();
    c
}

pub(crate) fn open(d: &Path) -> SqlStore {
    open_till_store(d, &KeySource::TestFile(d.join("test.key")), MIDNIGHT).unwrap()
}

/// `n` bills and what else a shop sends, in a file of version 8. The newest 60 entries wait, 7
/// have no answer yet, 5 were refused; 300 a day were sent, one of them in the first second of
/// today and one in the last of yesterday.
fn fill(c: &mut Connection, n: i64) {
    let tx = c.transaction().unwrap();
    tx.execute_batch(
        "INSERT INTO shifts (id, cashier_id, opened_unix, offset_min, opening_cash, count_skipped) VALUES ('s', 1, 0, 330, 0, 0);
         INSERT INTO customers (id, uid, name) VALUES (1, 'c1', 'Rahim Tea Shop'), (2, 'c2', 'Nila Stores');",
    )
    .unwrap();
    tx.execute("INSERT INTO settings (key, value) VALUES (?1, '77')", [LAST_READ]).unwrap();
    {
        let mut bill = tx
            .prepare(
                "INSERT INTO bills (id, number, series, fy, n, shift_id, cashier_id, customer_id, at_unix, offset_min, line_count, pay_count, gross, discount, total, taxable, tax, change_given)
                 VALUES (?1, 'C1/26-27/' || ?2, 'C1', '26-27', ?2, 's', 1, ?3, ?4, 330, 1, 1, 4600, 0, 4600, 4381, 219, 0)",
            )
            .unwrap();
        let mut back = tx
            .prepare(
                "INSERT INTO returns (id, number, series, fy, n, bill_id, shift_id, at_unix, offset_min, line_count, amount, method)
                 VALUES (?1, 'C1/26-27/R' || ?2, 'C1R', '26-27', ?2, ?3, 's', ?4, 330, 1, 4600, 'cash')",
            )
            .unwrap();
        let mut entry = tx.prepare("INSERT INTO outbox (op_id, kind, ref_id, payload, state, code, last_error, created_unix, done_unix) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)").unwrap();
        // as long as that of a bill with a few lines
        let text = format!("{{\"lines\":\"{}\"}}", "x".repeat(1_200));
        let mut put = |at: i64, op: &str, kind: &str, of: &str| {
            let left = n - at;
            let (state, code, done) = match left {
                0..=59 => ("waiting", None, None),
                60..=66 => ("unconfirmed", None, None),
                67..=71 => ("refused", Some("BILL_NO_TAKEN"), Some(MIDNIGHT + 5)),
                72 => ("cancelled", None, None),
                // 300 a day, the newest at the 300th second of today
                _ => ("sent", None, Some(MIDNIGHT + 299 - (left - 73) % 300 - (left - 73) / 300 * 86_400)),
            };
            let done = if left == 73 + 300 { Some(MIDNIGHT - 1) } else { done };
            entry.execute(params![op, kind, of, text, state, code, code.map(|_| "taken"), at, done]).unwrap();
        };
        put(0, "s-open", "shift_open", "s");
        put(0, "c1", "customer", "c1");
        for i in 1..=n {
            let id = format!("b{i}");
            bill.execute(params![id, i, (i % 9 == 0).then_some(1 + i % 2), i]).unwrap();
            put(i, &id, "sale", &id);
            if i % 40 == 0 {
                put(i, &format!("v{i}"), "void", &format!("b{}", i - 1));
            }
            if i % 25 == 0 {
                back.execute(params![format!("r{i}"), i, format!("b{}", i - 2), i]).unwrap();
                put(i, &format!("r{i}"), "return", &format!("b{}", i - 2));
            }
        }
        put(n, "c2", "customer", "c2");
    }
    tx.commit().unwrap();
}

/// Else the till would put its sample shop in.
fn started_before(c: &Connection) {
    c.execute_batch("INSERT INTO settings (key, value) VALUES ('seeded', '1'); INSERT INTO products (id, name, rate, tax_bp) VALUES (1, 'Sugar', 4600, 500)").unwrap();
}

/// A closed till folder of version 8 with `n` bills.
fn version_8(name: &str, n: i64) -> Folder {
    let d = folder(name);
    let mut c = raw(&d.0);
    prepare_to(&mut c, 8).unwrap();
    started_before(&c);
    fill(&mut c, n);
    c.execute_batch("PRAGMA wal_checkpoint(TRUNCATE)").unwrap();
    d
}

/// The figures as version 8 read them.
fn as_before(c: &Connection, midnight: i64) -> SendFigures {
    c.query_row(
        "SELECT COALESCE(SUM(state IN ('waiting','unconfirmed')), 0), COALESCE(SUM(state = 'refused'), 0),
                COALESCE(SUM(state = 'sent' AND done_unix >= ?1), 0), MAX(CASE WHEN state = 'sent' THEN done_unix END),
                (SELECT CAST(value AS INTEGER) FROM settings WHERE key = ?2),
                (SELECT COUNT(*) FROM products WHERE deleted = 0), (SELECT COUNT(*) FROM customers WHERE deleted = 0)
           FROM outbox",
        params![midnight, LAST_READ],
        |r| {
            Ok(SendFigures { waiting: r.get(0)?, refused: r.get(1)?, sent: r.get(2)?, last_sent_unix: r.get(3)?, last_read_unix: r.get(4)?, products: r.get(5)?, customers: r.get(6)? })
        },
    )
    .unwrap()
}

/// Everything the page and the line at the top show.
fn shown(s: &SqlStore, midnight: i64) -> (SendFigures, [Vec<SendRow>; 3], String) {
    let list = |t| s.send_list(t, midnight, 330, 200).unwrap();
    (s.send_figures(midnight).unwrap(), [list(SendTab::Waiting), list(SendTab::Refused), list(SendTab::Sent)], format!("{:?} {:?} {}", s.waiting(), s.refused(), s.outbox_mark()))
}

fn indexes(c: &Connection) -> Vec<String> {
    let q = "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN ('outbox_state', 'outbox_recheck') ORDER BY name";
    c.prepare(q).unwrap().query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
}

fn entries(c: &Connection) -> (i64, i64) {
    c.query_row("SELECT COUNT(*), TOTAL(length(payload)) FROM outbox", [], |r| Ok((r.get(0)?, r.get::<_, f64>(1)? as i64))).unwrap()
}

/// The file is the old one or the new one, whole, with every entry. True = the new one.
fn old_or_new(d: &Path, all: (i64, i64)) -> bool {
    let c = raw(d);
    let (version, made) = (schema_version(&c).unwrap(), indexes(&c));
    assert!(version == 8 && made.is_empty() || version >= 9 && made == INDEXES, "version {version} with {made:?}");
    assert_eq!(entries(&c), all);
    assert_eq!(c.query_row("PRAGMA integrity_check", [], |r| r.get::<_, String>(0)).unwrap(), "ok");
    version >= 9
}

#[test]
fn the_page_shows_the_same_numbers_as_before_the_index() {
    let d = version_8("same", 3_000);
    let days = [0, MIDNIGHT - 86_400, MIDNIGHT - 1, MIDNIGHT, MIDNIGHT + 1, MIDNIGHT + 86_400];
    let before = days.map(|m| as_before(&raw(&d.0), m));
    let s = open(&d.0);
    assert_eq!(schema_version(s.conn()).unwrap(), crate::store::known_version());
    assert_eq!(indexes(s.conn()), INDEXES);
    // the fields hold different numbers, so none can stand in for another
    let f = &before[3];
    assert!(f.waiting > f.refused && f.sent > f.waiting && f.refused > 0 && f.last_sent_unix == Some(MIDNIGHT + 299), "{f:?}");
    assert!(before[4].sent < f.sent && f.sent < before[2].sent, "midnight counts");
    for (m, want) in days.iter().zip(before) {
        assert_eq!(s.send_figures(*m).unwrap(), want, "from {m}");
    }
    // the lists and the line at the top: with the index and without
    let with = shown(&s, MIDNIGHT);
    assert!(with.1.iter().all(|l| l.len() > 4));
    s.conn().execute_batch("DROP INDEX outbox_state").unwrap();
    assert_eq!(shown(&s, MIDNIGHT), with);
}

#[test]
fn an_empty_list_shows_the_same_too() {
    let d = folder("empty");
    prepare_to(&mut raw(&d.0), 8).unwrap();
    started_before(&raw(&d.0));
    let before = as_before(&raw(&d.0), MIDNIGHT);
    assert_eq!(open(&d.0).send_figures(MIDNIGHT).unwrap(), before);
}

/// SQLite's own steps while `f` runs, in hundreds.
pub(crate) fn steps(c: &Connection, f: impl FnOnce()) -> i64 {
    extern "C" fn one(n: *mut std::ffi::c_void) -> std::ffi::c_int {
        // SAFETY: `n` is the counter below, which outlives the handler.
        unsafe { *(n as *mut i64) += 1 };
        0
    }
    let mut n = 0i64;
    // SAFETY: the handle is open; the handler is taken off before `n` goes.
    unsafe { rusqlite::ffi::sqlite3_progress_handler(c.handle(), 100, Some(one), &mut n as *mut i64 as *mut _) };
    f();
    unsafe { rusqlite::ffi::sqlite3_progress_handler(c.handle(), 0, None, std::ptr::null_mut()) };
    n
}

#[test]
fn reading_the_page_takes_no_more_steps_with_ten_times_the_entries() {
    let _alone = crate::backup::tests::alone();
    let took = [2_000, 20_000].map(|n| {
        let d = version_8(&format!("steps-{n}"), n);
        let s = open(&d.0);
        let c = s.conn();
        [
            ("figures", steps(c, || assert!(s.send_figures(MIDNIGHT).is_ok()))),
            ("waiting", steps(c, || drop(s.send_list(SendTab::Waiting, MIDNIGHT, 330, 200).unwrap()))),
            ("refused", steps(c, || drop(s.send_list(SendTab::Refused, MIDNIGHT, 330, 200).unwrap()))),
            ("sent", steps(c, || drop(s.send_list(SendTab::Sent, MIDNIGHT, 330, 200).unwrap()))),
            ("top line", steps(c, || drop((s.waiting(), s.refused(), s.outbox_mark())))),
        ]
    });
    for ((what, few), (_, many)) in took[0].into_iter().zip(took[1]) {
        assert!(many <= few + few / 10 + 2, "{what}: {few} hundred steps, then {many}");
    }
}

/// As a busy shop has it: 830 entries a day, each with the server's answer, and a shift that is never closed.
/// Of one return in ten less was booked. The page looks five days back for those, and no further.
#[test]
fn the_answers_of_a_busy_shop_are_read_five_days_back_only() {
    // it writes 50,000 bills: beside a test that goes by the time, a save there waits for the disk
    let _alone = crate::backup::tests::alone();
    let took = [5_000, 50_000].map(|n| {
        let d = version_8(&format!("busy-{n}"), n);
        let s = open(&d.0);
        let c = s.conn();
        let last: i64 = c.query_row("SELECT MAX(seq) FROM outbox", [], |r| r.get(0)).unwrap();
        c.execute(
            "UPDATE outbox SET done_unix = ?1 + 299 - (?2 - seq) * 104,
                    result = json_object('ok', json('true'), 'duplicate', json('false'), 'return_id', op_id, 'sale_id', ref_id, 'total_amount', CASE WHEN seq % 10 = 0 THEN 16.5 ELSE 46.0 END,
                                         'server_time', '2026-12-26T10:00:00.000000+00:00', 'flags', json_array())
              WHERE state = 'sent'",
            [MIDNIGHT, last],
        )
        .unwrap();
        let cut = s.send_list(SendTab::Sent, MIDNIGHT, 330, 200).unwrap().iter().filter(|r| r.booked == Some(1_650)).count();
        assert!((5..200).contains(&cut), "{cut}");
        let t = Instant::now();
        let page = [("figures", steps(c, || assert!(s.send_figures(MIDNIGHT).is_ok()))), ("sent", steps(c, || drop(s.send_list(SendTab::Sent, MIDNIGHT, 330, 200).unwrap())))];
        println!("{n} bills: {page:?} hundred steps, {:.1} ms, {cut} cut", t.elapsed().as_secs_f64() * 1e3);
        page
    });
    for ((what, few), (_, many)) in took[0].into_iter().zip(took[1]) {
        assert!(many <= few + few / 10 + 2, "{what}: {few} hundred steps, then {many}");
        assert!(many < 500, "{what}: {many} hundred steps");
    }
}

// ---- cut off while the file is brought up ----

/// Every point of the bring-up's writes: they all go to the -wal, page by page, and a kill or a
/// power cut leaves some first part of it.
#[test]
fn cut_off_at_any_page_the_file_is_the_old_one_or_the_new_one() {
    let d = version_8("pages", 2_000);
    let old = std::fs::read(d.0.join(DB_FILE)).unwrap();
    let c = raw(&d.0);
    let (all, want) = (entries(&c), as_before(&c, MIDNIGHT));
    drop(c);
    assert!(std::fs::read(d.0.join(DB_FILE)).unwrap() == old);
    // as the till does it at its start, without the fold that comes after
    let mut c = raw(&d.0);
    prepare_to(&mut c, 9).unwrap();
    assert!(std::fs::read(d.0.join(DB_FILE)).unwrap() == old, "nothing is folded in yet");
    let wal = std::fs::read(d.0.join("till.db-wal")).unwrap();
    drop(c);
    let (head, page) = (32, 24 + 4096);
    let pages = (wal.len() - head) / page;
    assert!(pages > 10, "{pages}");
    let mut new = 0;
    for cut in (0..=pages).flat_map(|n| [head + n * page, head + n * page + page / 2]).chain([0, 10]).filter(|c| *c <= wal.len()) {
        let lay = |name: &str| {
            let f = folder(name);
            std::fs::write(f.0.join(DB_FILE), &old).unwrap();
            std::fs::write(f.0.join("till.db-wal"), &wal[..cut]).unwrap();
            f
        };
        let f = lay("cut-look");
        new += old_or_new(&f.0, all) as i32;
        // and the till itself starts on what is left, and finishes
        let f = lay("cut-start");
        let s = open(&f.0);
        assert_eq!((schema_version(s.conn()).unwrap(), indexes(s.conn())), (crate::store::known_version(), INDEXES.map(String::from).to_vec()), "cut at {cut}");
        assert_eq!(s.send_figures(MIDNIGHT).unwrap(), want, "cut at {cut}");
    }
    assert!(new >= 1, "the last cut has it whole");
}

/// Not a test: the process the next one starts and kills.
#[test]
fn child_that_brings_a_file_up() {
    if let Ok(d) = std::env::var("TILL_ENTRIES_DIR") {
        drop(open(Path::new(&d)));
    }
}

/// The same with a real process, also while the -wal is folded into the file at the end.
#[test]
fn killed_while_it_brings_the_file_up_it_is_the_old_one_or_the_new_one() {
    let _alone = crate::backup::tests::alone();
    let d = version_8("kill", 20_000);
    let old = std::fs::read(d.0.join(DB_FILE)).unwrap();
    let all = entries(&raw(&d.0));
    let start = |d: &Path| {
        std::process::Command::new(std::env::current_exe().unwrap())
            .args(["entries_tests::child_that_brings_a_file_up", "--exact"])
            .env("TILL_ENTRIES_DIR", d)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap()
    };
    let lay = || {
        let f = folder("killed");
        std::fs::write(f.0.join(DB_FILE), &old).unwrap();
        f
    };
    let f = lay();
    let t0 = Instant::now();
    assert!(start(&f.0).wait().unwrap().success());
    let whole = t0.elapsed();
    assert!(old_or_new(&f.0, all));
    drop(f);
    let (mut killed, mut new) = (0, 0);
    const ROUNDS: u32 = 40;
    for i in 0..ROUNDS {
        let f = lay();
        let mut child = start(&f.0);
        // past the end of the first one: some starts take longer
        std::thread::sleep(whole * i * 3 / 2 / ROUNDS);
        killed += child.try_wait().unwrap().is_none() as i32;
        let _ = child.kill();
        child.wait().unwrap();
        new += old_or_new(&f.0, all) as i32;
        assert_eq!(schema_version(open(&f.0).conn()).unwrap(), crate::store::known_version(), "round {i}");
    }
    println!("killed {killed} of {ROUNDS} times within {} ms: {new} had the new file, the others the old one", whole.as_millis());
    assert!(killed > 0);
}

// ---- a backup from before ----

#[test]
fn a_backup_made_before_opens_after() {
    let d = version_8("copied", 1_000);
    let src = KeySource::TestFile(d.0.join("test.key"));
    let want = as_before(&raw(&d.0), MIDNIGHT);
    let to = folder("copies");
    let at = crate::clock::Stamp::civil(2026, 12, 24, 12, 0, 330);
    let Ok(crate::backup::Outcome::Made { file, moment, .. }) = crate::backup::back_up(&d.0, &src, &to.0, at) else { panic!("no copy") };
    assert_eq!((moment.version, moment.bills), (8, 1_000), "taken before the file was brought up");
    // this till knows it as a good one, and leaves it as it is
    let bytes = std::fs::read(&file).unwrap();
    let key = crate::secure::database_key(&d.0, &src).unwrap();
    assert_eq!(crate::backup::check(&file, &key), Ok(moment));
    // put in the place of the data, on a PC with the same key
    let back = folder("put-back");
    std::fs::copy(&file, back.0.join(DB_FILE)).unwrap();
    let s = open(&back.0);
    assert_eq!((schema_version(s.conn()).unwrap(), s.send_figures(MIDNIGHT).unwrap()), (crate::store::known_version(), want));
    drop(s);
    assert!(std::fs::read(&file).unwrap() == bytes, "the backup changed");
    // and a backup of the new file is a good one too
    let to = folder("copies-after");
    drop(open(&d.0));
    let Ok(crate::backup::Outcome::Made { file, moment, .. }) = crate::backup::back_up(&d.0, &src, &to.0, at) else { panic!("no copy") };
    assert_eq!((moment.version, moment.bills), (crate::store::known_version(), 1_000));
    assert_eq!(crate::backup::check(&file, &key), Ok(moment));
}

// ---- how long ----

/// By hand, in a release build:
/// `cargo test --release -p bookledger-store --lib how_long -- --ignored --nocapture`.
/// With TILL_KEEP=<new folder> the file stays there, for a try with an older till.
#[test]
#[ignore]
fn how_long_it_takes_with_200_000_entries() {
    let d = version_8("long", 190_000);
    let mid = |f: &mut dyn FnMut()| {
        let mut v: Vec<Duration> = (0..21)
            .map(|_| {
                let t = Instant::now();
                f();
                t.elapsed()
            })
            .collect();
        v.sort();
        format!("{:.2} ms (slowest {:.2})", v[10].as_secs_f64() * 1e3, v[20].as_secs_f64() * 1e3)
    };
    let size = || std::fs::metadata(d.0.join(DB_FILE)).unwrap().len() as f64 / 1048576.0;
    let c = raw(&d.0);
    println!("entries: {}, file: {:.1} MiB", entries(&c).0, size());
    println!("figures as before:  {}", mid(&mut || assert!(as_before(&c, MIDNIGHT).sent > 0)));
    drop(c);
    let t = Instant::now();
    let s = open(&d.0);
    println!("brought up in {:.0} ms", t.elapsed().as_secs_f64() * 1e3);
    let read = |s: &SqlStore, what: &str| {
        println!("{what}: figures   {}", mid(&mut || assert!(s.send_figures(MIDNIGHT).is_ok())));
        for t in [SendTab::Waiting, SendTab::Refused, SendTab::Sent] {
            println!("{what}: {t:?} list {}", mid(&mut || drop(s.send_list(t, MIDNIGHT, 330, 200).unwrap())));
        }
        println!("{what}: top line  {}", mid(&mut || drop((s.waiting(), s.refused(), s.outbox_mark()))));
    };
    read(&s, "with");
    let t = Instant::now();
    s.conn().execute_batch("SAVEPOINT x; DROP INDEX outbox_state").unwrap();
    println!("(dropped in {:.0} ms)", t.elapsed().as_secs_f64() * 1e3);
    read(&s, "without");
    s.conn().execute_batch("ROLLBACK TO x; RELEASE x").unwrap();
    drop(s);
    println!("file: {:.1} MiB", size());
    if let Some(to) = std::env::var_os("TILL_KEEP").map(PathBuf::from) {
        std::fs::create_dir_all(&to).unwrap();
        for f in [DB_FILE, "test.key"] {
            std::fs::copy(d.0.join(f), to.join(f)).unwrap();
        }
    }
}
