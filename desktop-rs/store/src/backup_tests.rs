use super::*;
use crate::bill::{Bill, Line, TaxMode, MILLI};
use crate::secure::open_till_store;
use crate::store::{Method, Shift, SqlStore, TillStore};
use std::cell::Cell;
use std::io::{BufRead, BufReader, Write};
use std::time::{Duration, Instant};

/// A till's data folder and a backup folder beside it, both new.
pub(crate) struct Place {
    pub root: PathBuf,
    pub dir: PathBuf,
    pub to: PathBuf,
    pub src: KeySource,
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

pub(crate) fn place(name: &str) -> (Place, SqlStore) {
    let root = std::env::temp_dir().join(format!("till-backup-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let (dir, to) = (root.join("data"), root.join("copies"));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::create_dir_all(&to).unwrap();
    let p = Place { src: KeySource::TestFile(dir.join("test.key")), root, dir, to };
    let mut s = open_till_store(&p.dir, &p.src, 0).unwrap();
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: day(0), opening_cash: 0, count_skipped: false }).unwrap();
    (p, s)
}

/// The tests that write a lot or go by the time run one after the other: side by side they
/// keep a slow disk so busy that a single save takes longer than a whole backup.
pub(crate) fn alone() -> std::sync::MutexGuard<'static, ()> {
    static ONE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    ONE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Noon on 1 December 2026 plus `n` days.
pub(crate) fn day(n: i64) -> Stamp {
    Stamp::from_unix(Stamp::civil(2026, 12, 1, 12, 0, 330).unix + n * 86_400, 330)
}

pub(crate) fn sell(s: &mut SqlStore) -> String {
    let p = s.search_products("sun", 1).0.remove(0);
    let line = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
    let b = Bill { lines: vec![line], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
    let total = b.totals().total;
    s.save_bill(day(0), b, vec![(Method::Cash, total)], 0).unwrap().number
}

/// Makes the data file about `mb` MB bigger, so that a copy takes many steps.
pub(crate) fn fatten(p: &Place, mb: u32) {
    let c = Connection::open(p.dir.join(DB_FILE)).unwrap();
    with_key(&c, &p.key(), "").unwrap();
    c.execute_batch(&format!(
        "CREATE TABLE IF NOT EXISTS fat (b BLOB);
         WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {mb} * 256) INSERT INTO fat SELECT randomblob(4000) FROM n;
         PRAGMA wal_checkpoint(TRUNCATE);"
    ))
    .unwrap();
}

impl Place {
    /// Says that this till made `name` here.
    fn list_as_made(&self, name: &str) {
        let list = std::fs::read_dir(&self.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap();
        writeln!(std::fs::OpenOptions::new().append(true).open(list).unwrap(), "{name}").unwrap();
    }
    pub(crate) fn key(&self) -> SecretBytes {
        database_key(&self.dir, &self.src).unwrap()
    }
    fn back_up(&self, at: Stamp) -> Result<Outcome, BackupFail> {
        back_up(&self.dir, &self.src, &self.to, at)
    }
    fn with(&self, at: &dyn Fn(Step), max_pages: Option<u32>) -> Result<Outcome, BackupFail> {
        run(&self.dir, &self.src, &self.to, day(0), &Knobs { at, stop: &|| false, max_pages: &|| max_pages, ..Knobs::NONE })
    }
    /// Names in the backup folder, without the list.
    fn names(&self) -> Vec<String> {
        let mut v: Vec<String> = std::fs::read_dir(&self.to).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).filter(|n| !n.ends_with(".made")).collect();
        v.sort();
        v
    }
    /// The data folder's files with their bytes. `-shm` is SQLite's scratch index.
    fn data(&self) -> Vec<(String, Vec<u8>)> {
        let mut v: Vec<_> = std::fs::read_dir(&self.dir).unwrap().map(|e| e.unwrap()).map(|e| (e.file_name().into_string().unwrap(), e.path())).filter(|(n, _)| n != "till.db-shm").map(|(n, p)| (n, std::fs::read(p).unwrap())).filter(|(n, b)| !(n == "till.db-wal" && b.is_empty())).collect();
        v.sort();
        v
    }
}

fn made(o: Result<Outcome, BackupFail>) -> (PathBuf, Moment, usize) {
    match o {
        Ok(Outcome::Made { file, moment, removed, not_removed, .. }) => {
            assert!(not_removed.is_empty(), "{not_removed:?}");
            (file, moment, removed)
        }
        other => panic!("no copy: {other:?}"),
    }
}

// ---- copy and check ----

#[test]
fn a_copy_is_whole_encrypted_and_leaves_the_till_alone() {
    for till_open in [true, false] {
        let (p, mut s) = place("whole");
        sell(&mut s);
        let last = sell(&mut s);
        let mut s = Some(s).filter(|_| till_open);
        let before = p.data();
        let (file, moment, _) = made(p.back_up(day(0)));
        assert!(p.data() == before, "open={till_open}: the data folder changed");
        assert_eq!((moment.bills, moment.last_bill.as_deref()), (2, Some(last.as_str())));
        assert_eq!(check(&file, &p.key()), Ok(moment));
        assert_eq!(p.names().len(), 1, "no .part, -wal or -journal is left");
        // the key is nowhere, and nothing is readable
        let bytes = std::fs::read(&file).unwrap();
        let hex = std::fs::read_to_string(p.dir.join("test.key")).unwrap();
        let key = p.key();
        assert!(!bytes.windows(32).any(|w| w == key.bytes()) && !bytes.windows(64).any(|w| w == hex.trim().as_bytes()));
        assert!(!bytes.windows(10).any(|w| w == b"Wheat atta") && !bytes.starts_with(b"SQLite"));
        // the till opens the copy like its own file
        if let Some(s) = s.as_mut() {
            sell(s);
        }
        let back = p.root.join("back");
        std::fs::create_dir_all(&back).unwrap();
        std::fs::copy(&file, back.join(DB_FILE)).unwrap();
        std::fs::copy(p.dir.join("test.key"), back.join("test.key")).unwrap();
        // already in WAL mode, as docs/till-support.md asks of a file that is put in place
        let c = Connection::open(back.join(DB_FILE)).unwrap();
        with_key(&c, &p.key(), "").unwrap();
        let mode: String = c.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
        assert_eq!(mode, "wal");
        drop(c);
        let s = open_till_store(&back, &KeySource::TestFile(back.join("test.key")), 0).unwrap();
        assert_eq!(s.shift_bills().len(), 2);
    }
}

#[test]
fn nothing_changed_makes_no_new_copy_and_any_change_does() {
    let (p, mut s) = place("unchanged");
    sell(&mut s);
    let (file, moment, _) = made(p.back_up(day(0)));
    let before = p.data();
    assert_eq!(p.back_up(day(1)), Ok(Outcome::Unchanged { file: file.clone(), moment }));
    assert!(p.data() == before);
    // a change that no count shows
    s.set_setting("k", "v").unwrap();
    let (second, _, _) = made(p.back_up(day(1)));
    assert!(matches!(p.back_up(day(1)), Ok(Outcome::Unchanged { .. })));
    // the newest copy is damaged: it does not count as a copy
    let b = std::fs::read(&second).unwrap();
    std::fs::write(&second, &b[..b.len() / 2]).unwrap();
    made(p.back_up(day(1)));
    assert_eq!(p.names().len(), 3);
}

#[test]
fn check_refuses_what_is_not_a_good_copy_of_this_till() {
    let (p, mut s) = place("check");
    sell(&mut s);
    let (file, ..) = made(p.back_up(day(0)));
    let good = std::fs::read(&file).unwrap();
    let key = p.key();
    let bad = p.root.join("bad.db");
    let try_bytes = |b: &[u8]| {
        std::fs::write(&bad, b).unwrap();
        let r = check(&bad, &key);
        assert_eq!(std::fs::read(&bad).unwrap(), b, "check wrote to the file");
        r
    };
    assert_eq!(check(&file, &SecretBytes::new(vec![7; 32])), Err(BackupFail::WrongKey));
    let (other, _s2) = place("check-other");
    let (others, ..) = made(other.back_up(day(0)));
    assert_eq!(check(&others, &key), Err(BackupFail::WrongKey), "another till's copy");
    assert!(check(&file, &key).is_ok());
    assert!(matches!(try_bytes(&[]), Err(BackupFail::Damaged(_))));
    assert!(matches!(try_bytes(&vec![0; 8192]), Err(BackupFail::WrongKey)));
    assert!(matches!(check(&p.root, &key), Err(BackupFail::Damaged(_))));
    assert!(matches!(check(&p.root.join("none.db"), &key), Err(BackupFail::Io(_))));
    // every page counts, wherever the damage is
    let pages = good.len() / 4096;
    for page in (0..pages).step_by(7).chain([pages - 1]) {
        let mut b = good.clone();
        b[page * 4096 + 2000] ^= 1;
        assert!(try_bytes(&b).is_err(), "page {page} of {pages}");
        assert!(try_bytes(&good[..page * 4096]).is_err(), "cut off at page {page}");
    }
    assert!(try_bytes(&good).is_ok());
    let c = Connection::open(&bad).unwrap();
    with_key(&c, &key, "").unwrap();
    c.execute_batch("UPDATE schema_migrations SET version = 9999 WHERE version = 1").unwrap();
    drop(c);
    let r = check(&bad, &key);
    assert!(matches!(r, Err(BackupFail::Newer { file: 9999, .. })), "{r:?}");
}

// ---- where it may write, and what it may touch ----

#[test]
fn a_target_that_must_not_be_used_is_refused_and_nothing_is_written() {
    let (p, s) = place("target");
    drop(s);
    std::fs::create_dir_all(p.dir.join("inside")).unwrap();
    std::fs::write(p.root.join("file"), "x").unwrap();
    let mut bad = vec![p.dir.clone(), p.dir.join("inside"), p.dir.join("inside").join(".."), p.to.join("..").join("data"), p.dir.join(DB_FILE), p.root.join("file"), p.root.join("not-there")];
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&p.dir, p.root.join("link")).unwrap();
        bad.push(p.root.join("link"));
        bad.push(p.root.join("link").join("inside"));
    }
    let _ = &mut bad;
    let before = p.data_names();
    for to in bad {
        let r = back_up(&p.dir, &p.src, &to, day(0));
        assert!(matches!(r, Err(BackupFail::Target(_))), "{}: {r:?}", to.display());
    }
    assert_eq!(p.data_names(), before);
    assert!(!p.root.join("not-there").exists());
    // no till, no key
    assert!(matches!(back_up(&p.root.join("inside"), &p.src, &p.to, day(0)), Err(BackupFail::NoTill(_))));
    let no_key = KeySource::TestFile(p.root.join("no.key"));
    assert!(matches!(back_up(&p.dir, &no_key, &p.to, day(0)), Err(BackupFail::Key(_))));
    let wrong = p.root.join("wrong.key");
    std::fs::write(&wrong, "00".repeat(32)).unwrap();
    assert_eq!(back_up(&p.dir, &KeySource::TestFile(wrong), &p.to, day(0)), Err(BackupFail::WrongKey));
    assert!(p.names().is_empty());
}

