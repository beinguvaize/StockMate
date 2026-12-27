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
//! * The `.made` file lists the names of the copies made there. Only a file whose name is in it
//!   is ever removed, and a `.part` that starts like the till's own file or is still empty. A list that is lost or damaged is mended: a file with a copy's exact name
//!   that passes the full check with this till's key is a copy of this till, and is listed again.
//! * What the list says about files that are gone is taken out of it now and then (`shorten`).
//! * The list also has a digest of each finished copy, made with a key that comes from the
//!   till's key. A file that still has its digest is, byte for byte, the one that passed the full
//!   check when it was made. An older till ignores these lines. A copy without one (the list was
//!   lost) gets the full check, and no new digest: nobody knows what it was when it was made.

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
/// Pages copied at a time (1 MB). Each such piece is flushed to the disk before the next one: a bill that is saved
/// meanwhile waits for one piece at most, not for the whole copy.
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
    /// `bad`: copies that fail their check. They count for nothing and are left as they are,
    /// unless the disk is full. `made_room`: good copies, the oldest ones, that had to go first
    /// because the disk was full: it is too small for all that should stay. `bad_removed`:
    /// damaged ones that went for the same reason.
    Made { file: PathBuf, moment: Moment, removed: usize, made_room: usize, bad_removed: usize, not_removed: Vec<String>, bad: Vec<PathBuf> },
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
    /// The target disk (or its quota) is full, and removing old copies would not make enough
    /// room: the newest good one is never given up for one that is not there yet. For the
    /// screen, with [`last_good`].
    Full,
    /// Full, and it stayed so although this many of the oldest copies were removed. Something
    /// else takes the room, so no more were.
    StillFull { removed: usize },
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
            BackupFail::StillFull { removed } => write!(f, "the backup disk is full, so backups have stopped. Old copies removed to make room: {removed}, but the room was taken by something else. The other copies are kept. Make room on it, or choose another disk"),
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
    // Windows: a part of the file is locked. Only the list is, by a backup that runs now.
    if cfg!(windows) && e.raw_os_error() == Some(33) {
        return BackupFail::Busy;
    }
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
///
/// If the list beside it has the copy's digest, that decides: every byte is as it was written, or
/// it is damaged. Without one it sees any changed byte, also in pages that no table uses, and any
/// byte too few or too many: SQLCipher keeps a keyed checksum in every page. It then does not see
/// a whole page of an OLDER copy of this till in the place of the same page, if the tables still
/// fit together.
pub fn check(file: &Path, key: &SecretBytes) -> Result<Moment, BackupFail> {
    // <folder>/bookledger-till-<till>-...: whose list to look into
    let name = file.file_name().and_then(|n| n.to_str()).unwrap_or_default();
    let till = name.strip_prefix(PREFIX).and_then(|r| r.get(..8));
    let list = till.zip(file.parent()).and_then(|(till, to)| read_list(to, till).ok());
    check_with(file, key, list.as_ref().and_then(|l| l.digests.get(name)).map(String::as_str))
}

/// Does the list beside `file` have its digest (see [`check`])? No also if the list cannot be read
/// now: on Windows while a backup runs.
pub fn has_digest(file: &Path) -> bool {
    let name = text_name(file);
    let till = name.strip_prefix(PREFIX).and_then(|r| r.get(..8));
    till.zip(file.parent()).and_then(|(till, to)| read_list(to, till).ok()).is_some_and(|l| l.digests.contains_key(name))
}

fn check_with(file: &Path, key: &SecretBytes, digest: Option<&str>) -> Result<Moment, BackupFail> {
    let Some(want) = digest else { return full_check(file, key) };
    let c = open_copy(file, key)?;
    let m = moment(&c)?;
    drop(c);
    if digest_of(file, file, key)? != want {
        // what is wrong with it, if that can be told
        full_check(file, key)?;
        return Err(BackupFail::Damaged("it is not as it was written".into()));
    }
    Ok(m)
}

