//! Backup copies of the till's database (the engine; no restore). `autobackup` calls it
//! once a day; `--backup-to` and `--check-backup` are there for support.
//!
//! * A copy is one fixed moment of `till.db`, made with SQLite's online backup through a
//!   second, read-only connection. Under WAL a reader never blocks the till's writes. The
//!   till's own folder is only read (SQLite may make its usual `-wal` / `-shm`).
//! * It stays encrypted with the till's key. The key itself is never written.
//! * It is written as `<name>.part`, flushed, checked with [`check`], and only then renamed.
//!   So a file with a real name is always whole.
//! * In the target folder only names that this module makes for THIS till are ever touched:
//!   `bookledger-till-<till>-<number>-<yyyymmdd>-<hhmmss>.db`, the same with `.part`, and
//!   `bookledger-till-<till>.made`. `<till>` is the start of the file's salt, which is public
//!   and stays the same in the copies.
//! * The `.made` file is our mark on the folder: the names of the copies made there. Only a
//!   file whose name is in it is ever removed.

use crate::clock::Stamp;
use crate::secret::{wipe_string, SecretBytes};
use crate::secure::{apply_key, database_key, immutable_uri, KeySource, DB_FILE};
use crate::store::{check_version, schema_version, VersionProblem};
use rusqlite::backup::{Backup, StepResult};
use rusqlite::{config::DbConfig, Connection, ErrorCode, OpenFlags};
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::path::{Path, PathBuf};

const PREFIX: &str = "bookledger-till-";
/// Pages copied at a time.
const STEP_PAGES: i32 = 256;

/// What a file holds: enough to say which moment of the till it is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Moment {
    pub version: i64,
    pub bills: i64,
    /// The bill saved last.
    pub last_bill: Option<String>,
    pub returns: i64,
    /// The newest row of the waiting list (sent ones included).
    pub last_op: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// `bad`: copies that fail their check. They count for nothing and are left as they are.
    Made { file: PathBuf, moment: Moment, removed: usize, not_removed: Vec<String>, bad: Vec<PathBuf> },
    /// The newest good copy and holds the same data: nothing was written.
    Unchanged { file: PathBuf, moment: Moment },
}

/// Why there is no (good) copy. Copies made before are always still there.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BackupFail {
    /// No till data in the data folder (or not in WAL mode yet: start the till once).
    NoTill(String),
    /// The key is missing or the credential store failed. Never contains the key.
    Key(String),
    /// The target is not a folder, is gone, or is the till's own folder.
    Target(String),
    /// Another backup of this till is writing to this folder now.
    Busy,
    /// The target disk (or its quota) is full. No new copies until someone makes room: the
    /// old ones are never given up for a new one that is not there yet. For the screen, with
    /// [`last_good`].
    Full,
    /// The target is write-protected.
    ReadOnly,
    /// The chosen USB drive is not plugged in, or was taken out during the copy (`usb`).
    NoDrive,
    /// Two drives carry the mark of the chosen one: one was copied from the other.
    TwoDrives,
    /// The till is closing.
    Stopped,
    /// The key does not open the file: another till's copy, or damaged at the start.
    WrongKey,
    /// A newer till wrote it.
    Newer { file: i64, known: i64 },
    /// The file is not a whole till database.
    Damaged(String),
    /// Reading or writing failed (reason from the system or SQLite).
    Io(String),
}

impl std::fmt::Display for BackupFail {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            BackupFail::NoTill(why) => write!(f, "nothing to back up: {why}"),
            BackupFail::Key(why) => write!(f, "the till's key could not be read: {why}"),
            BackupFail::Target(why) => write!(f, "the backup folder cannot be used: {why}"),
            BackupFail::Busy => write!(f, "another backup to this folder is running"),
            BackupFail::Full => write!(f, "the backup disk is full, so backups have stopped. The old copies are kept. Make room on it, or choose another disk"),
            BackupFail::ReadOnly => write!(f, "the backup disk is write-protected. The old copies are kept"),
            BackupFail::NoDrive => write!(f, "the backup USB drive is not plugged in"),
            BackupFail::TwoDrives => write!(f, "two drives look like the backup USB drive. Take one out, or choose the drive again"),
            BackupFail::Stopped => write!(f, "the backup was stopped because the till is closing"),
            BackupFail::WrongKey => write!(f, "this till's key does not open the file: it is another till's copy, or it is damaged"),
            BackupFail::Newer { file, known } => write!(f, "a newer till wrote it (data version {file}, this till knows up to {known})"),
            BackupFail::Damaged(why) => write!(f, "the file is damaged: {why}"),
            BackupFail::Io(why) => write!(f, "{why}"),
        }
    }
}