impl Place {
    fn data_names(&self) -> Vec<String> {
        let mut v: Vec<String> = std::fs::read_dir(&self.dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        v.sort();
        v
    }
}

#[test]
fn only_exact_names_of_this_till_are_ours() {
    let t = "0a1b2c3d";
    let name = file_name(t, 7, &day(0));
    assert_eq!(name, "bookledger-till-0a1b2c3d-000007-20261201-120000.db");
    assert_eq!(parse_name(&name, t), Some(CopyName { number: 7, day: day(0).unix.div_euclid(86_400) }));
    assert!(parse_name(&file_name(t, 1_234_567, &day(0)), t).is_some());
    for no in [
        "till.db",
        "bookledger-till-0a1b2c3d-000007-20261201-120000.db.part",
        "bookledger-till-0a1b2c3d-000007-20261201-120000 (1).db",
        "bookledger-till-0a1b2c3d-000007-20261201-120000.db.bak",
        "Bookledger-till-0a1b2c3d-000007-20261201-120000.db",
        "bookledger-till-ffffffff-000007-20261201-120000.db",
        "bookledger-till-0a1b2c3d-7-20261201-120000.db",
        "bookledger-till-0a1b2c3d-+00007-20261201-120000.db",
        "bookledger-till-0a1b2c3d-000007-20261301-120000.db",
        "bookledger-till-0a1b2c3d-000007-20261201.db",
        "bookledger-till-0a1b2c3d-000007-20261201-120000-1.db",
    ] {
        assert_eq!(parse_name(no, t), None, "{no}");
    }
}

#[test]
fn files_it_did_not_make_are_never_touched() {
    let (p, mut s) = place("foreign");
    let (first, ..) = made(p.back_up(day(0)));
    let first = first.file_name().unwrap().to_str().unwrap().to_string();
    let till = &first[PREFIX.len()..PREFIX.len() + 8];
    // old and many: the keep rule would remove them all if they were ours
    let mut foreign: Vec<String> = (10..40).map(|n| file_name("ffffffff", n, &day(-400))).collect();
    foreign.extend((10..40).map(|n| format!("{}.bak", file_name(till, n, &day(-400)))));
    foreign.extend((10..40).map(|n| format!("copy of {}", file_name(till, n, &day(-400)))));
    // exact names of this till, but not in the list of what was made here: put there by hand
    foreign.extend((100..110).map(|n| file_name(till, n, &day(-400))));
    foreign.push(format!("{}.part", file_name(till, 111, &day(-400))));
    foreign.extend([format!("{}.part", file_name("ffffffff", 3, &day(0))), "till.db".into(), "photos.zip".into(), "x.part".into()]);
    for f in &foreign {
        std::fs::write(p.to.join(f), f).unwrap();
    }
    // a folder with a copy's name, and with a .part's
    let (folder, part_folder) = (file_name(till, 50, &day(-400)), format!("{}.part", file_name(till, 51, &day(-400))));
    std::fs::create_dir_all(p.to.join(&folder)).unwrap();
    std::fs::create_dir_all(p.to.join(&part_folder)).unwrap();
    // ours: left by a backup that was cut off
    let stale = format!("{}.part", file_name(till, 2, &day(0)));
    std::fs::write(p.to.join(&stale), "half").unwrap();
    p.list_as_made(stale.strip_suffix(".part").unwrap());
    for n in 0..6 {
        s.set_setting("k", &n.to_string()).unwrap();
        made(p.back_up(day(0)));
    }
    for f in &foreign {
        assert_eq!(std::fs::read(p.to.join(f)).unwrap(), f.as_bytes(), "{f}");
    }
    assert!(p.to.join(&folder).is_dir() && p.to.join(&part_folder).is_dir());
    assert!(!p.to.join(&stale).exists());
    // the numbers of the others are not used again
    let ours: Vec<u64> = p.names().iter().filter(|n| **n != folder && !foreign.contains(n)).filter_map(|n| parse_name(n, till)).map(|n| n.number).collect();
    assert_eq!(ours, [113, 114, 115]);
}

#[cfg(unix)]
#[test]
fn a_link_with_a_copys_name_is_never_followed_or_removed() {
    let (p, mut s) = place("link");
    let (first, ..) = made(p.back_up(day(0)));
    let first = first.file_name().unwrap().to_str().unwrap().to_string();
    let till = &first[PREFIX.len()..PREFIX.len() + 8];
    let outside = p.root.join("outside");
    std::fs::write(&outside, "mine").unwrap();
    let links = [file_name(till, 5, &day(-400)), format!("{}.part", file_name(till, 6, &day(-400)))];
    // even when they are in the list
    p.list_as_made(&links[0]);
    p.list_as_made(links[1].strip_suffix(".part").unwrap());
    for l in &links {
        std::os::unix::fs::symlink(&outside, p.to.join(l)).unwrap();
    }
    for n in 0..5 {
        s.set_setting("k", &n.to_string()).unwrap();
        made(p.back_up(day(0)));
    }
    assert!(links.iter().all(|l| p.to.join(l).symlink_metadata().is_ok()));
    assert_eq!(std::fs::read(&outside).unwrap(), b"mine");
    // nor is the list written through a link
    let list = p.to.join(format!("{PREFIX}{till}.made"));
    std::fs::remove_file(&list).unwrap();
    std::os::unix::fs::symlink(&outside, &list).unwrap();
    s.set_setting("k", "again").unwrap();
    assert!(matches!(p.back_up(day(0)), Err(BackupFail::Io(_))));
    assert_eq!(std::fs::read(&outside).unwrap(), b"mine");
}

// ---- failures: a clean error, old copies kept, the till goes on ----

/// Runs a backup that must fail, and shows that nothing was lost by it.
fn fails(p: &Place, s: &mut SqlStore, want: &dyn Fn(&BackupFail) -> bool, go: &dyn Fn() -> Result<Outcome, BackupFail>) {
    sell(s);
    let (before, data) = (p.names(), p.data());
    let e = go().expect_err("it did not fail");
    assert!(want(&e), "{e:?}");
    assert_eq!(p.names(), before, "{e:?}: a file was left or lost");
    assert!(p.data() == data, "{e:?}: the data folder changed");
    for n in &before {
        assert!(check(&p.to.join(n), &p.key()).is_ok());
    }
    sell(s);
}

#[test]
fn a_full_disk_is_a_clean_error() {
    let (p, mut s) = place("full");
    fatten(&p, 4);
    made(p.back_up(day(0)));
    for pages in [2, 300, 900] {
        fails(&p, &mut s, &|e| *e == BackupFail::Full, &|| p.with(&|_| {}, Some(pages)));
    }
    made(p.back_up(day(0)));
}

#[cfg(unix)]
#[test]
fn a_read_only_target_is_a_clean_error() {
    use std::os::unix::fs::PermissionsExt;
    let (p, mut s) = place("read-only");
    made(p.back_up(day(0)));
    let mode = |m| std::fs::set_permissions(&p.to, std::fs::Permissions::from_mode(m)).unwrap();
    // the list is there already, or not
    for list_there in [true, false] {
        if !list_there {
            let list = std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap();
            std::fs::remove_file(list).unwrap();
        }
        mode(0o555);
        fails(&p, &mut s, &|e| matches!(e, BackupFail::Io(_)), &|| p.back_up(day(0)));
        mode(0o755);
    }
    made(p.back_up(day(0)));
}

/// The folder goes away at every step, as when a USB disk is pulled out.
#[cfg(unix)]
#[test]
fn a_target_removed_halfway_is_a_clean_error() {
    let (p, mut s) = place("removed");
    fatten(&p, 4);
    made(p.back_up(day(0)));
    let away = p.root.join("away");
    for step in [Step::Copying, Step::Copied, Step::Checked] {
        let last = sell(&mut s);
        let data = p.data();
        let gone = Cell::new(false);
        let r = p.with(&|at| if at == step && !gone.replace(true) { std::fs::rename(&p.to, &away).unwrap() }, None);
        assert!(gone.get());
        assert!(matches!(r, Err(BackupFail::Io(_) | BackupFail::Full | BackupFail::Damaged(_))), "{step:?}: {r:?}");
        assert!(p.data() == data);
        assert!(matches!(p.back_up(day(0)), Err(BackupFail::Target(_))));
        sell(&mut s);
        std::fs::rename(&away, &p.to).unwrap();
        // the disk is back: the leftover .part is cleared and a copy is made
        let (_, m, _) = made(p.back_up(day(0)));
        assert_ne!(m.last_bill, Some(last));
        assert!(p.names().iter().all(|n| n.ends_with(".db") && check(&p.to.join(n), &p.key()).is_ok()));
    }
}

#[test]
fn a_second_backup_to_the_same_folder_is_told_to_wait() {
    let (p, _s) = place("busy");
    let seen = Cell::new(false);
    made(p.with(&|at| if at == Step::Copied { seen.set(p.back_up(day(0)) == Err(BackupFail::Busy)) }, None));
    assert!(seen.get());
    assert_eq!(p.names().len(), 1);
}

#[test]
fn a_copy_that_is_not_what_the_till_held_never_gets_a_real_name() {
    let (p, mut s) = place("bad-write");
    made(p.back_up(day(0)));
    fails(&p, &mut s, &|e| matches!(e, BackupFail::Damaged(_) | BackupFail::WrongKey), &|| {
        p.with(
            &|at| {
                if at == Step::Copied {
                    let part = p.names().into_iter().find(|n| n.ends_with(".part")).unwrap();
                    let part = p.to.join(part);
                    let mut b = std::fs::read(&part).unwrap();
                    let n = b.len();
                    b[n / 2] ^= 1;
                    std::fs::write(&part, b).unwrap();
                }
            },
            None,
        )
    });
}

/// A good copy of this till, but of an earlier moment.
#[test]
fn a_whole_file_of_another_moment_is_not_taken_for_the_copy() {
    let (p, mut s) = place("moment");
    let (first, ..) = made(p.back_up(day(0)));
    fails(&p, &mut s, &|e| matches!(e, BackupFail::Damaged(_)), &|| {
        p.with(
            &|at| {
                if at == Step::Copied {
                    let part = p.names().into_iter().find(|n| n.ends_with(".part")).unwrap();
                    std::fs::copy(&first, p.to.join(part)).unwrap();
                }
            },
            None,
        )
    });
}

/// The till is not running, and a crash left bills in the `-wal`.
#[test]
fn bills_left_in_a_wal_by_a_crash_are_in_the_copy_and_the_wal_stays() {
    let (p, mut s) = place("wal");
    sell(&mut s);
    let left = Place { root: p.root.join("left"), dir: p.root.join("left"), to: p.to.clone(), src: KeySource::TestFile(p.root.join("left").join("test.key")) };
    std::fs::create_dir_all(&left.dir).unwrap();
    for f in ["till.db", "till.db-wal", "test.key"] {
        std::fs::copy(p.dir.join(f), left.dir.join(f)).unwrap();
    }
    let before = left.data();
    assert!(before.iter().any(|f| f.0 == "till.db-wal"));
    let (file, moment, _) = made(left.back_up(day(0)));
    assert!(left.data() == before);
    assert_eq!((moment.bills, check(&file, &p.key())), (1, Ok(moment)));
}

#[test]
fn it_runs_on_its_own_thread() {
    let (p, mut s) = place("thread");
    let h = start(p.dir.clone(), p.src.clone(), p.to.clone(), day(0)).unwrap();
    sell(&mut s);
    made(h.join().unwrap());
}

// ---- the keep rule ----

/// The numbers that stay, of copies made in this order on these days (0 = Tuesday 1 December 2026).
fn kept(days: &[i64]) -> Vec<usize> {
    let copies: Vec<CopyName> = days.iter().enumerate().map(|(i, d)| CopyName { number: i as u64 + 1, day: day(*d).unix.div_euclid(86_400) }).collect();
    let stay = keep(&copies);
    // the order they are listed in does not matter
    let mut back: Vec<CopyName> = copies.clone();
    back.reverse();
    let mut again = keep(&back);
    again.reverse();
    assert_eq!(stay, again);
    (0..days.len()).filter(|i| stay[*i]).map(|i| i + 1).collect()
}

#[test]
fn the_keep_rule() {
    let cases: [(&str, Vec<i64>, Vec<usize>); 12] = [
        ("none", vec![], vec![]),
        ("one", vec![0], vec![1]),
        ("six on one day: the last 3", vec![0; 6], vec![4, 5, 6]),
        ("two a day for 3 days: the last 3 and the last of each day", vec![0, 0, 1, 1, 2, 2], vec![2, 4, 5, 6]),
        ("one a day for 30 days", (0..30).collect(), (1..=30).collect()),
        ("one a day for 45 days", (0..45).collect(), (16..=45).collect()),
        ("one a week for 40 weeks: days without a copy do not count", (0..40).map(|w| w * 7).collect(), (11..=40).collect()),
        ("two a day for 30 days: 30 in all, the last 3 and the last of 28 days", (0..60).map(|n| n / 2).collect(), (4..=60).filter(|n| n % 2 == 0 || *n == 59).collect()),
        ("a till not used for a year keeps what it has", vec![0, 1, 366], vec![1, 2, 3]),
        ("clock set back a year: the new copies stay, the newest first of all", vec![0, 1, 2, -365, -365, -365, -365], vec![1, 2, 3, 5, 6, 7]),
        ("clock ran a year ahead once and was put right", vec![0, 365, 0, 0, 0, 1, 1, 1], vec![2, 5, 6, 7, 8]),
        ("clock back by a day at every copy", vec![9, 8, 7, 6, 5, 4, 3, 2, 1, 0], (1..=10).collect()),
    ];
    for (what, days, want) in cases {
        assert_eq!(kept(&days), want, "{what}");
    }
    // whatever the clock did, the newest 3 stay and no more than 30
    let mut x = 12345u64;
    for n in 3..200 {
        let days: Vec<i64> = (0..n)
            .map(|_: usize| {
                x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                (x >> 40) as i64 % 900 - 450
            })
            .collect();
        let k = kept(&days);
        let newest: Vec<usize> = (n - 2..=n).collect();
        assert!(k.ends_with(&newest) && k.len() <= MOST, "{days:?}: {k:?}");
    }
}

#[test]
fn old_copies_are_removed_only_after_a_new_one_is_in_place() {
    let (p, mut s) = place("prune");
    let mut removed = 0;
    for n in 0..40 {
        sell(&mut s);
        removed += made(p.back_up(day(n))).2;
    }
    let left = p.names();
    assert_eq!(left.len() + removed, 40);
    let numbers: Vec<usize> = left.iter().map(|n| n.split('-').nth(3).unwrap().parse().unwrap()).collect();
    assert_eq!(numbers, kept(&(0..40).collect::<Vec<_>>()));
    // a failed backup removes nothing, even when old copies are due
    let extra = file_name(left[0].split('-').nth(2).unwrap(), 1, &day(-300));
    std::fs::copy(p.to.join(&left[0]), p.to.join(&extra)).unwrap();
    p.list_as_made(&extra);
    fails(&p, &mut s, &|e| *e == BackupFail::Stopped, &|| run(&p.dir, &p.src, &p.to, day(40), &Knobs { at: &|_| {}, stop: &|| true, max_pages: &|| None, ..Knobs::NONE }));
    assert!(p.to.join(&extra).exists());
    made(p.back_up(day(40)));
    assert!(!p.to.join(&extra).exists(), "it was due");
}

// ---- real processes ----

/// Not a test: the process that the tests below start and kill. Does nothing in a normal run.
#[test]
fn child_of_the_backup_tests() {
    let Ok(root) = std::env::var("TILL_BACKUP_TEST_DIR").map(PathBuf::from) else { return };
    let (dir, to) = (root.join("data"), root.join("copies"));
    let src = KeySource::TestFile(dir.join("test.key"));
    let say = |line: String| {
        let mut o = std::io::stdout();
        let _ = o.write_all(line.as_bytes()).and_then(|()| o.flush());
    };
    #[cfg(unix)]
    if std::env::var("TILL_BACKUP_TEST_JOB").as_deref() == Ok("lock") {
        use std::os::fd::AsRawFd;
        let f = File::options().read(true).write(true).open(dir.join(DB_FILE)).unwrap();
        // SAFETY: a zeroed plain struct that the call reads and fills.
        let held = unsafe {
            let mut l: libc::flock = std::mem::zeroed();
            l.l_type = libc::F_WRLCK as _;
            // the bytes that every open SQLite connection in WAL mode holds shared
            (l.l_start, l.l_len) = (0x4000_0002, 510);
            assert_eq!(libc::fcntl(f.as_raw_fd(), libc::F_GETLK, &mut l), 0);
            l.l_type != libc::F_UNLCK as libc::c_short
        };
        say(format!("\nHELD {held}\n"));
        return;
    }
    if std::env::var("TILL_BACKUP_TEST_JOB").as_deref() == Ok("sell") {
        let mut s = open_till_store(&dir, &src, 0).unwrap();
        loop {
            let t = Instant::now();
            let n = sell(&mut s);
            say(format!("\nBILL {n} {}\n", t.elapsed().as_millis()));
        }
    }
    let at = |step| {
        say(format!("\nSTEP {step:?}\n"));
        // time to be killed in
        std::thread::sleep(Duration::from_millis(3));
    };
    run(&dir, &src, &to, day(0), &Knobs { at: &at, stop: &|| false, max_pages: &|| None, ..Knobs::NONE }).unwrap();
    say("\nSTEP Done\n".into());
    std::thread::sleep(Duration::from_secs(30));
}

fn start_child(p: &Place, job: &str) -> std::process::Child {
    std::process::Command::new(std::env::current_exe().unwrap())
        .args(["backup::tests::child_of_the_backup_tests", "--exact", "--nocapture"])
        .env("TILL_BACKUP_TEST_DIR", &p.root)
        .env("TILL_BACKUP_TEST_JOB", job)
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap()
}

/// `TILL_KILLS=2000` for a long run.
#[test]
fn killed_at_any_moment_no_real_name_is_ever_torn() {
    let _alone = alone();
    let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(320usize);
    let (p, mut s) = place("kill");
    fatten(&p, 4);
    // enough copies that every backup has one to remove
    for n in 0..4 {
        s.set_setting("k", &format!("first {n}")).unwrap();
        made(p.back_up(day(0)));
    }
    let mut hit = std::collections::BTreeMap::new();
    let mut parts = 0;
    for i in 0..kills {
        s.set_setting("k", &i.to_string()).unwrap();
        let (data, before) = (p.data(), p.names());
        let newest = before.iter().rfind(|n| n.ends_with(".db")).unwrap().clone();
        let mut child = start_child(&p, "copy");
        // kill after the n-th step line, 0 to 3.5 ms later; every 19th after the last one
        let steps = if i % 19 == 18 { usize::MAX - 1 } else { i % 19 };
        let mut last = "Start".to_string();
        let lines = BufReader::new(child.stdout.take().unwrap()).lines();
        for l in lines.map_while(Result::ok).filter(|l| l.starts_with("STEP ")).take(steps + 1) {
            last = l[5..].to_string();
            if last == "Done" {
                break;
            }
        }
        std::thread::sleep(Duration::from_micros((i as u64 * 613) % 3500));
        child.kill().unwrap();
        child.wait().unwrap();
        *hit.entry(last).or_insert(0) += 1;

        assert!(p.data() == data, "kill {i}: the data folder changed");
        let after = p.names();
        assert!(after.contains(&newest), "kill {i}: the newest good copy is gone");
        for n in &after {
            if n.ends_with(".db") {
                check(&p.to.join(n), &p.key()).unwrap_or_else(|e| panic!("kill {i}: {n}: {e:?}"));
            } else {
                assert!(n.ends_with(".db.part"), "kill {i}: {n}");
                parts += 1;
            }
        }
        assert!(after.len() >= 3);
    }
    println!("{kills} kills, after step: {hit:?}; {parts} times a .part was left");
    for step in ["Forcing", "Copying", "Copied", "Flushed", "Checked", "Renamed", "Looking", "Removing"] {
        assert!(hit.get(step).is_some_and(|n| *n > kills / 20), "{step}: {hit:?}");
    }
    assert!(parts > 0);
    // and the next one works
    s.set_setting("k", "last").unwrap();
    made(p.back_up(day(0)));
    // it clears up what the kills left
    assert!(p.names().len() == 3 && p.names().iter().all(|n| n.ends_with(".db")), "{:?}", p.names());
}

/// A save that comes while the disk is told to write must wait for no more than a small piece of the copy.
#[test]
fn a_copy_is_forced_to_the_disk_in_small_pieces() {
    let (p, s) = place("pieces");
    drop(s);
    fatten(&p, 12);
    // how much of the new file is not on the disk yet when a flush begins
    let (there, most, flushes) = (Cell::new(0), Cell::new(0), Cell::new(0));
    let part = || std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "part")).unwrap();
    let at = |step| {
        if matches!(step, Step::Forcing | Step::Copied) {
            let len = std::fs::metadata(part()).unwrap().len();
            most.set(most.get().max(len - there.replace(len)));
            flushes.set(flushes.get() + 1);
        }
    };
    let (file, ..) = made(p.with(&at, None));
    let len = std::fs::metadata(&file).unwrap().len();
    assert!(len > 12_000_000 && there.get() == len, "{len}, seen {}", there.get());
    println!("{len} bytes in {} flushes, at most {} at once", flushes.get(), most.get());
    assert!(most.get() <= 4_500_000, "one flush had {} of {len} bytes to write", most.get());
}