/// Of every byte of `file`, for the copy that is (or will be) called `name`. In hex. The till's
/// key is in it, so nobody without the key can make one; the name too, so that a copy put in the
/// place of another is seen.
fn digest_of(file: &Path, name: &Path, key: &SecretBytes) -> Result<String, BackupFail> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let mut f = File::open(file).map_err(|e| io(file, e))?;
    let mut h = Sha256::new();
    let mut buf = vec![0; 1 << 20];
    loop {
        match f.read(&mut buf).map_err(|e| io(file, e))? {
            0 => break,
            n => h.update(&buf[..n]),
        }
    }
    let whole = h.finalize();
    // all parts but the last have a fixed length
    let sealed = Sha256::new().chain_update(b"bookledger backup digest 1").chain_update(key.bytes()).chain_update(whole).chain_update(name.file_name().unwrap_or_default().as_encoded_bytes()).finalize();
    Ok(sealed.iter().map(|b| format!("{b:02x}")).collect())
}

fn full_check(file: &Path, key: &SecretBytes) -> Result<Moment, BackupFail> {
    let c = open_copy(file, key)?;
    let m = moment(&c)?;
    not_cut_off(&c, std::fs::metadata(file).map_err(|e| io(file, e))?.len())?;
    // one row for each page that is not as it was written
    if let Some(problem) = c.prepare("PRAGMA cipher_integrity_check")?.query([])?.next()? {
        return Err(BackupFail::Damaged(problem.get(0)?));
    }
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
    /// A piece is written and is flushed to the disk now,
    Forcing,
    /// and is there.
    Copying,
    /// Now the rest is flushed,
    Copied,
    /// and now it is read back.
    Flushed,
    Checked,
    Renamed,
    /// Before each old copy that is read, to see whether it counts.
    Looking,
    Removing,
}

/// `at` is called at every step: `autobackup` waits there while a bill is being made, the
/// tests break things there. `stop`: give up now. `max_pages`, asked before
/// every try, makes the target "full" (tests). `may_give_up`: asked once, before the first old
/// copy goes to make room; false = none goes, and it stays "full". `newest_good`: told which copy
/// that is, or that there is none, when it is known; a run that fails later leaves that one there.
pub(crate) struct Knobs<'a> {
    pub at: &'a dyn Fn(Step),
    pub stop: &'a dyn Fn() -> bool,
    pub max_pages: &'a dyn Fn() -> Option<u32>,
    pub may_give_up: &'a dyn Fn() -> bool,
    pub newest_good: &'a dyn Fn(Option<(&Path, &Moment)>),
}

impl Knobs<'_> {
    pub const NONE: Knobs<'static> = Knobs { at: &|_| {}, stop: &|| false, max_pages: &|| None, may_give_up: &|| true, newest_good: &|_| {} };
}

/// Makes a copy of the till in `dir` in the folder `to`, then removes the copies that the
/// keep rule lets go. Slow (it reads the whole file): call it through [`start`].
pub fn back_up(dir: &Path, src: &KeySource, to: &Path, at: Stamp) -> Result<Outcome, BackupFail> {
    run(dir, src, to, at, &Knobs::NONE)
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
    let found = list(&to, &till, &read_list(&to, &till)?.names)?;
    // the check below is the full one, so it does not matter whether a file is in the list
    let mut copies = found.copies;
    copies.extend(found.unlisted);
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
    /// The list has its digest, so [`check`] can see any change. Without: see there.
    pub digest: bool,
    /// When every byte of it was last read and found right, as `made`. The first time is right
    /// after it was made. The till reads older copies only in turn, so this can be days ago.
    pub checked: String,
    /// What it holds, last bill number included; or why it does not count.
    pub state: Result<Moment, BackupFail>,
}