impl From<rusqlite::Error> for BackupFail {
    fn from(e: rusqlite::Error) -> Self {
        match e.sqlite_error_code() {
            Some(ErrorCode::NotADatabase) => BackupFail::WrongKey,
            Some(ErrorCode::DiskFull) => BackupFail::Full,
            Some(ErrorCode::DatabaseCorrupt) => BackupFail::Damaged(e.to_string()),
            _ => BackupFail::Io(e.to_string()),
        }
    }
}

pub(crate) fn io(what: &Path, e: std::io::Error) -> BackupFail {
    use std::io::ErrorKind::*;
    match e.kind() {
        StorageFull | QuotaExceeded => BackupFail::Full,
        ReadOnlyFilesystem => BackupFail::ReadOnly,
        _ => BackupFail::Io(format!("{}: {e}", what.display())),
    }
}

// ------------------------------------------------------------------------ names and keeping

/// A copy's name, taken apart.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CopyName {
    /// Counts up by one with every copy: the order they were made in, whatever the clock said.
    pub number: u64,
    /// Days since 1970 of the date in the name.
    pub day: i64,
}

fn file_name(till: &str, number: u64, at: &Stamp) -> String {
    let second = at.unix.rem_euclid(60);
    format!("{PREFIX}{till}-{number:06}-{:04}{:02}{:02}-{:02}{:02}{second:02}.db", at.year, at.month, at.day, at.hour, at.minute)
}

/// None = not a copy of this till. Only the exact form of `file_name` counts.
fn parse_name(name: &str, till: &str) -> Option<CopyName> {
    let rest = name.strip_prefix(PREFIX)?.strip_prefix(till)?.strip_prefix('-')?.strip_suffix(".db")?;
    let parts: Vec<&str> = rest.split('-').collect();
    let [number, date, time] = parts[..] else { return None };
    let digits = |s: &str| s.bytes().all(|b| b.is_ascii_digit());
    // far more than a till can ever make; a longer number is not ours
    if !(6..=8).contains(&number.len()) || date.len() != 8 || time.len() != 6 || !digits(number) || !digits(date) || !digits(time) {
        return None;
    }
    let n = |s: &str| s.parse::<u32>().ok();
    let (year, month, day) = (n(&date[..4])?, n(&date[4..6])?, n(&date[6..])?);
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    Some(CopyName { number: number.parse().ok()?, day: Stamp::civil(year as i32, month, day, 0, 0, 0).unix.div_euclid(86_400) })
}

/// The newest copies that stay whatever their day.
const LAST: usize = 3;
/// How many copies stay in one place: the only number to change if the owner wants another.
pub const MOST: usize = 30;

/// Which copies stay: the last 3, then the last one of each of the latest days that have
/// copies, until 30 stay. With one copy a day that is the last 30 copies. "Last" and "latest"
/// go by the number, not the date, so a clock that was set back or ran ahead cannot push out
/// the copies made after it. The newest always stays.
pub fn keep(copies: &[CopyName]) -> Vec<bool> {
    let mut order: Vec<usize> = (0..copies.len()).collect();
    order.sort_by_key(|&i| std::cmp::Reverse(copies[i].number));
    let mut stay = vec![false; copies.len()];
    for &i in order.iter().take(LAST) {
        stay[i] = true;
    }
    let mut left = MOST - LAST;
    let mut seen = HashSet::new();
    for &i in &order {
        if left > 0 && seen.insert(copies[i].day) && !stay[i] {
            stay[i] = true;
            left -= 1;
        }
    }
    stay
}