/// A copy that is made while the till sells is a till's own file: put into an empty data folder it opens as the
/// till does, and it has every bill up to one moment, with its lines and its money, as the till has them.
#[test]
fn a_copy_made_while_selling_opens_as_the_tills_own_file() {
    let _alone = alone();
    let (p, s) = place("reopen");
    drop(s);
    fatten(&p, 4);
    let mut child = Seller(start_child(&p, "sell"));
    let mut out = BufReader::new(child.0.stdout.take().unwrap()).lines().map_while(Result::ok).filter(|l| l.starts_with("BILL "));
    out.next().expect("a bill");
    // read on, or the seller would stand still with its pipe full
    let reader = std::thread::spawn(move || out.count());
    // time for bills between the steps
    let slow = |_| std::thread::sleep(Duration::from_millis(15));
    let copies: Vec<_> = (0..5)
        .map(|i| {
            let (file, m, _) = made(p.with(&slow, None));
            // at once: a later backup may let this copy go
            let dir = p.root.join(format!("again-{i}"));
            std::fs::create_dir(&dir).unwrap();
            std::fs::copy(file, dir.join(DB_FILE)).unwrap();
            std::fs::copy(p.dir.join("test.key"), dir.join("test.key")).unwrap();
            (dir, m)
        })
        .collect();
    drop(child);
    reader.join().unwrap();
    let sold = open_till_store(&p.dir, &p.src, 0).unwrap();
    let rows = |s: &SqlStore, most: i64| -> Vec<String> {
        [
            "SELECT number || ' ' || total || ' ' || tax FROM bills WHERE n <= ?1 ORDER BY n",
            "SELECT b.number || ' ' || l.name || ' ' || l.qty_milli || ' ' || l.amount FROM bill_lines l JOIN bills b ON b.id = l.bill_id WHERE b.n <= ?1 ORDER BY b.n, l.line_no",
            "SELECT b.number || ' ' || y.method || ' ' || y.amount FROM bill_payments y JOIN bills b ON b.id = y.bill_id WHERE b.n <= ?1 ORDER BY b.n, y.n",
        ]
        .iter()
        .flat_map(|q| s.conn().prepare(q).unwrap().query_map([most], |r| r.get(0)).unwrap().collect::<rusqlite::Result<Vec<String>>>().unwrap())
        .collect()
    };
    let all: i64 = sold.conn().query_row("SELECT COUNT(*) FROM bills", [], |r| r.get(0)).unwrap();
    for (i, (dir, m)) in copies.iter().enumerate() {
        let src = KeySource::TestFile(dir.join("test.key"));
        let mut again = open_till_store(dir, &src, 0).unwrap_or_else(|e| panic!("copy {i}: {e:?}"));
        let got = rows(&again, i64::MAX);
        assert_eq!(got.len() as i64, m.bills * 3, "copy {i}: a bill, its line and its payment each");
        assert!(got == rows(&sold, m.bills), "copy {i}: other bills than the till's first {}", m.bills);
        assert!(m.bills < all, "copy {i}: nothing was sold after it began");
        // and it sells on from there
        assert_eq!(number(&sell(&mut again)), m.bills + 1, "copy {i}");
    }
}