/// The copies of this till in `to`, newest first. Changes nothing. A file that is missing from
/// the list file is read in full, and shown only if it is good. What a copy holds is read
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
    let made_there = read_list(&to, &till)?;
    let found = list(&to, &till, &made_there.names)?;
    let one = |name: CopyName, file: PathBuf, listed: bool| {
        let bytes = std::fs::metadata(&file).map_or(0, |m| m.len());
        let state = if whole || !listed { check(&file, &key) } else { open_copy(&file, &key).and_then(|c| not_cut_off(&c, bytes).and_then(|()| moment(&c))) };
        let text = file.file_name().and_then(|n| n.to_str()).unwrap_or_default();
        // the quick look does not see what a full one has seen before
        let state = if !whole && made_there.bad.contains(text) { state.and(Err(BackupFail::Damaged("it was found damaged at its last full check".into()))) } else { state };
        let made = made_text(text).unwrap_or_default();
        let checked = made_there.checked.get(text).unwrap_or(&made).clone();
        let digest = made_there.digests.contains_key(text);
        Copy { file, number: name.number, made, bytes, digest, checked, state }
    };
    let mut all: Vec<Copy> = found.copies.into_iter().map(|(n, f)| one(n, f, true)).collect();
    all.extend(found.unlisted.into_iter().map(|(n, f)| one(n, f, false)).filter(|c| c.state.is_ok()));
    all.sort_by_key(|c| std::cmp::Reverse(c.number));
    Ok(all)
}

/// The date and time in a copy's name, "2026-12-22 21:30".
pub(crate) fn made_text(name: &str) -> Option<String> {
    let t = name.get(name.len().checked_sub(18)?..)?;
    let whole = t.bytes().zip(*b"00000000-000000.db").all(|(b, want)| if want == b'0' { b.is_ascii_digit() } else { b == want });
    whole.then(|| format!("{}-{}-{} {}:{}", &t[..4], &t[4..6], &t[6..8], &t[9..11], &t[11..13]))
}

/// The list file, only read. Not there = empty.
fn read_list(to: &Path, till: &str) -> Result<Made, BackupFail> {
    let file = made_file(to, till);
    match std::fs::read(&file) {
        Ok(text) => Ok(Made::parse(&text)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Made::default()),
        Err(e) => Err(io(&file, e)),
    }
}

fn not_cut_off(c: &Connection, bytes: u64) -> Result<(), BackupFail> {
    let want: i64 = c.query_row("SELECT page_count * page_size FROM pragma_page_count, pragma_page_size", [], |r| r.get(0))?;
    if want as u64 == bytes { Ok(()) } else { Err(BackupFail::Damaged(format!("it has {bytes} of {want} bytes"))) }
}

/// A digest (or "ok" and when) as the list has it: with a check of its own.
fn sealed(name: &str, digest: &str) -> String {
    use sha2::{Digest, Sha256};
    let own = Sha256::digest(format!("{name} {digest}"));
    format!("{digest}{:02x}{:02x}{:02x}{:02x}", own[0], own[1], own[2], own[3])
}

/// What the list file says. Its lines: `<name>`; `<name> <digest>` once that copy is finished;
/// `<name> bad` when it was found damaged later; `<name> ok <date and time>` when it was read again
/// and was right. The last line about a copy counts.
#[derive(Default)]
struct Made {
    names: HashSet<String>,
    digests: HashMap<String, String>,
    bad: HashSet<String>,
    checked: HashMap<String, String>,
}

impl Made {
    fn parse(text: &[u8]) -> Made {
        let mut m = Made::default();
        for l in String::from_utf8_lossy(text).lines() {
            match l.split_once(' ') {
                None => drop(m.names.insert(l.to_owned())),
                Some((name, "bad")) => drop(m.bad.insert(name.to_owned())),
                // A line that is cut off or damaged is none: it must not speak against a good copy.
                Some((name, ok)) if ok.starts_with("ok ") => {
                    if let Some(when) = ok.get(3..19).filter(|when| *ok == sealed(name, &format!("ok {when}"))) {
                        m.checked.insert(name.to_owned(), when.to_owned());
                        m.bad.remove(name);
                    }
                }
                Some((name, d)) => {
                    if let Some(digest) = d.get(..64).filter(|digest| *d == sealed(name, digest)) {
                        m.digests.insert(name.to_owned(), digest.to_owned());
                    }
                }
            }
        }
        m
    }