// ------------------------------------------------------------------------------- checking

/// Is `file` a whole copy of the till that `key` belongs to? Changes nothing: it does not
/// even look at a `-wal` beside it (a copy has none).
pub fn check(file: &Path, key: &SecretBytes) -> Result<Moment, BackupFail> {
    let c = open_copy(file, key)?;
    let m = moment(&c)?;
    let problem: String = c.query_row("PRAGMA quick_check(1)", [], |r| r.get(0))?;
    if problem != "ok" {
        return Err(BackupFail::Damaged(problem));
    }
    Ok(m)
}

fn open_copy(file: &Path, key: &SecretBytes) -> Result<Connection, BackupFail> {
    let size = std::fs::metadata(file).map_err(|e| io(file, e))?;
    if !size.is_file() || size.len() == 0 {
        return Err(BackupFail::Damaged("it is empty or not a file".into()));
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let c = Connection::open_with_flags(immutable_uri(file)?, flags)?;
    with_key(&c, key, "")?;
    Ok(c)
}

/// `salt` (hex) only for a new file, which would otherwise get a random one.
fn with_key(c: &Connection, key: &SecretBytes, salt: &str) -> Result<(), BackupFail> {
    let mut hex = String::with_capacity(96);
    for b in key.bytes() {
        use std::fmt::Write;
        let _ = write!(hex, "{b:02x}");
    }
    hex.push_str(salt);
    let r = apply_key(c, &hex);
    wipe_string(&mut hex);
    Ok(r?)
}

fn moment(c: &Connection) -> Result<Moment, BackupFail> {
    match check_version(c)? {
        Err(VersionProblem::Newer { file, known }) => return Err(BackupFail::Newer { file, known }),
        Err(VersionProblem::Unreadable(why)) => return Err(BackupFail::Damaged(why)),
        Ok(()) => {}
    }
    let set_up: bool = c.query_row("SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'bills')", [], |r| r.get(0))?;
    if !set_up {
        return Err(BackupFail::Damaged("it holds no till data".into()));
    }
    let (bills, last_bill, returns, last_op) = c.query_row(
        "SELECT (SELECT COUNT(*) FROM bills), (SELECT number FROM bills ORDER BY rowid DESC LIMIT 1),
                (SELECT COUNT(*) FROM returns), (SELECT COALESCE(MAX(seq), 0) FROM outbox)",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )?;
    Ok(Moment { version: schema_version(c)?, bills, last_bill, returns, last_op })
}

/// Do both hold the same rows in every table? Compared through a hash of each table's rows,
/// in their stored order, which a copy keeps.
fn same_data(a: &Connection, b: &Connection) -> rusqlite::Result<bool> {
    let tables = |c: &Connection| -> rusqlite::Result<Vec<(String, String)>> {
        c.prepare("SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'table' AND COALESCE(sql, '') NOT LIKE 'CREATE VIRTUAL%' ORDER BY rowid")?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    };
    let (ta, tb) = (tables(a)?, tables(b)?);
    if ta != tb {
        return Ok(false);
    }
    for (name, _) in &ta {
        if rows_hash(a, name)? != rows_hash(b, name)? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn rows_hash(c: &Connection, table: &str) -> rusqlite::Result<u64> {
    use rusqlite::types::ValueRef;
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    let mut st = c.prepare(&format!("SELECT * FROM \"{}\"", table.replace('"', "\"\"")))?;
    let columns = st.column_count();
    let mut rows = st.query([])?;
    while let Some(r) = rows.next()? {
        for i in 0..columns {
            match r.get_ref(i)? {
                ValueRef::Null => 0u8.hash(&mut h),
                ValueRef::Integer(v) => (1u8, v).hash(&mut h),
                ValueRef::Real(v) => (2u8, v.to_bits()).hash(&mut h),
                ValueRef::Text(v) => (3u8, v).hash(&mut h),
                ValueRef::Blob(v) => (4u8, v).hash(&mut h),
            }
        }
    }
    Ok(h.finish())
}

// --------------------------------------------------------------------------------- copying

/// Where a backup has got to. The tests stop, kill or break it there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Step {
    Copying,
    Copied,
    Checked,
    Renamed,
    /// Before each old copy that is read, to see whether it counts.
    Looking,
    Removing,
}

/// `at` is called at every step: `autobackup` waits there while a bill is being made, the
/// tests break things there. `stop`: give up now. `max_pages` makes the target "full" (tests).
pub(crate) struct Knobs<'a> {
    pub at: &'a dyn Fn(Step),
    pub stop: &'a dyn Fn() -> bool,
    pub max_pages: Option<u32>,
}

/// Makes a copy of the till in `dir` in the folder `to`, then removes the copies that the
/// keep rule lets go. Slow (it reads the whole file): call it through [`start`].
pub fn back_up(dir: &Path, src: &KeySource, to: &Path, at: Stamp) -> Result<Outcome, BackupFail> {
    run(dir, src, to, at, &Knobs { at: &|_| {}, stop: &|| false, max_pages: None })
}

/// [`back_up`] on its own thread.
pub fn start(dir: PathBuf, src: KeySource, to: PathBuf, at: Stamp) -> std::io::Result<std::thread::JoinHandle<Result<Outcome, BackupFail>>> {
    std::thread::Builder::new().name("till-backup".into()).spawn(move || back_up(&dir, &src, &to, at))
}

/// The folder must be there already: a USB disk that is not plugged in must not become a
/// folder on the PC's own disk. It must not be the till's own folder or inside it.
fn usable_target(dir: &Path, to: &Path) -> Result<PathBuf, BackupFail> {
    let fail = |why: String| BackupFail::Target(format!("{}: {why}", to.display()));
    let real = std::fs::canonicalize(to).map_err(|e| fail(e.to_string()))?;
    if !real.is_dir() {
        return Err(fail("it is not a folder".into()));
    }
    let own = std::fs::canonicalize(dir).map_err(|e| BackupFail::NoTill(format!("{}: {e}", dir.display())))?;
    // also by what the system calls the folders: canonicalize keeps some aliases
    if real.starts_with(&own) || crate::folder::is_inside(&real, &own).map_err(|e| fail(e.to_string()))? {
        return Err(fail("it is the till's own data folder, or inside it".into()));
    }
    Ok(real)
}

/// The second connection: it can only read, and closing it folds no `-wal` in. A leftover
/// `-journal` makes it fail instead of being played back.
fn open_source(db: &Path, key: &SecretBytes) -> Result<Connection, BackupFail> {
    if !db.is_file() {
        return Err(BackupFail::NoTill(format!("there is no {}", db.display())));
    }
    let c = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    c.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)?;
    c.busy_timeout(std::time::Duration::from_secs(5))?;
    with_key(&c, key, "")?;
    let mode: String = c.query_row("PRAGMA journal_mode", [], |r| r.get(0))?;
    if mode != "wal" {
        // reading would block the till's writes
        return Err(BackupFail::NoTill("the data file is not in WAL mode; start the till once".into()));
    }
    // from the first read on, this connection sees one fixed moment
    c.execute_batch("BEGIN")?;
    Ok(c)
}

/// The start of the file's salt, and the whole salt, in hex. Asked of the connection: opening
/// and closing till.db itself would drop the running till's file locks on macOS and Linux.
fn salt(c: &Connection) -> Result<(String, String), BackupFail> {
    let hex: String = c.query_row("PRAGMA cipher_salt", [], |r| r.get(0))?;
    if hex.len() != 32 || !hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
        return Err(BackupFail::Io("SQLCipher gave no salt".into()));
    }
    Ok((hex[..8].to_string(), hex))
}