/// Something on the disk: when it began and how long it took.
type Took = (Instant, Duration);

/// How long both went on at the same time.
fn both(a: Took, b: Took) -> Duration {
    (a.0 + a.1).min(b.0 + b.1).saturating_duration_since(a.0.max(b.0))
}

/// A save that takes this long is a fault.
const TOO_SLOW: Duration = Duration::from_millis(3_000);

/// What a red run means, by its saves that took too long. The machine's disk is an excuse for a save only when the
/// probe stood still for at least half of it and no copy was being forced to the disk: the copy's own forcing keeps
/// the disk busy too, and then the probe is slow because of the till. One save without the excuse is enough.
///
/// It is a hint, not proof, either way. A stuck machine whose save touches a forced copy for 1 ms reads as the till's
/// fault: that is the safe side. And "forced" is only the flushes of the copy itself, each piece and the rest: the backup also forces its
/// list file and, on Mac and Linux, the folder; the system may write out a copy by itself while it is being made; and
/// a save that itself forced far more than it should would hold up the probe too.
fn meaning(saves: &[Took], forced: &[Took], disk: &[Took]) -> &'static str {
    let slow = || saves.iter().filter(|s| s.1 >= TOO_SLOW);
    if slow().any(|s| forced.iter().any(|f| !both(*s, *f).is_zero())) {
        "THE TILL'S FAULT: it waited while a copy was forced to the disk (the probe is no excuse then)"
    } else if slow().any(|s| disk.iter().all(|d| both(*s, *d) < s.1 / 2)) {
        "THE TILL'S FAULT: it waited while the disk was moving"
    } else {
        "may be excused: the disk stood still for another file too, and not during the recorded flush of a copy. Look at what ran beside it and at the save itself; do not just run it again"
    }
}

#[test]
fn a_slow_save_is_excused_only_by_a_disk_that_the_copy_did_not_keep_busy() {
    let t = Instant::now();
    let took = |from: u64, ms: u64| (t + Duration::from_millis(from), Duration::from_millis(ms));
    let save = [took(0, 5), took(1_000, 4_000)];
    let stuck = [took(990, 5), took(1_100, 3_800)];
    assert!(meaning(&save, &[], &stuck).starts_with("may be excused"));
    // the copy was forced at some time in it: also when the probe was as slow
    assert!(meaning(&save, &[took(4_900, 200)], &stuck).contains("forced to the disk"));
    // forced at another time
    assert!(meaning(&save, &[took(5_100, 900)], &stuck).starts_with("may be excused"));
    // a long write of the probe that only touches the save, and many short ones
    assert!(meaning(&save, &[], &[took(4_999, 9_000)]).contains("the disk was moving"));
    assert!(meaning(&save, &[], &[1_000, 2_000, 3_000, 4_000].map(|n| took(n, 900))).contains("the disk was moving"));
    // two slow ones, an excuse for one of them only
    assert!(meaning(&[save[1], took(20_000, 3_000)], &[], &stuck).contains("the disk was moving"));
}

/// The process that sells, ended also when an assertion fails: it would go on selling beside the tests after it.
struct Seller(std::process::Child);

impl Drop for Seller {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Writes 4 KB to a small file of its own beside the till's and forces it to the disk, again and again until it
/// is stopped. A disk that is stuck shows here too, so a slow save can be told from a till that waits for itself.
struct DiskProbe {
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    seen: Option<std::thread::JoinHandle<Vec<Took>>>,
}

impl DiskProbe {
    fn start(file: PathBuf) -> DiskProbe {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let asked = stop.clone();
        let seen = std::thread::spawn(move || {
            let mut f = File::create(file).unwrap();
            let mut seen = Vec::new();
            while !asked.load(std::sync::atomic::Ordering::Relaxed) {
                let t = Instant::now();
                f.write_all(&[7; 4096]).and_then(|()| f.sync_all()).unwrap();
                seen.push((t, t.elapsed()));
                std::thread::sleep(Duration::from_millis(50));
            }
            seen
        });
        DiskProbe { stop, seen: Some(seen) }
    }
    fn stop(mut self) -> Vec<Took> {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        self.seen.take().unwrap().join().unwrap()
    }
}

/// Also when an assertion fails before `stop`: it would go on writing beside the tests after it.
impl Drop for DiskProbe {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        if let Some(seen) = self.seen.take() {
            let _ = seen.join();
        }
    }
}