    /// The same list without the files that are gone from the folder.
    fn text(&self, to: &Path, till: &str) -> Vec<u8> {
        let there = |name: &str| !matches!(to.join(name).symlink_metadata(), Err(e) if e.kind() == std::io::ErrorKind::NotFound);
        let mut ours: Vec<(u64, &str)> = self.names.iter().filter_map(|n| Some((parse_name(n, till)?.number, n.as_str()))).collect();
        ours.sort_unstable();
        // its number must not be used again, also if the file is gone
        let highest = ours.iter().rev().find(|(number, _)| *number <= LIKELY).map(|o| o.1);
        let mut text = String::new();
        for (_, name) in ours {
            let here = there(name) || there(&format!("{name}.part"));
            if !here && Some(name) != highest {
                continue;
            }
            text += &format!("{name}\n");
            if !here {
                continue;
            }
            if let Some(digest) = self.digests.get(name) {
                text += &format!("{name} {}\n", sealed(name, digest));
            }
            // One of the two: cut off between them, "ok" would hide that it was found bad later.
            if self.bad.contains(name) {
                text += &format!("{name} bad\n");
            } else if let Some(when) = self.checked.get(name) {
                text += &format!("{name} {}\n", sealed(name, &format!("ok {when}")));
            }
        }
        text.into_bytes()
    }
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

/// What a run knows of each copy it has read in full. An error = it does not count.
struct Known {
    seen: HashMap<PathBuf, Result<Moment, BackupFail>>,
    /// From the list, which this run holds locked: Windows lets nobody read it now.
    digests: HashMap<String, String>,
}

impl Known {
    fn new(made_here: &MadeHere) -> Known {
        Known { seen: HashMap::new(), digests: made_here.made.digests.clone() }
    }
}

fn is_good(file: &Path, key: &SecretBytes, known: &mut Known) -> bool {
    let digest = known.digests.get(text_name(file)).map(String::as_str);
    known.seen.entry(file.to_path_buf()).or_insert_with(|| check_with(file, key, digest)).is_ok()
}

fn text_name(file: &Path) -> &str {
    file.file_name().and_then(|n| n.to_str()).unwrap_or_default()
}

/// Damaged for good. Not one that only could not be read now, or that a newer till made.
fn is_damaged(file: &Path, known: &Known) -> bool {
    matches!(known.seen.get(file), Some(Err(BackupFail::Damaged(_) | BackupFail::WrongKey)))
}

/// Is a `.part` that no list names one of ours? It has our exact name already. Its start tells:
/// the till's salt, or nothing yet. Anything else is not touched.
fn is_our_part(part: &Path, salt: &str) -> bool {
    use std::io::Read;
    let mut head = Vec::new();
    if File::open(part).and_then(|f| f.take(16).read_to_end(&mut head)).is_err() {
        return false;
    }
    let hex: String = head.iter().map(|b| format!("{b:02x}")).collect();
    head.iter().all(|b| *b == 0) || salt.starts_with(&hex)
}

/// Our copies in the folder, newest first, and the list mended (see the top). What a backup
/// that was cut off has left is removed.
fn ours(to: &Path, (till, salt): (&str, &str), made_here: &mut MadeHere, key: &SecretBytes, known: &mut Known, knobs: &Knobs) -> Result<Found, BackupFail> {
    let mut found = list(to, till, &made_here.made.names)?;
    let strange = found.strange_parts.iter().filter(|p| is_our_part(p, salt));
    for part in found.parts.iter().chain(strange) {
        let _ = std::fs::remove_file(part);
    }
    for (name, file) in std::mem::take(&mut found.unlisted) {
        if (knobs.stop)() {
            return Err(BackupFail::Stopped);
        }
        (knobs.at)(Step::Looking);
        if is_good(&file, key, known) {
            // cannot be written: it counts in this run, and the next one mends the list
            let _ = made_here.add(&file.file_name().unwrap_or_default().to_string_lossy());
            found.copies.push((name, file));
        }
    }
    found.copies.sort_by_key(|c| std::cmp::Reverse(c.0.number));
    Ok(found)
}

pub(crate) fn run(dir: &Path, src: &KeySource, to: &Path, at: Stamp, knobs: &Knobs) -> Result<Outcome, BackupFail> {
    let to = usable_target(dir, to)?;
    let db = dir.join(DB_FILE);
    let key = database_key(dir, src).map_err(BackupFail::Key)?;
    let (till, whole_salt) = {
        let c = open_source(&db, &key)?;
        moment(&c)?;
        salt(&c)?
    };

    // locked until the end: one backup of this till per target folder at a time
    let mut made_here = MadeHere::open(made_file(&to, &till))?;
    let mut known = Known::new(&made_here);
    let found = ours(&to, (&till, &whole_salt), &mut made_here, &key, &mut known, knobs)?;

    // the fixed moment to copy; from here on the -wal grows
    let open = || -> Result<_, BackupFail> {
        let reading = Reading::new();
        let source = open_source(&db, &key)?;
        let now = moment(&source)?;
        Ok((source, reading, now))
    };
    let (source, reading, mut now) = open()?;
    let newest = found.copies.iter().map(|c| &c.1).find(|f| is_good(f, &key, &mut known)).cloned();
    (knobs.newest_good)(newest.as_ref().and_then(|f| Some((f.as_path(), known.seen[f].as_ref().ok()?))));
    if let Some(copy) = &newest {
        if known.seen[copy].as_ref() == Ok(&now) && same_data(&source, &open_copy(copy, &key)?)? {
            made_here.were_right(&known, None, at);
            let _ = made_here.shorten(&to, &till);
            return Ok(Outcome::Unchanged { file: copy.clone(), moment: now });
        }
    }

    let name = file_name(&till, found.highest + 1, &at);
    let (file, part) = (to.join(&name), to.join(format!("{name}.part")));
    let need = source.query_row("SELECT page_count * page_size FROM pragma_page_count, pragma_page_size", [], |r| r.get::<_, i64>(0))? as u64;
    let mut held = Some((source, reading));
    let mut copies = found.copies;
    let (mut made_room, mut bad_removed, mut listed) = (0, 0, false);
    // how much of the last try fitted, and what was removed after it
    let mut last_try: Option<(u64, u64)> = None;
    loop {
        if held.is_none() {
            let (source, reading, moment) = open()?;
            now = moment;
            held = Some((source, reading));
        }
        let made = (|| {
            if !listed {
                made_here.add(&name)?;
                listed = true;
            }
            write_part(&held.as_ref().expect("opened above").0, &part, &key, &whole_salt, knobs)?;
            // the till's -wal can be reused again
            held = None;
            (knobs.at)(Step::Copied);
            // Windows flushes only through a handle that may write
            File::options().write(true).open(&part).and_then(|f| f.sync_all()).map_err(|e| io(&part, e))?;
            (knobs.at)(Step::Flushed);
            let digest = digest_of(&part, &file, &key)?;
            let copy = full_check(&part, &key)?;
            if copy != now {
                return Err(BackupFail::Damaged(format!("the copy holds {copy:?}, the till held {now:?}")));
            }
            (knobs.at)(Step::Checked);
            // a rename would replace a file; the number is new, so there is none
            if file.symlink_metadata().is_ok() {
                return Err(BackupFail::Io(format!("{} is already there", file.display())));
            }
            // first: a copy with a real name has its digest. Its place in the list is there already,
            // so a drive with no room for one more line loses the digest, not the copy.
            let _ = made_here.add(&format!("{name} {}", sealed(&name, &digest)));
            std::fs::rename(&part, &file).map_err(|e| io(&file, e))
        })();
        let Err(e) = made else { break };
        let fitted = std::fs::metadata(&part).map_or(0, |m| m.len());
        let _ = std::fs::remove_file(&part);
        if e != BackupFail::Full {
            return Err(e);
        }
        let gone = made_room + bad_removed;
        let full = if gone == 0 { BackupFail::Full } else { BackupFail::StillFull { removed: gone } };
        // the room that the last one left did not come to us
        if last_try.is_some_and(|(before, freed)| fitted < before + freed / 2) {
            return Err(full);
        }
        // One that is known to be damaged goes, or else the oldest; never the newest good one, and
        // none at all if even all of them would not make enough room.
        let size = |f: &Path| std::fs::metadata(f).map_or(0, |m| m.len());
        let may_go: Vec<PathBuf> = copies.iter().rev().map(|c| c.1.clone()).filter(|f| newest.as_ref() != Some(f) && (!known.seen.get(f).is_some_and(|r| r.is_err()) || is_damaged(f, &known))).collect();
        if fitted + may_go.iter().map(|f| size(f)).sum::<u64>() < need {
            return Err(full);
        }
        let one = may_go.iter().find(|f| is_damaged(f, &known)).or_else(|| may_go.iter().find(|f| is_good(f, &key, &mut known) || is_damaged(f, &known)));
        let Some(oldest) = one.cloned() else { return Err(full) };
        if gone == 0 && !(knobs.may_give_up)() {
            return Err(full);
        }
        last_try = Some((fitted, size(&oldest)));
        (knobs.at)(Step::Removing);
        if std::fs::remove_file(&oldest).is_err() {
            return Err(full);
        }
        copies.retain(|c| c.1 != oldest);
        *(if is_damaged(&oldest, &known) { &mut bad_removed } else { &mut made_room }) += 1;
    }
    (knobs.at)(Step::Renamed);
    #[cfg(unix)]
    File::open(&to).and_then(|f| f.sync_all()).map_err(|e| io(&to, e))?;

    known.seen.insert(file.clone(), Ok(now.clone()));
    copies.push((CopyName { number: found.highest + 1, day: parse_name(&name, &till).map_or(0, |n| n.day) }, file.clone()));
    let Cleaned { removed, not_removed, bad } = clean(&copies, &key, &mut known, &mut made_here, Some(&file), at, knobs);
    let _ = made_here.shorten(&to, &till);
    Ok(Outcome::Made { file, moment: now, removed, made_room, bad_removed, not_removed, bad })
}

/// What the keep rule did in a folder.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Cleaned {
    pub removed: usize,
    pub not_removed: Vec<String>,
    pub bad: Vec<PathBuf>,
}