fn made_file(to: &Path, till: &str) -> PathBuf {
    to.join(format!("{PREFIX}{till}.made"))
}

/// The newest copy in `to` that passes its check, for the screen that says why there is no
/// newer one. Changes nothing. Slow: it reads the copy.
pub fn last_good(dir: &Path, src: &KeySource, to: &Path) -> Result<Option<(PathBuf, Moment)>, BackupFail> {
    let to = usable_target(dir, to)?;
    let key = database_key(dir, src).map_err(BackupFail::Key)?;
    let source = open_source(&dir.join(DB_FILE), &key)?;
    moment(&source)?;
    let (till, _) = salt(&source)?;
    drop(source);
    let list_file = made_file(&to, &till);
    let names = match std::fs::read(&list_file) {
        Ok(text) => names(&text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(io(&list_file, e)),
    };
    let mut copies = list(&to, &till, &names)?.copies;
    copies.sort_by_key(|c| std::cmp::Reverse(c.0.number));
    Ok(copies.into_iter().find_map(|(_, file)| check(&file, &key).ok().map(|m| (file, m))))
}

/// One copy in a folder, for a list on the screen.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Copy {
    pub file: PathBuf,
    /// Its running number: the order they were made in.
    pub number: u64,
    /// The till's date and time in its name, "2026-12-22 21:30".
    pub made: String,
    pub bytes: u64,
    /// What it holds, last bill number included; or why it does not count.
    pub state: Result<Moment, BackupFail>,
}