#[test]
fn while_another_process_makes_bills_a_copy_is_one_fixed_moment() {
    let _alone = alone();
    let (p, s) = place("writer");
    drop(s);
    fatten(&p, 4);
    let mut child = Seller(start_child(&p, "sell"));
    let out = BufReader::new(child.0.stdout.take().unwrap());
    let disk = DiskProbe::start(p.root.join("probe"));
    let (tx, rx) = std::sync::mpsc::channel::<(i64, u64, Instant)>();
    let reader = std::thread::spawn(move || {
        for l in out.lines().map_while(Result::ok).filter(|l| l.starts_with("BILL ")) {
            let f: Vec<&str> = l.split(' ').collect();
            let _ = tx.send((number(f[1]), f[2].parse().unwrap(), Instant::now()));
        }
    });
    let first = rx.recv_timeout(Duration::from_secs(30)).unwrap();
    let mut all = vec![first];
    let mut before = 0;
    // copies during which the till went on to a later bill
    let mut later = 0;
    // from the moment a copy is written until all of it is on the disk
    let forced = std::cell::RefCell::new(Vec::<Took>::new());
    for i in 0..25 {
        let written = Cell::new(None);
        let at = |step| {
            if let (Step::Flushed | Step::Copying, Some(t)) = (step, written.take()) {
                forced.borrow_mut().push((t, t.elapsed()));
            }
            std::thread::sleep(Duration::from_millis(15));
            if matches!(step, Step::Forcing | Step::Copied) {
                written.set(Some(Instant::now()));
            }
        };
        // slowed down, so that many bills are saved during every copy
        let (_, m, _) = made(p.with(&at, None));
        let got: Vec<_> = rx.try_iter().collect();
        assert_eq!(number(m.last_bill.as_deref().unwrap()), m.bills, "copy {i}");
        assert!(m.bills > before, "copy {i}");
        later += usize::from(got.last().is_some_and(|b| b.0 > m.bills));
        before = m.bills;
        all.extend(got);
    }
    drop(child);
    reader.join().unwrap();
    // not every single one: on a slow disk a bill can take as long as the end of a copy
    assert!(later > 12, "only during {later} of 25 copies was a later bill saved: they waited");
    let (disk, forced) = (disk.stop(), forced.into_inner());
    // a bill is heard of when its save is over
    let saves: Vec<Took> = all.iter().map(|b| (Duration::from_millis(b.1), b.2)).map(|(took, end)| (end - took, took)).collect();
    let ms = |t: Option<Duration>| t.unwrap_or_default().as_millis();
    let longest = saves.iter().copied().max_by_key(|s| s.1).unwrap();
    let slowest = ms(Some(longest.1));
    let of = |during: bool| ms(saves.iter().filter(|s| forced.iter().any(|f| !both(**s, *f).is_zero()) == during).map(|s| s.1).max());
    let said = format!(
        "slowest save {slowest} ms (limit 3000); 4 KB of another file waited for the disk up to {} ms of it and {} ms at any time; slowest save while a copy was forced to the disk {} ms, else {} ms",
        ms(disk.iter().map(|d| both(*d, longest)).max()),
        ms(disk.iter().map(|d| d.1).max()),
        of(true),
        of(false),
    );
    // written past the test's capture, so a run that passes shows how close it was
    let _ = writeln!(std::io::stderr(), "backup: {} bills during 25 copies, a later one during {later}, {said}", all.len());
    assert!(longest.1 < TOO_SLOW, "a save waited. {}. {said}", meaning(&saves, &forced, &disk));
    for n in p.names() {
        let m = check(&p.to.join(n), &p.key()).unwrap();
        assert_eq!(number(m.last_bill.as_deref().unwrap()), m.bills);
    }
}

/// The running number at the end of a bill number.
pub(crate) fn number(bill: &str) -> i64 {
    let digits = bill.len() - bill.bytes().rev().take_while(|b| b.is_ascii_digit()).count();
    bill[digits..].parse().unwrap()
}

/// `cargo test --release -p bookledger-store big_file -- --ignored --nocapture`
#[test]
#[ignore = "a measurement, about 300 MB"]
fn big_file_timing() {
    let (p, mut s) = place("big");
    sell(&mut s);
    let c = Connection::open(p.dir.join(DB_FILE)).unwrap();
    with_key(&c, &p.key(), "").unwrap();
    let columns: Vec<String> = c.prepare("SELECT name FROM pragma_table_info('bill_lines') WHERE name <> 'bill_id'").unwrap().query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect();
    let columns = columns.join(", ");
    c.execute_batch(&format!(
        "PRAGMA foreign_keys = OFF; BEGIN;
         WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3400000)
         INSERT INTO bill_lines (bill_id, {columns}) SELECT 'x' || i, {columns}
         FROM n, (SELECT * FROM bill_lines LIMIT 1);
         COMMIT; PRAGMA wal_checkpoint(TRUNCATE);"
    ))
    .unwrap();
    drop(c);
    let t = Instant::now();
    let last = Cell::new(Duration::ZERO);
    let (file, ..) = made(p.with(&|at| if !matches!(at, Step::Forcing | Step::Copying) { println!("{at:?} at {:?}", t.elapsed()); last.set(t.elapsed()) }, None));
    println!("{} MB: whole backup {:?}", std::fs::metadata(&file).unwrap().len() / 1_000_000, t.elapsed());
    let t = Instant::now();
    check(&file, &p.key()).unwrap();
    println!("check alone {:?}", t.elapsed());
    let t = Instant::now();
    assert!(matches!(p.back_up(day(0)), Ok(Outcome::Unchanged { .. })));
    println!("nothing changed {:?}", t.elapsed());
}

// ---- copies that do not count, and the till's own files ----

pub(crate) fn damage(copy: &Path) {
    let mut b = std::fs::read(copy).unwrap();
    let at = b.len() / 2;
    b[at] ^= 1;
    std::fs::write(copy, b).unwrap();
}

#[test]
fn a_bad_copy_counts_for_nothing_and_a_good_one_stays_in_its_place() {
    let (p, mut s) = place("bad");
    for _ in 0..3 {
        sell(&mut s);
        made(p.back_up(day(0)));
    }
    let names = p.names();
    // the newest is bad: "nothing changed" cannot lean on it
    damage(&p.to.join(&names[2]));
    let Ok(Outcome::Made { bad, removed: 0, .. }) = p.back_up(day(0)) else { panic!("no copy") };
    assert_eq!(bad, [std::fs::canonicalize(p.to.join(&names[2])).unwrap()]);
    // copy 5: the last 3 good ones are 5, 4 and 2. Without the check it would be 5, 4, 3.
    sell(&mut s);
    let Ok(Outcome::Made { bad, removed: 1, .. }) = p.back_up(day(0)) else { panic!("no copy") };
    assert_eq!(bad, [std::fs::canonicalize(p.to.join(&names[2])).unwrap()]);
    let left = p.names();
    assert!(!left.contains(&names[0]) && left[..2] == names[1..] && left.len() == 4, "{left:?}");
    // nothing changed since the newest good one, though a newer bad one is there
    damage(&p.to.join(&left[3]));
    let good = made(p.back_up(day(0))).0;
    let name = good.file_name().unwrap().to_str().unwrap();
    let newer = file_name(&name[PREFIX.len()..PREFIX.len() + 8], 500, &day(0));
    std::fs::write(p.to.join(&newer), "x").unwrap();
    p.list_as_made(&newer);
    assert!(matches!(p.back_up(day(0)), Ok(Outcome::Unchanged { file, .. }) if file == good));
}

/// Only bad copies: a new one is made and nothing is removed.
#[test]
fn bad_copies_never_push_the_only_good_one_out() {
    let (p, mut s) = place("all-bad");
    sell(&mut s);
    let only = made(p.back_up(day(0))).0;
    let text = std::fs::read(&only).unwrap();
    let till = only.file_name().unwrap().to_str().unwrap()[PREFIX.len()..PREFIX.len() + 8].to_string();
    for n in 2..20 {
        let name = file_name(&till, n, &day(n as i64));
        std::fs::write(p.to.join(&name), &text[..text.len() / 2]).unwrap();
        p.list_as_made(&name);
    }
    sell(&mut s);
    made(p.back_up(day(20)));
    assert!(check(&only, &p.key()).is_ok());
}

#[test]
fn a_full_disk_says_so_and_the_last_good_copy_is_known() {
    let (p, mut s) = place("full-state");
    let good = || last_good(&p.dir, &p.src, &p.to);
    assert_eq!(good(), Ok(None));
    sell(&mut s);
    let (first, m, _) = made(p.back_up(day(0)));
    sell(&mut s);
    let (second, ..) = made(p.back_up(day(1)));
    damage(&second);
    sell(&mut s);
    // the damaged one goes, in vain; the good one never
    for want in [BackupFail::StillFull { removed: 1 }, BackupFail::Full] {
        let e = p.with(&|_| {}, Some(3)).unwrap_err();
        assert_eq!(e, want);
        assert!(e.to_string().contains("backups have stopped"));
    }
    let before = p.names();
    assert_eq!(good(), Ok(Some((std::fs::canonicalize(first).unwrap(), m))));
    assert_eq!(p.names(), before);
    for kind in [std::io::ErrorKind::StorageFull, std::io::ErrorKind::QuotaExceeded] {
        assert_eq!(io(&p.to, kind.into()), BackupFail::Full);
    }
}

#[test]
fn an_absurd_running_number_stops_nothing() {
    let (p, mut s) = place("absurd");
    let (first, ..) = made(p.back_up(day(0)));
    let till = first.file_name().unwrap().to_str().unwrap()[PREFIX.len()..PREFIX.len() + 8].to_string();
    let absurd: Vec<String> = [99_999_999, 999_999_999_999_999_999, u64::MAX].iter().map(|n| file_name(&till, *n, &day(0))).collect();
    for name in &absurd {
        std::fs::write(p.to.join(name), "x").unwrap();
        // in the list too: the worst case
        p.list_as_made(name);
    }
    assert!(matches!(p.back_up(day(0)), Ok(Outcome::Unchanged { .. })));
    for n in 0..5 {
        s.set_setting("k", &n.to_string()).unwrap();
        made(p.back_up(day(0)));
    }
    let names = p.names();
    assert!(absurd.iter().all(|a| names.contains(a)));
    let ours: Vec<u64> = names.iter().filter(|n| !absurd.contains(n)).filter_map(|n| parse_name(n, &till)).map(|n| n.number).collect();
    assert_eq!(ours, [4, 5, 6]);
}