/// In how many days (with one copy a day) each of the older copies is read once.
const TURNS: u64 = 9;

/// Before anything is removed, copies that are to stay are checked. A bad one counts for nothing,
/// so an older one stays in its place. Reading all of them every evening would take minutes from
/// a slow drive, so: the newest ones, those that were bad before, and of the others those whose
/// turn it is, by their number. `new`: a copy was made just now, so its turn is read even if nothing
/// has to go; without that, a turn could be passed over.
fn clean(all: &[(CopyName, PathBuf)], key: &SecretBytes, known: &mut Known, made_here: &mut MadeHere, new: Option<&Path>, at: Stamp, knobs: &Knobs) -> Cleaned {
    let newest = all.iter().map(|c| c.0.number).max().unwrap_or(0);
    let due = loop {
        if (knobs.stop)() {
            // `tidy` goes on with it at the next start
            break Vec::new();
        }
        let live: Vec<&(CopyName, PathBuf)> = all.iter().filter(|c| !known.seen.get(&c.1).is_some_and(|r| r.is_err())).collect();
        let stay = keep(&live.iter().map(|c| c.0).collect::<Vec<_>>());
        let due: Vec<PathBuf> = live.iter().zip(&stay).filter(|(_, stay)| !**stay).map(|(c, _)| c.1.clone()).collect();
        let mut order: Vec<u64> = live.iter().map(|c| c.0.number).collect();
        order.sort_unstable_by_key(|n| std::cmp::Reverse(*n));
        let last = order.get(LAST - 1).copied().unwrap_or(0);
        let turn = |c: &(CopyName, PathBuf)| c.0.number >= last || c.0.number % TURNS == newest % TURNS || made_here.made.bad.contains(text_name(&c.1));
        let unchecked = live.iter().zip(&stay).find(|(c, stay)| **stay && !known.seen.contains_key(&c.1) && turn(c));
        match unchecked {
            Some((c, _)) if new.is_some() || !due.is_empty() => {
                (knobs.at)(Step::Looking);
                let file = c.1.clone();
                if !is_good(&file, key, known) && is_damaged(&file, known) && !made_here.made.bad.contains(text_name(&file)) {
                    // not written: it is found again when its turn comes
                    let _ = made_here.add(&format!("{} bad", text_name(&file)));
                    made_here.made.bad.insert(text_name(&file).to_owned());
                }
            }
            _ => break due,
        }
    };
    made_here.were_right(known, new, at);
    let mut done = Cleaned { bad: all.iter().filter(|c| known.seen.get(&c.1).is_some_and(|r| r.is_err())).map(|c| c.1.clone()).collect(), ..Cleaned::default() };
    for old in &due {
        (knobs.at)(Step::Removing);
        match std::fs::remove_file(old) {
            Ok(()) => done.removed += 1,
            Err(e) => done.not_removed.push(format!("{}: {e}", old.display())),
        }
    }
    done
}