/// The copies of this till in `to`, newest first. Changes nothing. What a copy holds is read
/// from the copy itself, which is encrypted: the list file beside it names files only, so that
/// a drive that is lost tells nothing about the shop. `whole`: read every page of every copy
/// (slow). Without it only a copy that is cut off or damaged near its start is seen; [`check`]
/// tells for one copy.
pub fn copies(dir: &Path, src: &KeySource, to: &Path, whole: bool) -> Result<Vec<Copy>, BackupFail> {
    let to = usable_target(dir, to)?;
    let key = database_key(dir, src).map_err(BackupFail::Key)?;
    let source = open_source(&dir.join(DB_FILE), &key)?;
    moment(&source)?;
    let (till, _) = salt(&source)?;
    drop(source);
    let list_file = made_file(&to, &till);
    let names = match std::fs::read(&list_file) {
        Ok(text) => names(&text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(io(&list_file, e)),
    };
    let mut found = list(&to, &till, &names)?.copies;
    found.sort_by_key(|c| std::cmp::Reverse(c.0.number));
    let one = |(name, file): (CopyName, PathBuf)| {
        let bytes = std::fs::metadata(&file).map_or(0, |m| m.len());
        let state = if whole { check(&file, &key) } else { open_copy(&file, &key).and_then(|c| not_cut_off(&c, bytes).and_then(|()| moment(&c))) };
        let text = file.file_name().and_then(|n| n.to_str()).unwrap_or_default();
        // parse_name has seen that it ends in -yyyymmdd-hhmmss.db
        let t = &text[text.len() - 18..];
        let made = format!("{}-{}-{} {}:{}", &t[..4], &t[4..6], &t[6..8], &t[9..11], &t[11..13]);
        Copy { file, number: name.number, made, bytes, state }
    };
    Ok(found.into_iter().map(one).collect())
}

fn not_cut_off(c: &Connection, bytes: u64) -> Result<(), BackupFail> {
    let want: i64 = c.query_row("SELECT page_count * page_size FROM pragma_page_count, pragma_page_size", [], |r| r.get(0))?;
    if want as u64 == bytes { Ok(()) } else { Err(BackupFail::Damaged(format!("it has {bytes} of {want} bytes"))) }
}

fn names(made: &[u8]) -> HashSet<String> {
    String::from_utf8_lossy(made).lines().map(str::to_owned).collect()
}

/// While it is there, the till does not try to fold its `-wal` in.
struct Reading;

impl Reading {
    fn new() -> Reading {
        crate::store::LONG_READS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Reading
    }
}

impl Drop for Reading {
    fn drop(&mut self) {
        crate::store::LONG_READS.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
    }
}

pub(crate) fn run(dir: &Path, src: &KeySource, to: &Path, at: Stamp, knobs: &Knobs) -> Result<Outcome, BackupFail> {
    let to = usable_target(dir, to)?;
    let db = dir.join(DB_FILE);
    let key = database_key(dir, src).map_err(BackupFail::Key)?;
    let reading = Reading::new();
    let source = open_source(&db, &key)?;
    let now = moment(&source)?;
    let (till, whole_salt) = salt(&source)?;

    // locked until the end: one backup of this till per target folder at a time
    let mut made_here = MadeHere::open(made_file(&to, &till))?;
    let mut found = list(&to, &till, &made_here.names)?;
    for part in &found.parts {
        let _ = std::fs::remove_file(part); // left by a backup that was cut off
    }
    found.copies.sort_by_key(|c| std::cmp::Reverse(c.0.number));
    // what this run knows of each copy, by number
    let mut good: HashMap<u64, bool> = HashMap::new();
    for (name, copy) in &found.copies {
        let checked = check(copy, &key);
        good.insert(name.number, checked.is_ok());
        if let Ok(m) = checked {
            if m == now && same_data(&source, &open_copy(copy, &key)?)? {
                return Ok(Outcome::Unchanged { file: copy.clone(), moment: now });
            }
            break; // the newest good one
        }
    }

    let name = file_name(&till, found.highest + 1, &at);
    let (file, part) = (to.join(&name), to.join(format!("{name}.part")));
    made_here.add(&name)?;
    let made = write_part(&source, &part, &key, &whole_salt, knobs).and_then(|()| {
        // the till's -wal can be reused again
        drop(source);
        drop(reading);
        (knobs.at)(Step::Copied);
        // Windows flushes only through a handle that may write
        File::options().write(true).open(&part).and_then(|f| f.sync_all()).map_err(|e| io(&part, e))?;
        let copy = check(&part, &key)?;
        if copy != now {
            return Err(BackupFail::Damaged(format!("the copy holds {copy:?}, the till held {now:?}")));
        }
        (knobs.at)(Step::Checked);
        // a rename would replace a file; the number is new, so there is none
        if file.symlink_metadata().is_ok() {
            return Err(BackupFail::Io(format!("{} is already there", file.display())));
        }
        std::fs::rename(&part, &file).map_err(|e| io(&file, e))
    });
    if let Err(e) = made {
        let _ = std::fs::remove_file(&part);
        return Err(e);
    }
    (knobs.at)(Step::Renamed);
    #[cfg(unix)]
    File::open(&to).and_then(|f| f.sync_all()).map_err(|e| io(&to, e))?;

    good.insert(found.highest + 1, true);
    let mut all = found.copies;
    all.push((CopyName { number: found.highest + 1, day: parse_name(&name, &till).map_or(0, |n| n.day) }, file.clone()));
    // Before anything is removed, every copy that is to stay is checked. A bad one counts for
    // nothing, so an older one stays in its place.
    let due = loop {
        if (knobs.stop)() {
            // the new copy is in place; the next backup removes what is due
            break Vec::new();
        }
        let live: Vec<&(CopyName, PathBuf)> = all.iter().filter(|c| good.get(&c.0.number) != Some(&false)).collect();
        let stay = keep(&live.iter().map(|c| c.0).collect::<Vec<_>>());
        let due: Vec<PathBuf> = live.iter().zip(&stay).filter(|(_, stay)| !**stay).map(|(c, _)| c.1.clone()).collect();
        let unchecked = live.iter().zip(&stay).find(|(c, stay)| **stay && !good.contains_key(&c.0.number));
        match unchecked {
            Some((c, _)) if !due.is_empty() => {
                (knobs.at)(Step::Looking);
                good.insert(c.0.number, check(&c.1, &key).is_ok());
            }
            _ => break due,
        }
    };
    let bad = all.iter().filter(|c| good.get(&c.0.number) == Some(&false)).map(|c| c.1.clone()).collect();
    let (mut removed, mut not_removed) = (0, Vec::new());
    for old in &due {
        (knobs.at)(Step::Removing);
        match std::fs::remove_file(old) {
            Ok(()) => removed += 1,
            Err(e) => not_removed.push(format!("{}: {e}", old.display())),
        }
    }
    Ok(Outcome::Made { file, moment: now, removed, not_removed, bad })
}

fn write_part(source: &Connection, part: &Path, key: &SecretBytes, salt: &str, knobs: &Knobs) -> Result<(), BackupFail> {
    // new, so that nothing else is ever written over
    File::create_new(part).map_err(|e| io(part, e))?;
    let mut c = Connection::open_with_flags(part, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    with_key(&c, key, salt)?;
    // No undo file beside it and no flush at every step: a .part that is cut off is thrown
    // away, and `run` flushes the whole file once.
    c.execute_batch("PRAGMA journal_mode = OFF; PRAGMA synchronous = OFF;")?;
    if let Some(n) = knobs.max_pages {
        c.query_row(&format!("PRAGMA max_page_count = {n}"), [], |_| Ok(()))?;
    }
    {
        let b = Backup::new(source, &mut c)?;
        let mut waits = 0;
        loop {
            if (knobs.stop)() {
                return Err(BackupFail::Stopped);
            }
            match b.step(STEP_PAGES)? {
                StepResult::Done => break,
                StepResult::More => (knobs.at)(Step::Copying),
                _ if waits < 50 => {
                    waits += 1;
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
                other => return Err(BackupFail::Io(format!("the data file is in use ({other:?})"))),
            }
        }
    }
    c.close().map_err(|(_, e)| e.into())
}

/// The list of the copies made in a folder, held locked.
struct MadeHere {
    path: PathBuf,
    file: File,
    names: HashSet<String>,
}

impl MadeHere {
    fn open(path: PathBuf) -> Result<MadeHere, BackupFail> {
        use std::io::Read;
        // never through a link into another file
        if path.symlink_metadata().is_ok_and(|m| !m.is_file()) {
            return Err(BackupFail::Io(format!("{} is not a file", path.display())));
        }
        let mut file = File::options().read(true).write(true).create(true).truncate(false).open(&path).map_err(|e| io(&path, e))?;
        match file.try_lock() {
            Ok(()) => {}
            Err(std::fs::TryLockError::WouldBlock) => return Err(BackupFail::Busy),
            Err(std::fs::TryLockError::Error(e)) => return Err(io(&path, e)),
        }
        let mut text = Vec::new();
        file.read_to_end(&mut text).map_err(|e| io(&path, e))?;
        Ok(MadeHere { path, file, names: names(&text) })
    }

    /// On the disk before the copy is begun, so that a copy or .part of ours is always listed.
    fn add(&mut self, name: &str) -> Result<(), BackupFail> {
        use std::io::Write;
        // the file is read to its end. A line cut off before must not run into this one.
        self.file.write_all(format!("\n{name}\n").as_bytes()).and_then(|()| self.file.sync_all()).map_err(|e| io(&self.path, e))
    }
}

struct Found {
    copies: Vec<(CopyName, PathBuf)>,
    parts: Vec<PathBuf>,
    highest: u64,
}

/// This till's files in the folder: real files with an exact name that is in the list. Any
/// other with such a name is not ours, but its number is not used again if it is a likely one
/// (a till makes far fewer than `LIKELY` copies): one stray name must not use up the numbers.
fn list(to: &Path, till: &str, made_here: &HashSet<String>) -> Result<Found, BackupFail> {
    const LIKELY: u64 = 10_000_000;
    let highest = made_here.iter().filter_map(|n| parse_name(n, till)).map(|n| n.number).filter(|n| *n <= LIKELY).max().unwrap_or(0);
    let mut f = Found { copies: Vec::new(), parts: Vec::new(), highest };
    for e in std::fs::read_dir(to).map_err(|e| io(to, e))? {
        let e = e.map_err(|e| io(to, e))?;
        let name = e.file_name();
        let Some(name) = name.to_str() else { continue };
        let is_file = e.file_type().is_ok_and(|t| t.is_file());
        if let Some(n) = parse_name(name, till) {
            if n.number > LIKELY {
                continue;
            }
            f.highest = f.highest.max(n.number);
            if is_file && made_here.contains(name) {
                f.copies.push((n, e.path()));
            }
        } else if is_file && name.strip_suffix(".part").is_some_and(|n| parse_name(n, till).is_some() && made_here.contains(n)) {
            f.parts.push(e.path());
        }
    }
    Ok(f)
}

#[cfg(test)]
#[path = "backup_tests.rs"]
pub(crate) mod tests;