/// On macOS and Linux, closing any handle on till.db drops the locks of the whole process.
#[cfg(unix)]
#[test]
fn a_backup_does_not_drop_the_running_tills_file_lock() {
    let (p, mut s) = place("lock");
    sell(&mut s);
    let held = || {
        let out = start_child(&p, "lock").wait_with_output().unwrap();
        let text = String::from_utf8_lossy(&out.stdout).into_owned();
        assert!(text.contains("HELD "), "{text}");
        text.contains("HELD true")
    };
    assert!(held(), "before");
    made(p.back_up(day(0)));
    assert!(matches!(p.back_up(day(0)), Ok(Outcome::Unchanged { .. })));
    assert!(held(), "after a backup");
    drop(open_till_store(&p.dir, &p.src, 0).unwrap());
    assert!(held(), "after a second connection came and went");
    drop(s);
    assert!(!held(), "the check itself works");
}

/// The same folder by a path that `canonicalize` keeps as it is.
#[cfg(target_os = "macos")]
#[test]
fn the_tills_own_folder_is_seen_through_the_data_volume_alias() {
    let (p, _s) = place("alias");
    let real = std::fs::canonicalize(&p.dir).unwrap();
    std::fs::create_dir_all(p.dir.join("sub")).unwrap();
    for to in [real.clone(), real.join("sub")] {
        let alias = Path::new("/System/Volumes/Data").join(to.strip_prefix("/").unwrap());
        assert!(!std::fs::canonicalize(&alias).unwrap().starts_with(&real), "no alias to test with");
        assert!(matches!(back_up(&p.dir, &p.src, &alias, day(0)), Err(BackupFail::Target(_))), "{}", alias.display());
    }
}

/// Not a check: `cargo test --release -p bookledger-store save_times -- --ignored --nocapture`.
#[test]
#[ignore = "a measurement"]
fn save_times_beside_backups_without_a_break() {
    let (p, mut s) = place("times");
    fatten(&p, 20);
    for backups in [false, true] {
        let stop = std::sync::atomic::AtomicBool::new(false);
        let copies = std::sync::atomic::AtomicUsize::new(0);
        let mut us: Vec<u128> = Vec::new();
        std::thread::scope(|t| {
            let p = &p;
            let (stop, copies) = (&stop, &copies);
            if backups {
                t.spawn(move || {
                    while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                        made(p.back_up(day(0)));
                        copies.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    }
                });
            }
            for _ in 0..4_000 {
                let t0 = Instant::now();
                sell(&mut s);
                us.push(t0.elapsed().as_micros());
                std::thread::sleep(Duration::from_micros(300));
            }
            stop.store(true, std::sync::atomic::Ordering::Relaxed);
        });
        us.sort_unstable();
        println!("backups: {backups} ({} copies): save median {} us, 95% {}, 99% {}, longest {}", copies.into_inner(), us[2_000], us[3_800], us[3_960], us[3_999]);
    }
}

// ---- a list file that is lost or damaged ----


#[test]
fn a_lost_or_damaged_list_is_mended_from_the_good_copies() {
    let _alone = alone();
    let (p, mut s) = place("list");
    for n in 0..5 {
        sell(&mut s);
        made(p.back_up(day(n)));
    }
    let list_file = std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap();
    let list = std::fs::read(&list_file).unwrap();
    let names = p.names();
    // a file with an exact name that is no copy, and one that is damaged
    let till = names[0].split('-').nth(2).unwrap().to_string();
    let foreign = p.to.join(file_name(&till, 90, &day(9)));
    std::fs::write(&foreign, "not a copy").unwrap();
    damage(&p.to.join(&names[1]));
    let numbers = || copies(&p.dir, &p.src, &p.to, false).unwrap().iter().map(|c| c.number).collect::<Vec<_>>();
    assert_eq!(numbers(), [5, 4, 3, 2, 1]);

    let cut = list[..list.len() - 9].to_vec();
    let gone = [&list[..], format!("\n{}\n", file_name(&till, 7, &day(7))).as_bytes()].concat();
    let cases: [(&str, Option<Vec<u8>>, Vec<u64>); 5] = [
        ("lost", None, vec![5, 4, 3, 1]),
        ("empty", Some(vec![]), vec![5, 4, 3, 1]),
        ("zeroed", Some(vec![0; list.len()]), vec![5, 4, 3, 1]),
        ("last line cut", Some(cut), vec![5, 4, 3, 2, 1]),
        ("names a file that is gone", Some(gone), vec![5, 4, 3, 2, 1]),
    ];
    for (what, text, want) in cases {
        let put = || match &text {
            None => std::fs::remove_file(&list_file).unwrap(),
            Some(t) => std::fs::write(&list_file, t).unwrap(),
        };
        put();
        // only looking changes nothing
        assert_eq!(numbers(), want, "{what}");
        let (last, m) = last_good(&p.dir, &p.src, &p.to).unwrap().unwrap();
        assert!(last.ends_with(&names[4]) && m.bills == 5, "{what}");
        assert_eq!(std::fs::read(&list_file).ok(), text, "{what}");
        // a backup mends it, and still knows that nothing is new
        assert!(matches!(p.back_up(day(5)), Ok(Outcome::Unchanged { .. })), "{what}");
        let now = std::fs::read_to_string(&list_file).map(|t| t.replace('\0', "")).unwrap();
        for n in &want {
            assert!(now.lines().any(|l| l == names[*n as usize - 1]), "{what}: {n}");
        }
        assert!(!now.contains("-000090-"), "{what}");
        assert_eq!(numbers(), want, "{what}");
        assert_eq!(std::fs::read(&foreign).unwrap(), b"not a copy");
        std::fs::write(&list_file, &list).unwrap();
    }
}

/// The Tester's case: 35 days, the list lost on the way. The keep rule goes on.
#[test]
fn copies_from_before_a_lost_list_are_still_let_go_in_time() {
    let _alone = alone();
    let (p, mut s) = place("list-keep");
    for n in 0..35 {
        if n == 20 {
            let list_file = std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap();
            std::fs::remove_file(list_file).unwrap();
        }
        sell(&mut s);
        made(p.back_up(day(n)));
    }
    assert_eq!(p.names().len(), MOST);
    assert_eq!(copies(&p.dir, &p.src, &p.to, true).unwrap().iter().map(|c| c.number).collect::<Vec<_>>(), (6..=35).rev().collect::<Vec<_>>());
}

// ---- a drive too small for all copies ----

impl Place {
    /// A backup to a drive that has room for `drive` bytes of copies in all.
    fn small(&self, drive: &dyn Fn() -> u64, n: i64) -> Result<Outcome, BackupFail> {
        let left = || {
            let used: u64 = std::fs::read_dir(&self.to).unwrap().map(|e| e.unwrap()).filter(|e| e.path().extension().is_some_and(|x| x == "db")).map(|e| e.metadata().unwrap().len()).sum();
            Some((drive().saturating_sub(used) / 4096).max(1) as u32)
        };
        run(&self.dir, &self.src, &self.to, day(n), &Knobs { at: &|_| {}, stop: &|| false, max_pages: &left, ..Knobs::NONE })
    }
}

#[test]
fn a_drive_too_small_for_all_copies_gives_up_the_oldest_and_says_so() {
    let _alone = alone();
    let (p, mut s) = place("small");
    sell(&mut s);
    let one = std::fs::metadata(made(p.back_up(day(0))).0).unwrap().len();
    // room for about four and a half
    let drive = one * 9 / 2;
    let mut gave = 0;
    for n in 1..12 {
        sell(&mut s);
        let Ok(Outcome::Made { made_room, removed: 0, .. }) = p.small(&|| drive, n) else { panic!("day {n}") };
        gave += made_room;
        let there = copies(&p.dir, &p.src, &p.to, true).unwrap();
        assert!(there.iter().all(|c| c.state.is_ok()) && there[0].number == n as u64 + 1, "day {n}");
        assert_eq!(there.len(), 4.min(n as usize + 1), "day {n}");
    }
    assert_eq!(gave, 8);

    // a damaged one goes in place of a good one: the oldest, and one that was read already
    let names = p.names();
    damage(&p.to.join(&names[0]));
    sell(&mut s);
    let Ok(Outcome::Made { made_room: 0, bad_removed: 1, .. }) = p.small(&|| drive, 12) else { panic!() };
    assert_eq!(p.names()[..3], names[1..]);
    let names = p.names();
    damage(&p.to.join(&names[3]));
    sell(&mut s);
    let Ok(Outcome::Made { made_room: 0, bad_removed: 1, .. }) = p.small(&|| drive, 13) else { panic!() };
    assert_eq!(p.names()[..3], names[..3]);

    // other files have taken the drive: not even all old copies would make room, so none goes
    fatten(&p, 2);
    let before = p.names();
    assert_eq!(p.small(&|| 0, 14), Err(BackupFail::Full));
    assert_eq!(p.names(), before);
}