/// Only the cleaning, for the start of the till: a till that is closed right after its evening
/// copy never gets to the end of it, and one that lost its drive has left a `.part`.
/// Reads no copy if there are not too many.
pub(crate) fn tidy(dir: &Path, src: &KeySource, to: &Path, at: Stamp, knobs: &Knobs) -> Result<Cleaned, BackupFail> {
    let to = usable_target(dir, to)?;
    let key = database_key(dir, src).map_err(BackupFail::Key)?;
    let (till, whole_salt) = {
        let c = open_source(&dir.join(DB_FILE), &key)?;
        moment(&c)?;
        salt(&c)?
    };
    let mut made_here = MadeHere::open(made_file(&to, &till))?;
    let mut known = Known::new(&made_here);
    let found = ours(&to, (&till, &whole_salt), &mut made_here, &key, &mut known, knobs)?;
    let done = clean(&found.copies, &key, &mut known, &mut made_here, None, at, knobs);
    let _ = made_here.shorten(&to, &till);
    Ok(done)
}

fn write_part(source: &Connection, part: &Path, key: &SecretBytes, salt: &str, knobs: &Knobs) -> Result<(), BackupFail> {
    // new, so that nothing else is ever written over
    File::create_new(part).map_err(|e| io(part, e))?;
    let r = fill_part(source, part, key, salt, knobs);
    match r {
        // SQLite does not always say why it could not write. On a Mac it first puts one byte into
        // a new file on a FAT or exFAT drive, and if there is no room it says "disk I/O error".
        Err(BackupFail::Io(_)) if no_room(part) => Err(BackupFail::Full),
        r => r,
    }
}

/// Does the system itself say that the drive is full? `part` is thrown away after this.
fn no_room(part: &Path) -> bool {
    use std::io::Write;
    let try_it = || File::options().append(true).open(part).and_then(|mut f| f.write_all(&[0; 4096]).and_then(|()| f.sync_all()));
    try_it().is_err_and(|e| io(part, e) == BackupFail::Full)
}

/// MEASURING BRANCH ONLY: copy as main does, everything forced to the disk at the end.
#[cfg(test)]
pub(crate) static OLD_WAY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn old_way() -> bool {
    #[cfg(test)]
    return OLD_WAY.load(std::sync::atomic::Ordering::Relaxed);
    #[cfg(not(test))]
    false
}

fn fill_part(source: &Connection, part: &Path, key: &SecretBytes, salt: &str, knobs: &Knobs) -> Result<(), BackupFail> {
    let mut c = Connection::open_with_flags(part, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    with_key(&c, key, salt)?;
    // No undo file beside it and no flush by SQLite: a .part that is cut off is thrown away. The
    // pieces are flushed below, and `run` flushes what is left. The small cache makes SQLite
    // write a piece when it is copied instead of keeping it.
    let old = old_way();
    c.execute_batch("PRAGMA journal_mode = OFF; PRAGMA synchronous = OFF;")?;
    if !old {
        c.execute_batch("PRAGMA cache_size = 64;")?;
    }
    // Windows flushes only through a handle that may write. Held until the copy is closed: closing
    // it drops SQLite's lock on the file on macOS and Linux.
    let disk = if old { None } else { Some(File::options().write(true).open(part).map_err(|e| io(part, e))?) };
    if let Some(n) = (knobs.max_pages)() {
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
                StepResult::More => {
                    if let Some(disk) = &disk {
                        (knobs.at)(Step::Forcing);
                        disk.sync_all().map_err(|e| io(part, e))?;
                    }
                    (knobs.at)(Step::Copying);
                }
                _ if waits < 50 => {
                    waits += 1;
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
                other => return Err(BackupFail::Io(format!("the data file is in use ({other:?})"))),
            }
        }
    }
    let closed = c.close().map_err(|(_, e)| e.into());
    drop(disk);
    closed
}