#[test]
fn the_newest_good_copy_is_never_given_up_for_room() {
    let _alone = alone();
    let (p, mut s) = place("small-one");
    let mut one = 0;
    for n in 0..3 {
        sell(&mut s);
        one = std::fs::metadata(made(p.back_up(day(n))).0).unwrap().len();
    }
    // The two newest are bad: only the first may be counted on. One could only not be read, or
    // is a newer till's: that is no reason to remove it.
    let names = p.names();
    damage(&p.to.join(&names[1]));
    let c = Connection::open(p.to.join(&names[2])).unwrap();
    with_key(&c, &p.key(), "").unwrap();
    c.execute_batch("PRAGMA journal_mode = DELETE").unwrap();
    c.execute_batch("UPDATE schema_migrations SET version = 9999 WHERE version = (SELECT MAX(version) FROM schema_migrations)").unwrap();
    drop(c);
    assert!(matches!(check(&p.to.join(&names[2]), &p.key()), Err(BackupFail::Newer { .. })));
    sell(&mut s);
    made(p.small(&|| one * 7 / 2, 3));
    assert!(p.names().len() == 3 && p.names()[0] == names[0] && p.names()[1] == names[2], "{:?}", p.names());
    std::fs::remove_file(p.to.join(&p.names()[2])).unwrap();
    assert_eq!(p.small(&|| one * 2, 4), Err(BackupFail::Full));
    assert_eq!(p.names(), [&names[0][..], &names[2]]);
    // one good copy and no room for a second
    std::fs::remove_file(p.to.join(&names[2])).unwrap();
    assert_eq!(p.small(&|| one * 3 / 2, 4), Err(BackupFail::Full));
    assert_eq!(p.names(), names[..1]);
}

/// Something else takes the room as soon as it is there.
#[test]
fn it_stops_giving_up_copies_when_that_makes_no_room() {
    let _alone = alone();
    let (p, mut s) = place("small-taken");
    for n in 0..6 {
        sell(&mut s);
        made(p.back_up(day(n)));
    }
    let before = p.names();
    sell(&mut s);
    let e = run(&p.dir, &p.src, &p.to, day(6), &Knobs { at: &|_| {}, stop: &|| false, max_pages: &|| Some(3), ..Knobs::NONE });
    assert_eq!(e, Err(BackupFail::StillFull { removed: 1 }));
    assert_eq!(p.names(), before[1..]);
}

// ---- what the full check sees ----

#[test]
fn a_copy_cut_by_less_than_a_page_or_with_something_added_is_not_good() {
    let (p, mut s) = place("tail");
    sell(&mut s);
    let first = made(p.back_up(day(0))).0;
    sell(&mut s);
    let second = made(p.back_up(day(1))).0;
    let whole = std::fs::read(&second).unwrap();
    let list_file = std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap();
    for (what, bytes) in [
        ("one byte cut", whole[..whole.len() - 1].to_vec()),
        ("half a page cut", whole[..whole.len() - 2048].to_vec()),
        ("one byte added", [&whole[..], &[7]].concat()),
        ("a page of zeros added", [&whole[..], &[0; 4096]].concat()),
        ("a page of its own added", [&whole[..], &whole[..4096]].concat()),
    ] {
        std::fs::write(&second, bytes).unwrap();
        assert!(matches!(check(&second, &p.key()), Err(BackupFail::Damaged(_))), "{what}: {:?}", check(&second, &p.key()));
        assert!(last_good(&p.dir, &p.src, &p.to).unwrap().unwrap().0.ends_with(first.file_name().unwrap()), "{what}");
        // nor does it come back into a lost list
        let list = std::fs::read(&list_file).unwrap();
        std::fs::remove_file(&list_file).unwrap();
        assert_eq!(copies(&p.dir, &p.src, &p.to, false).unwrap().iter().map(|c| c.number).collect::<Vec<_>>(), [1], "{what}");
        std::fs::write(&list_file, list).unwrap();
    }
}

fn list_file(p: &Place) -> PathBuf {
    std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap()
}

/// The Tester's case: 70 of 83 such copies passed every other check.
#[test]
fn a_page_of_an_older_copy_in_the_place_of_the_same_page_is_seen() {
    let (p, mut s) = place("swapped");
    sell(&mut s);
    let old = std::fs::read(made(p.back_up(day(0))).0).unwrap();
    sell(&mut s);
    let (file, ..) = made(p.back_up(day(1)));
    let new = std::fs::read(&file).unwrap();
    let (mut tried, mut passed_before) = (0, 0);
    for at in (0..new.len().min(old.len())).step_by(4096).filter(|&at| new[at..at + 4096] != old[at..at + 4096]) {
        let mut b = new.clone();
        b[at..at + 4096].copy_from_slice(&old[at..at + 4096]);
        std::fs::write(&file, b).unwrap();
        tried += 1;
        passed_before += usize::from(full_check(&file, &p.key()).is_ok());
        assert!(matches!(check(&file, &p.key()), Err(BackupFail::Damaged(_))), "page {}", at / 4096);
    }
    println!("{tried} pages; without the digest {passed_before} are not seen");
    assert!(passed_before > 0, "this test proves nothing now");
    // a whole older copy under the newer one's name
    std::fs::write(&file, &old).unwrap();
    assert!(full_check(&file, &p.key()).is_ok());
    assert!(matches!(check(&file, &p.key()), Err(BackupFail::Damaged(_))));
    std::fs::write(&file, &new).unwrap();
    assert!(check(&file, &p.key()).is_ok());
}

/// A list from an older till, and one that is damaged itself: the copy gets the full check.
#[test]
fn a_digest_that_is_missing_or_damaged_never_speaks_against_a_good_copy() {
    let (p, mut s) = place("digest-lines");
    sell(&mut s);
    let (file, ..) = made(p.back_up(day(0)));
    let name = text_name(&file).to_string();
    let text = std::fs::read_to_string(list_file(&p)).unwrap();
    let line = text.lines().find(|l| l.starts_with(&format!("{name} "))).unwrap().to_string();
    let digest = || copies(&p.dir, &p.src, &p.to, false).unwrap()[0].digest;
    assert!(digest());
    // every place in the line with another letter, and every shorter line
    for at in name.len() + 1..line.len() {
        let mut other = line.clone().into_bytes();
        other[at] = if other[at] == b'0' { b'1' } else { b'0' };
        for l in [String::from_utf8(other).unwrap(), line[..at].to_string()] {
            std::fs::write(list_file(&p), text.replace(&line, &l)).unwrap();
            assert!(!digest() && check(&file, &p.key()).is_ok(), "{l}");
        }
    }
    // as an older till writes it
    std::fs::write(list_file(&p), format!("{name}\n")).unwrap();
    assert!(!digest() && check(&file, &p.key()).is_ok());
    assert!(matches!(p.back_up(day(1)), Ok(Outcome::Unchanged { .. })));
    // and the next copy has one again
    sell(&mut s);
    made(p.back_up(day(1)));
    assert_eq!(copies(&p.dir, &p.src, &p.to, false).unwrap().iter().map(|c| c.digest).collect::<Vec<_>>(), [true, false]);
}

#[test]
#[ignore = "a measurement, about 2.5 GB"]
fn an_evening_with_thirty_big_copies() {
    let (p, mut s) = place("evening");
    fatten(&p, 70);
    for n in 0..34 {
        sell(&mut s);
        let t = Instant::now();
        let at = Cell::new(Duration::ZERO);
        made(run(&p.dir, &p.src, &p.to, day(n), &Knobs { at: &|step| if step == Step::Renamed { at.set(t.elapsed()) }, ..Knobs::NONE }));
        if n > 29 {
            println!("day {n}: {:?}, of it the old copies after the new one {:?}", t.elapsed(), t.elapsed() - at.get());
        }
    }
}

/// With 30 copies there, how many old ones an evening reads.
#[test]
fn an_evening_reads_few_of_the_old_copies_and_nine_evenings_read_all() {
    let _alone = alone();
    let (p, mut s) = place("turns");
    for n in 0..30 {
        sell(&mut s);
        made(p.back_up(day(n)));
    }
    let mut all = Vec::new();
    for n in 30..39 {
        sell(&mut s);
        let looked = Cell::new(0);
        made(run(&p.dir, &p.src, &p.to, day(n), &Knobs { at: &|at| looked.set(looked.get() + usize::from(at == Step::Looking)), ..Knobs::NONE }));
        all.push(looked.get());
    }
    println!("old copies read each evening: {all:?}");
    assert!(all.iter().all(|n| *n <= LAST + 4), "{all:?}");
}

/// The room that deleted rows leave is in the file, but no table uses it.
#[test]
fn damage_in_a_page_that_nothing_uses_is_seen_too() {
    let (p, _s) = place("unused");
    fatten(&p, 2);
    let c = Connection::open(p.dir.join(DB_FILE)).unwrap();
    with_key(&c, &p.key(), "").unwrap();
    let table: String = c.query_row("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY rowid DESC LIMIT 1", [], |r| r.get(0)).unwrap();
    c.execute_batch(&format!("DROP TABLE \"{table}\"")).unwrap();
    let (free, pages): (i64, i64) = c.query_row("SELECT freelist_count, page_count FROM pragma_freelist_count, pragma_page_count", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    assert!(free > 100, "{table}: {free} of {pages}");
    drop(c);
    let (file, ..) = made(p.back_up(day(0)));
    let good = std::fs::read(&file).unwrap();
    let missed: Vec<usize> = (0..good.len() / 4096).filter(|page| {
        let mut b = good.clone();
        b[page * 4096 + 100] ^= 1;
        std::fs::write(&file, b).unwrap();
        check(&file, &p.key()).is_ok()
    }).collect();
    assert!(missed.is_empty(), "{} of {pages} pages, {free} are unused: {missed:?}", missed.len());
}

// ---- left over when the drive was pulled out, and the list lost with it ----

#[test]
fn a_part_that_is_in_no_list_is_removed_if_it_can_be_told_as_ours() {
    let (p, mut s) = place("part");
    sell(&mut s);
    let first = made(p.back_up(day(0))).0;
    let whole = std::fs::read(&first).unwrap();
    let till = first.file_name().unwrap().to_str().unwrap().split('-').nth(2).unwrap().to_string();
    let put = |n: u64, bytes: &[u8]| {
        let f = p.to.join(format!("{}.part", file_name(&till, n, &day(1))));
        std::fs::write(&f, bytes).unwrap();
        f
    };
    let ours = [put(2, &whole[..whole.len() / 2]), put(3, &[]), put(4, &[0; 9000]), put(5, &whole[..16]), put(6, &[0; 5])];
    // One byte can by chance be the first of the salt, which is a new one in each run.
    let other = if whole[0] == b'x' { b"y" } else { b"x" };
    let not_ours = [put(7, b"something that somebody put here"), put(8, other)];
    for go in ["tidy", "backup"] {
        for (f, n) in ours.iter().zip(2..) {
            std::fs::write(f, if n == 3 { &[][..] } else { &whole[..5000] }).unwrap();
        }
        let list = std::fs::read_dir(&p.to).unwrap().map(|e| e.unwrap().path()).find(|f| f.extension().is_some_and(|x| x == "made")).unwrap();
        std::fs::remove_file(list).unwrap();
        if go == "tidy" {
            tidy(&p.dir, &p.src, &p.to, day(0), &Knobs { at: &|_| {}, stop: &|| false, max_pages: &|| None, ..Knobs::NONE }).unwrap();
        } else {
            sell(&mut s);
            made(p.back_up(day(1)));
        }
        assert!(ours.iter().all(|f| !f.exists()), "{go}: {:?}", p.names());
        assert!(not_ours.iter().all(|f| f.exists()), "{go}");
    }
}

// ---- a full drive with damaged copies ----

#[test]
fn on_a_full_drive_damaged_copies_go_too() {
    let _alone = alone();
    let (p, mut s) = place("small-bad");
    let mut one = 0;
    for n in 0..4 {
        sell(&mut s);
        one = std::fs::metadata(made(p.back_up(day(n))).0).unwrap().len();
    }
    let names = p.names();
    // only the second is good
    for n in [0, 2, 3] {
        damage(&p.to.join(&names[n]));
    }
    let good = || p.names().iter().filter(|n| check(&p.to.join(n), &p.key()).is_ok()).count();
    for n in 4..12 {
        sell(&mut s);
        let r = p.small(&|| one * 9 / 2, n);
        assert!(matches!(r, Ok(Outcome::Made { .. })), "day {n}: {r:?}");
        assert!(good() >= 2, "day {n}");
    }
    assert_eq!((p.names().len(), good()), (4, 4));
    // no good one at all: damaged ones make room for one
    p.names().iter().for_each(|n| damage(&p.to.join(n)));
    sell(&mut s);
    made(p.small(&|| one * 9 / 2, 12));
    assert_eq!(good(), 1);
}

#[test]
fn the_list_does_not_grow_for_ever() {
    let _alone = alone();
    let (p, mut s) = place("list-short");
    let mut longest = 0;
    let mut last = String::new();
    for n in 0..80 {
        sell(&mut s);
        last = text_name(&made(p.back_up(day(n))).0).to_owned();
        longest = longest.max(std::fs::metadata(list_file(&p)).unwrap().len());
    }
    let till = last.split('-').nth(2).unwrap().to_owned();
    let list = read_list(&p.to, &till).unwrap();
    let there = p.names();
    assert!(longest < 16_000, "the list was {longest} bytes long, for {} copies", there.len());
    assert!(list.names.len() < there.len() + 20, "{} names for {} copies", list.names.len(), there.len());
    for name in &there {
        assert!(list.names.contains(name) && list.digests.contains_key(name), "{name} is not in the list with its digest");
    }

    // all copies are taken away by hand: the numbers still go on
    let number = parse_name(&last, &till).unwrap().number;
    for name in &there {
        std::fs::remove_file(p.to.join(name)).unwrap();
    }
    for _ in 0..60 {
        p.list_as_made(&file_name(&till, 1, &day(0)));
    }
    let _ = tidy(&p.dir, &p.src, &p.to, day(80), &Knobs::NONE).unwrap();
    let list = read_list(&p.to, &till).unwrap();
    assert_eq!(list.names.iter().collect::<Vec<_>>(), [&last]);
    let next = made(p.back_up(day(81))).0;
    assert_eq!(parse_name(text_name(&next), &till).unwrap().number, number + 1);
}

/// What the list says about a copy that is there is the same before, after, and at every byte
/// at which the power can go.
#[test]
fn a_list_that_is_cut_off_while_it_is_made_short_forgets_no_copy() {
    let (p, _s) = place("list-cut");
    let name = |n: u64| file_name("ab12", n, &day(n as i64));
    let digest = |n: u64| format!("{n:064x}");
    let mut long = String::new();
    for n in 1..=40 {
        long += &format!("\n{0}\n\n{0} {1}\n", name(n), sealed(&name(n), &digest(n)));
        // 8 was bad and is right again, 16 was right and is bad now
        let (ok, bad) = (format!("\n{} {}\n", name(n), sealed(&name(n), "ok 2026-12-20 12:00")), format!("\n{} bad\n", name(n)));
        long += &match n { 8 => bad + &ok, 16 => ok + &bad, _ => String::new() };
    }
    for n in [8, 16, 24] {
        std::fs::write(p.to.join(name(n)), b"x").unwrap();
    }
    std::fs::write(p.to.join(format!("{}.part", name(30))), b"x").unwrap();
    let says = |text: &[u8]| {
        let m = Made::parse(text);
        [8, 16, 24, 30, 40].map(|n| (m.names.contains(&name(n)), m.digests.get(&name(n)).cloned(), m.bad.contains(&name(n)), m.checked.get(&name(n)).filter(|_| !m.bad.contains(&name(n))).cloned()))
    };
    let before = says(long.as_bytes());
    let path = made_file(&p.to, "ab12");
    std::fs::write(&path, &long).unwrap();
    let mut open = MadeHere::open(path.clone()).unwrap();
    open.shorten(&p.to, "ab12").unwrap();
    open.add("one more").unwrap();
    drop(open);
    let after = std::fs::read(&path).unwrap();
    let short = after.strip_suffix(b"\none more\n").expect("what comes next goes to the end");
    assert!(short.len() < 1500, "{} bytes", short.len());
    let known = says(short);
    assert_eq!(known[..4], before[..4]);
    assert!(known[4].0, "the highest number stays");
    assert_eq!(Made::parse(short).names.len(), 5);

    let long = long.as_bytes();
    for cut in 0..=short.len() {
        assert_eq!(says(&[long, b"\n", &short[..cut]].concat())[..4], before[..4], "added to {cut}");
        assert_eq!(says(&[&short[..cut], &long[cut..], b"\n", short].concat())[..4], before[..4], "written over to {cut}");
    }
}

/// Both ways of copying a big file in turn, on one machine, while the till sells on its own thread.
/// `BIG_MB=200 cargo test --release -p bookledger-store both_ways -- --ignored --nocapture`
#[test]
#[ignore = "a measurement"]
fn both_ways_on_a_big_file() {
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
    let mb = std::env::var("BIG_MB").ok().and_then(|n| n.parse().ok()).unwrap_or(200);
    let (p, mut s) = place("both-ways");
    sell(&mut s);
    drop(s);
    fatten(&p, mb);
    let size = std::fs::metadata(p.dir.join(DB_FILE)).unwrap().len();
    println!("TABLE till.db {} MB, in {}", size / 1_000_000, p.dir.display());
    let (end, pause) = (AtomicBool::new(false), AtomicU64::new(0));
    let saves = std::sync::Mutex::new(Vec::<Took>::new());
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let mut s = open_till_store(&p.dir, &p.src, 0).unwrap();
            while !end.load(Relaxed) {
                let t = Instant::now();
                sell(&mut s);
                saves.lock().unwrap().push((t, t.elapsed()));
                std::thread::sleep(Duration::from_millis(pause.load(Relaxed)));
            }
        });
        let ms = |d: Duration| format!("{:.1}", d.as_secs_f64() * 1000.0);
        // of the saves that ran at any time between the two moments: how many, median, three slowest
        let of = |from: Instant, to: Instant| {
            let mut v: Vec<Took> = saves.lock().unwrap().iter().copied().filter(|x| x.0 + x.1 >= from && x.0 <= to).collect();
            v.sort_by_key(|x| x.1);
            v
        };
        for gap in [250, 25, 0] {
            pause.store(gap, Relaxed);
            println!("TABLE a bill every {gap} ms and its save | round | way | backup s | copying s | last flush s | reading back s | bills | median ms | slowest ms | 2nd | 3rd | slowest came during | slowest in the 10 s before, no backup");
            // not always the same one first
            for (round, old) in [(1, true), (1, false), (2, false), (2, true), (3, true), (3, false)] {
                let quiet = Instant::now();
                std::thread::sleep(Duration::from_secs(10));
                super::OLD_WAY.store(old, Relaxed);
                let steps = std::cell::RefCell::new(Vec::<(Step, Instant)>::new());
                let from = Instant::now();
                let before = of(quiet, from).last().map_or(Duration::ZERO, |x| x.1);
                made(p.with(&|step| steps.borrow_mut().push((step, Instant::now())), None));
                let to = Instant::now();
                // a save that began in the backup and is not over yet
                std::thread::sleep(Duration::from_millis(1500));
                let steps = steps.into_inner();
                let at = |s: Step| steps.iter().find(|x| x.0 == s).unwrap().1;
                let (copied, flushed) = (at(Step::Copied), at(Step::Flushed));
                let first = steps.iter().find(|x| matches!(x.0, Step::Forcing | Step::Copying)).unwrap().1;
                assert_eq!(steps.iter().any(|x| x.0 == Step::Forcing), !old, "the wrong way");
                let v = of(from, to);
                let nth = |n: usize| v.iter().rev().nth(n).map_or("-".into(), |x| ms(x.1));
                let worst = *v.last().unwrap();
                let phase = [("copying", from, copied), ("last flush", copied, flushed), ("reading back", flushed, to)].into_iter().max_by_key(|x| both(worst, (x.1, x.2 - x.1))).unwrap().0;
                println!(
                    "TABLE | {gap} | {round} | {} | {:.2} | {:.2} | {:.2} | {:.2} | {} | {} | {} | {} | {} | {phase} | {}",
                    if old { "old" } else { "new" },
                    (to - from).as_secs_f64(),
                    (copied - first).as_secs_f64(),
                    (flushed - copied).as_secs_f64(),
                    (to - flushed).as_secs_f64(),
                    v.len(),
                    ms(v[v.len() / 2].1),
                    nth(0),
                    nth(1),
                    nth(2),
                    ms(before),
                );
            }
        }
        end.store(true, Relaxed);
    });
}