/// The list of the copies made in a folder, held locked.
struct MadeHere {
    path: PathBuf,
    file: File,
    made: Made,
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
        Ok(MadeHere { path, file, made: Made::parse(&text) })
    }

    /// On the disk before the copy is begun, so that a copy or .part of ours is always listed.
    fn add(&mut self, name: &str) -> Result<(), BackupFail> {
        use std::io::Write;
        // the file is read to its end. A line cut off before must not run into this one.
        self.file.write_all(format!("\n{name}\n").as_bytes()).and_then(|()| self.file.sync_all()).map_err(|e| io(&self.path, e))
    }

    /// Takes the lines about files that are gone out of the list, once they are many. What a line
    /// said about a file that is still there stays, and so does the highest number.
    ///
    /// The file is changed in its place (it is locked, and a FAT drive cannot rename over an open
    /// file), in an order in which a power cut at any moment loses no line about a copy: the short
    /// list goes to the end, then over the start, and only then is the rest cut off. If anything
    /// fails, the long list stays, and the next run tries again.
    fn shorten(&mut self, to: &Path, till: &str) -> std::io::Result<()> {
        use std::io::{Read, Seek, SeekFrom, Write};
        self.file.rewind()?;
        let mut long = Vec::new();
        self.file.read_to_end(&mut long)?;
        let short = Made::parse(&long).text(to, till);
        if long.len() < short.len() + WORTH_IT {
            return Ok(());
        }
        // the first \n: a line cut off before must not run into this one
        self.file.write_all(b"\n")?;
        self.file.write_all(&short)?;
        self.file.sync_all()?;
        self.file.rewind()?;
        self.file.write_all(&short)?;
        self.file.sync_all()?;
        self.file.set_len(short.len() as u64)?;
        self.file.seek(SeekFrom::End(0))?;
        self.file.sync_all()
    }

    /// Writes down which copies this run has read in full and found right; not the `new` one, whose
    /// name says when. If it cannot be written, the older date stays, which is true too.
    fn were_right(&mut self, known: &Known, new: Option<&Path>, at: Stamp) {
        let right = known.seen.iter().filter(|(file, state)| state.is_ok() && Some(file.as_path()) != new);
        let lines: Vec<String> = right.map(|(file, _)| format!("{} {}", text_name(file), sealed(text_name(file), &format!("ok {}", at.local_text())))).collect();
        if !lines.is_empty() {
            let _ = self.add(&lines.join("\n"));
        }
    }
}

struct Found {
    copies: Vec<(CopyName, PathBuf)>,
    /// A copy's exact name, but not in the list: not ours unless it passes the full check.
    unlisted: Vec<(CopyName, PathBuf)>,
    parts: Vec<PathBuf>,
    /// The same, but not in the list.
    strange_parts: Vec<PathBuf>,
    highest: u64,
}

const LIKELY: u64 = 10_000_000;
/// The list is made short when that takes this many bytes off it: a week or two of evenings.
const WORTH_IT: usize = 4096;

/// This till's files in the folder: real files with an exact name that is in the list. Any
/// other with such a name may not be ours, but its number is not used again if it is a likely one
/// (a till makes far fewer than `LIKELY` copies): one stray name must not use up the numbers.
fn list(to: &Path, till: &str, made_here: &HashSet<String>) -> Result<Found, BackupFail> {
    let highest = made_here.iter().filter_map(|n| parse_name(n, till)).map(|n| n.number).filter(|n| *n <= LIKELY).max().unwrap_or(0);
    let mut f = Found { copies: Vec::new(), unlisted: Vec::new(), parts: Vec::new(), strange_parts: Vec::new(), highest };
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
            if is_file {
                (if made_here.contains(name) { &mut f.copies } else { &mut f.unlisted }).push((n, e.path()));
            }
        } else if let Some(n) = name.strip_suffix(".part").filter(|n| is_file && parse_name(n, till).is_some()) {
            (if made_here.contains(n) { &mut f.parts } else { &mut f.strange_parts }).push(e.path());
        }
    }
    Ok(f)
}

#[cfg(test)]
#[path = "backup_tests.rs"]
pub(crate) mod tests;
