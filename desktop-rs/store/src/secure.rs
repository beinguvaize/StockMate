//! Opening the till's encrypted database.
//!
//! * The file lives in the per-user app data folder:
//!   Windows `%LOCALAPPDATA%\bookledger\till\till.db`,
//!   macOS `~/Library/Application Support/bookledger/till/till.db`.
//! * It is encrypted with SQLCipher. The key is 32 random bytes made on first run and
//!   kept ONLY in the OS credential store (Windows Credential Manager / macOS Keychain),
//!   under the Windows/macOS user that runs the till. It is never written to a file,
//!   printed or logged.
//! * If the file exists but its key is missing (or does not open it), the till does
//!   NOT make a fresh empty file over it: it stops with a clear message, so no bill on
//!   that file can be lost by starting again.
//!
//! * If the file is gone or empty but its key is stored, the till was used before: it
//!   stops too, unless its first setup never finished (`SETUP_FILE`, `DONE_FILE`).
//!
//! * If a power cut tore the very first write of a first setup, that file is put aside
//!   under another name and the setup starts again with the same key (`put_aside`).
//!
//! * If a newer till has already changed the file's layout, this till stops before it
//!   writes anything: the file and its `-wal` / `-shm` stay byte for byte as they were
//!   (`look_first`). The same holds when the key is wrong.
//!
//! A key file is used only by the crash test and self-test (`KeySource::TestFile`),
//! never by the till itself.

use crate::lastbill::{self, LastBill, Numbers, Printed};
use crate::store::{check_version, prepare, SqlStore, VersionProblem};
use rusqlite::{config::DbConfig, Connection, ErrorCode, OpenFlags};
use std::path::{Path, PathBuf};

pub const DB_FILE: &str = "till.db";
/// In the data folder only while a first setup runs: made before the key is stored,
/// removed once the database has opened with its tables in place. So "no data, but a key"
/// with it is a first setup that was cut off, and without it is a till that lost its data.
pub const SETUP_FILE: &str = "first-setup";
/// In the data folder from the first good open on, never removed. The marker above is not
/// trusted alone: it may refuse to go away, or an older till may have finished the setup.
/// With this file the till counts as used, marker or not. A file, not an entry in the
/// credential store: it only has to outlive `till.db`, a folder that goes takes the marker
/// with it, and the store is one more thing that can fail at every start.
pub const DONE_FILE: &str = "setup-done";
const SERVICE: &str = "bookledger-till";

/// Where the database key comes from.
#[derive(Clone, Debug)]
pub enum KeySource {
    /// The OS credential store. The only source the till uses.
    OsStore,
    /// TEST ONLY (crash test, self-test): a key file next to the test database.
    TestFile(PathBuf),
}

/// Why the till cannot open its data. Shown on the blocking screen.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OpenFail {
    /// The data file exists but its key is not in the credential store.
    KeyMissing(PathBuf),
    /// The key in the credential store does not open the data file, or the start of the
    /// file is damaged (cut, overwritten): SQLCipher cannot tell the two apart.
    KeyWrong(PathBuf),
    /// The data file has no bytes, but the credential store already holds its key: the
    /// till was used before and its data is gone. Nothing was written to it.
    /// `finished`: there is proof that the first setup ended. Without it, the setup may
    /// have been cut off in a till older than the marker, and the till never used.
    EmptyFile { db: PathBuf, finished: bool },
    /// The same, but the data file is not there at all.
    MissingFile { db: PathBuf, finished: bool },
    /// The credential store could not be used (reason from the OS).
    KeyStore(String),
    /// The folder or the file could not be used (reason from the OS / SQLite).
    Io(String),
    /// Another till on this computer has this data folder open (see `instance.rs`).
    /// The database was not opened.
    AlreadyOpen(PathBuf),
    /// Another till has this folder, but its window is closed already: it is finishing.
    StillClosing(PathBuf),
    /// A newer till wrote this file (its data version, and the newest this till knows).
    /// Nothing was written to it.
    NewerFile { db: PathBuf, file: i64, known: i64 },
    /// The file's version record is missing or damaged. Nothing was written to it.
    VersionUnreadable { db: PathBuf, why: String },
    /// `till.db` and the `till.db-wal` beside it are not from the same moment: one of them
    /// was put there by hand. Together they would make a damaged file. Nothing was written.
    WalNotOurs(PathBuf),
    /// The till has given out number `printed`, but the data file only knows `has`: an older
    /// copy was put back. Going on would give the same numbers again. Nothing was written.
    Behind { db: PathBuf, printed: String, has: String },
}

impl OpenFail {
    fn version(db: &Path, p: VersionProblem) -> OpenFail {
        match p {
            VersionProblem::Newer { file, known } => OpenFail::NewerFile { db: db.into(), file, known },
            VersionProblem::Unreadable(why) => OpenFail::VersionUnreadable { db: db.into(), why },
        }
    }
}

/// The per-user app data folder for the till.
pub fn default_dir() -> PathBuf {
    #[cfg(windows)]
    {
        let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
        base.join("bookledger").join("till")
    }
    #[cfg(target_os = "macos")]
    {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
        home.join("Library").join("Application Support").join("bookledger").join("till")
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        let base = std::env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local").join("share")))
            .unwrap_or_else(|| PathBuf::from("."));
        base.join("bookledger").join("till")
    }
}

/// The credential-store entry name for a database file. The path is part of the name
/// so a test folder never touches the real till's key.
fn account_for(db: &Path) -> String {
    if db.parent() == Some(default_dir().as_path()) {
        "database-key".into()
    } else {
        format!("database-key {}", db.display())
    }
}

fn os_entry(db: &Path) -> Result<keyring::Entry, String> {
    keyring::Entry::new(SERVICE, &account_for(db)).map_err(|e| e.to_string())
}

/// The credential-store entry for the shop sign-in (refresh token) of the till whose
/// data folder is `dir`. Same naming rule as the database key, so a test folder never
/// touches the real till's sign-in.
pub fn session_entry(dir: &Path) -> Result<keyring::Entry, String> {
    let db = dir.join(DB_FILE);
    let account = if db.parent() == Some(default_dir().as_path()) { "shop-session".to_string() } else { format!("shop-session {}", db.display()) };
    keyring::Entry::new(SERVICE, &account).map_err(|e| e.to_string())
}

/// Reads the key. Ok(None) = there is no key.
fn load_key(src: &KeySource, db: &Path) -> Result<Option<String>, String> {
    match src {
        KeySource::OsStore => match os_entry(db)?.get_password() {
            Ok(k) => Ok(Some(k)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(e) => Err(e.to_string()),
        },
        KeySource::TestFile(p) => match std::fs::read_to_string(p) {
            Ok(k) => Ok(Some(k.trim().to_string())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.to_string()),
        },
    }
}

fn store_key(src: &KeySource, db: &Path, key: &str) -> Result<(), String> {
    match src {
        KeySource::OsStore => os_entry(db)?.set_password(key).map_err(|e| e.to_string()),
        KeySource::TestFile(p) => std::fs::write(p, key).map_err(|e| e.to_string()),
    }
}

/// For [`crate::removal`]: after the data themselves are gone.
pub(crate) fn forget_key(src: &KeySource, db: &Path) -> Result<(), String> {
    match src {
        KeySource::OsStore => match os_entry(db)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(e) => Err(format!("the credential store failed: {e}")),
        },
        KeySource::TestFile(p) => match std::fs::remove_file(p) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.to_string()),
            _ => Ok(()),
        },
    }
}

/// 32 random bytes as 64 hex digits (SQLCipher raw key: no slow passphrase stretching).
fn new_key() -> Result<String, String> {
    let mut b = [0u8; 32];
    getrandom::fill(&mut b).map_err(|e| e.to_string())?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
}

pub(crate) fn apply_key(c: &Connection, key: &str) -> rusqlite::Result<()> {
    // Raw-key form: x'<64 hex>'. The key is only ever in this pragma and in memory.
    let mut pragma = format!("PRAGMA key = \"x'{key}'\";");
    let r = c.execute_batch(&pragma);
    crate::secret::wipe_string(&mut pragma);
    r
}

/// True if this connection can read the file (i.e. the key is right).
fn readable(c: &Connection) -> rusqlite::Result<()> {
    c.query_row("SELECT COUNT(*) FROM sqlite_master", [], |r| r.get::<_, i64>(0)).map(|_| ())
}

/// Checks the file's version without changing a byte of it, its `-wal` or its `-shm`.
///
/// An ordinary open is not enough: it makes or rewrites `-shm`, and closing it folds the
/// `-wal` into the file. So:
/// * no waiting `-wal`: open read-only and `immutable`, which uses no other files;
/// * a `-wal` left by a crash: the newer version may be recorded only there, so it has to
///   be read. Exclusive mode keeps SQLite's index of it in memory instead of `-shm`, and
///   closing is told not to fold it in. If someone has the file open this is refused
///   (busy), and the caller decides.
///
/// With an undo file (`-journal`) only the first way is safe: the second would play it back.
///
/// Ok(Ok(true)) = the file holds no tables of ours yet.
fn look_first(db: &Path, key: &str, printed: &Numbers) -> rusqlite::Result<Result<bool, OpenFail>> {
    let c = if has_beside(db, "-wal") && !has_beside(db, "-journal") { open_with_wal(db, key)? } else { open_immutable(db, key)? };
    if let Err(p) = check_version(&c)? {
        return Ok(Err(OpenFail::version(db, p)));
    }
    let empty: bool = c.query_row("SELECT NOT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name <> 'schema_migrations')", [], |r| r.get(0))?;
    Ok(match behind(db, printed, &c) {
        Some(fail) if !empty => Err(fail),
        _ => Ok(empty),
    })
}

/// Has the till given out a number that this database does not know? Also if the database's
/// numbers cannot be read: then nobody knows, and the next number could be a used one.
fn behind(db: &Path, printed: &Numbers, c: &Connection) -> Option<OpenFail> {
    let fail = |(printed, has)| OpenFail::Behind { db: db.into(), printed, has };
    match numbers(c) {
        Ok(has) => lastbill::ahead_of(printed, &has).map(fail),
        // in use: the ordinary open waits, and asks again
        Err(e) if busy(&e) => None,
        Err(_) => lastbill::ahead_of(printed, &Numbers::new()).map(|(printed, _)| fail((printed, UNREADABLE.into()))),
    }
}

/// `OpenFail::Behind::has` when the database's own numbers cannot be read.
pub const UNREADABLE: &str = "?";

fn busy(e: &rusqlite::Error) -> bool {
    matches!(e.sqlite_error_code(), Some(ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked))
}

fn numbers(c: &Connection) -> rusqlite::Result<Numbers> {
    c.prepare("SELECT series, fy, last_n FROM series WHERE last_n > 0")?.query_map([], |r| Ok(((r.get(0)?, r.get(1)?), r.get(2)?)))?.collect()
}

/// Does the `-wal` beside the file belong to it? SQLite never asks: a `-wal` names only itself
/// (two random numbers and a count in its header, repeated in each frame), the database's
/// header says nothing about its `-wal`, and with the same key the pages of an older copy
/// decrypt as well as the right ones. So the till keeps a counter in page 1 (SQLite's
/// `user_version`), which only goes up. `SqlStore::new_generation` says when, so that:
/// * every new `-wal` begins with a step of the counter, to S;
/// * the file alone was whole at S-1, and a file that was only partly brought up to date
///   (a kill while the `-wal` was folded in) never says S-1;
/// * a page of this `-wal` gets into the file only together with a later count.
///
/// So the file alone must say S-1 up to the last count in the `-wal`. An older copy says less,
/// whole or not, and a newer file says more.
///
/// Last, the two together must pass the full check. That also covers what has no counter: a
/// `-wal` begun by a till from before it. It costs time only after a crash.
fn wal_problem(db: &Path, key: &str) -> Option<OpenFail> {
    let not_ours = Some(OpenFail::WalNotOurs(db.into()));
    let counter = |c: &Connection| c.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0));
    // Page 1 itself, not a query: a file that was partly brought up to date fails those.
    let opens = !matches!(open_immutable(db, key).and_then(|c| counter(&c)), Err(e) if e.sqlite_error_code() == Some(ErrorCode::NotADatabase));
    let alone = page_1(db, key).ok().filter(|_| opens).map(|p| count_in(&p));
    let both = open_with_wal(db, key).and_then(|c| {
        let last = counter(&c)?;
        let frames: i64 = c.query_row("PRAGMA wal_checkpoint(NOOP)", [], |r| r.get(1))?;
        Ok((c, last, frames))
    });
    let (c, last, frames) = match both {
        Ok(x) => x,
        // in use by another process, so nothing can be said
        Err(e) if busy(&e) => return None,
        // Neither opens: a wrong key or a damaged start, which the caller tells.
        Err(e) if alone.is_none() && e.sqlite_error_code() == Some(ErrorCode::NotADatabase) => return None,
        Err(_) => return not_ours,
    };
    if frames == 0 {
        return None; // SQLite sees nothing in it (cut off at its first write)
    }
    let first = first_count(db, key);
    // `alone` None: page 1 torn by a power cut. The -wal has it whole.
    if alone.is_some_and(|a| a > last || first.is_some_and(|s| a < s - 1)) {
        return not_ours;
    }
    // The -wal's last write says how long the database is, and so does page 1. The full check
    // does not compare them.
    let long = c.query_row("PRAGMA page_count", [], |r| r.get::<_, i64>(0));
    match (long, c.query_row("PRAGMA integrity_check(1)", [], |r| r.get::<_, String>(0))) {
        (Err(e), _) | (_, Err(e)) if busy(&e) => None,
        (Ok(long), Ok(ok)) if ok == "ok" && length_after(db, frames) == Some(long) => None,
        _ => not_ours,
    }
}

/// How many pages the database has after the `-wal`'s write number `frames`.
fn length_after(db: &Path, frames: i64) -> Option<i64> {
    use std::io::{Read, Seek, SeekFrom};
    let mut b = [0u8; 4];
    let mut f = std::fs::File::open(wal_of(db)).ok()?;
    f.seek(SeekFrom::Start(32 + (frames as u64 - 1) * (24 + FIRST_WRITE) + 4)).ok()?;
    f.read_exact(&mut b).ok()?;
    Some(u32::from_be_bytes(b).into())
}

fn wal_of(db: &Path) -> PathBuf {
    let mut wal = db.as_os_str().to_owned();
    wal.push("-wal");
    wal.into()
}

/// The counter in a decrypted page 1.
fn count_in(page: &[u8]) -> i64 {
    i64::from(i32::from_be_bytes([page[60], page[61], page[62], page[63]]))
}

/// The count that this `-wal` begins with. None = begun by a till from before the counter.
/// Layout: https://www.sqlite.org/fileformat2.html#the_write_ahead_log
fn first_count(db: &Path, key: &str) -> Option<i64> {
    use std::io::Read;
    // its header, and the first frame: page number, 20 bytes more, page
    let mut b = [0u8; 32 + 24 + FIRST_WRITE as usize];
    std::fs::File::open(wal_of(db)).and_then(|mut f| f.read_exact(&mut b)).ok()?;
    if b[32..36] != 1u32.to_be_bytes() {
        return None;
    }
    decrypt_page_1(b[56..].try_into().ok()?, key).ok().map(|p| count_in(&p)).filter(|n| *n > 0)
}

/// With the `-wal`, and still changing nothing: see `look_first`.
fn open_with_wal(db: &Path, key: &str) -> rusqlite::Result<Connection> {
    let c = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    c.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)?;
    c.busy_timeout(std::time::Duration::ZERO)?;
    apply_key(&c, key)?;
    c.pragma_update(None, "locking_mode", "EXCLUSIVE")?;
    Ok(c)
}

/// Is there a file with something in it beside the database (`-wal`, `-journal`)?
fn has_beside(db: &Path, suffix: &str) -> bool {
    let mut p = db.as_os_str().to_owned();
    p.push(suffix);
    std::fs::metadata(p).is_ok_and(|m| m.len() > 0)
}

/// The first thing SQLite writes to a new till.db is this one page, with no tables.
const FIRST_WRITE: u64 = 4096;

/// Looks at a file that has something in it, and says why the ordinary open must not
/// follow. That open changes files even when the key is wrong: it plays back a `-journal`
/// (which can empty the file) and, on closing, folds in a `-wal`.
fn refuse_open(db: &Path, size: u64, key: &str, finished: bool, printed: &Numbers) -> Option<OpenFail> {
    if has_beside(db, "-wal") && !has_beside(db, "-journal") {
        if let Some(fail) = wal_problem(db, key) {
            return Some(fail);
        }
    }
    let look = look_first(db, key, printed);
    match &look {
        Ok(Err(fail)) => return Some(fail.clone()),
        // also a first write torn by a power cut: it cannot be told from a wrong key, so the
        // caller goes by the first-setup files
        Err(e) if e.sqlite_error_code() == Some(ErrorCode::NotADatabase) => return Some(OpenFail::KeyWrong(db.into())),
        Ok(Ok(true)) if finished => return Some(OpenFail::EmptyFile { db: db.into(), finished }),
        // Any other failure (file in use by this till's other thread) is left to the
        // ordinary open, which handles it.
        _ => {}
    }
    // The till keeps a -journal only during its very first write. SQLite may undo that one:
    // the key opens the file and there is nothing in it. Beside anything else it is not ours.
    // The one other -journal of ours: a data file put back in SQLite's older mode is switched
    // to WAL at the first open (`prepare`), and that writes one.
    let wal = has_beside(db, "-wal");
    let first_write = size <= FIRST_WRITE && matches!(look, Ok(Ok(true))) && !wal;
    let ours = || first_write || (matches!(look, Ok(Ok(false))) && !wal && undoes_only_the_wal_switch(db, key).unwrap_or(false));
    if has_beside(db, "-journal") && !ours() {
        return Some(OpenFail::Io(format!("{DB_FILE}-journal should not be there: opening the data file with it could undo saved bills")));
    }
    None
}

/// Would playing back the `-journal` undo a cut-off switch to WAL mode and nothing else?
/// Anything that is not exactly that is refused:
/// * the journal is whole and holds page 1 only (`only_page_1`);
/// * tried on a copy, every other page stays the same byte for byte, and page 1 differs in
///   nothing but the bytes that the switch writes (`only_the_switch`);
/// * the copy passes the full `integrity_check` and has the same bills as the file.
///
/// The copy of both files (they are encrypted) is in the system's temp folder, not in the
/// data folder: this may end in a refusal, which must leave the data folder as it was, and a
/// copy left there by a kill could be taken for the till's data.
fn undoes_only_the_wal_switch(db: &Path, key: &str) -> Result<bool, Box<dyn std::error::Error>> {
    let journal = db.with_file_name(format!("{DB_FILE}-journal"));
    // the longest that can be ours: the largest header, one page and 8 bytes
    if std::fs::metadata(&journal)?.len() > 65_536 + FIRST_WRITE + 8 || !only_page_1(&std::fs::read(&journal)?, std::fs::metadata(db)?.len()) {
        return Ok(false);
    }
    struct Temp(PathBuf);
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = crate::folder::remove_own(&self.0, UNDO_MARKER, &UNDO_FILES);
        }
    }
    let t = Temp(make_undo_folder(&std::env::temp_dir())?);
    let copy = t.0.join(DB_FILE);
    std::fs::copy(db, &copy)?;
    std::fs::copy(&journal, t.0.join(format!("{DB_FILE}-journal")))?;
    crate::store::chaos_pause();
    {
        let c = Connection::open(&copy)?;
        apply_key(&c, key)?;
        readable(&c)?; // plays it back
        let mode: String = c.query_row("PRAGMA journal_mode", [], |r| r.get(0))?;
        let whole: String = c.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
        if mode != "delete" || whole != "ok" {
            return Ok(false);
        }
    }
    Ok(same_after_page_1(db, &copy)? && only_the_switch(&page_1(&copy, key)?, &page_1(db, key)?) && bills(db, key)? == bills(&copy, key)?)
}

/// Is this SQLite undo file whole, does it hold page 1 once and nothing else, and does it
/// leave the file's length alone? Layout: https://www.sqlite.org/fileformat2.html#the_rollback_journal
fn only_page_1(journal: &[u8], db_len: u64) -> bool {
    const PAGE: usize = FIRST_WRITE as usize;
    let n = |at: usize| journal.get(at..at + 4).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]));
    let (Some(nonce), Some(pages), Some(sector), Some(page_size)) = (n(12), n(16), n(20), n(24)) else { return false };
    let header = sector as usize;
    if !(512..=65_536).contains(&sector)
        || !sector.is_power_of_two()
        || page_size as usize != PAGE
        || u64::from(pages) * FIRST_WRITE != db_len
    {
        return false;
    }
    // one record: page number, page, checksum
    let whole = journal.len() == header + PAGE + 8 && n(header) == Some(1) && {
        let page = &journal[header + 4..header + 4 + PAGE];
        let sum = (1..).map_while(|k| PAGE.checked_sub(200 * k).filter(|at| *at > 0)).fold(nonce, |sum, at| sum.wrapping_add(page[at].into()));
        n(header + 4 + PAGE) == Some(sum)
    };
    // The mark and the number of records come last, before SQLite touches the data file.
    match &journal[..12] {
        [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7, 0, 0, 0, 1] => whole,
        // Stopped before that: SQLite sees nothing to play back. The record is there, or a
        // part of it.
        [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] => whole || (header..header + PAGE + 8).contains(&journal.len()) && n(header).is_none_or(|page| page == 1),
        _ => false,
    }
}

// SQLite has no way to hand out one decrypted page, only the whole file. So page 1 is
// decrypted here, with the OpenSSL that is linked in with SQLCipher anyway.
extern "C" {
    fn EVP_CIPHER_CTX_new() -> *mut std::ffi::c_void;
    fn EVP_CIPHER_CTX_free(c: *mut std::ffi::c_void);
    fn EVP_aes_256_cbc() -> *const std::ffi::c_void;
    fn EVP_DecryptInit_ex(c: *mut std::ffi::c_void, cipher: *const std::ffi::c_void, engine: *mut std::ffi::c_void, key: *const u8, iv: *const u8) -> i32;
    fn EVP_CIPHER_CTX_set_padding(c: *mut std::ffi::c_void, on: i32) -> i32;
    fn EVP_DecryptUpdate(c: *mut std::ffi::c_void, to: *mut u8, len: *mut i32, from: *const u8, from_len: i32) -> i32;
}

/// Page 1 decrypted, but for the 80 bytes at its end that belong to the encryption. Only page
/// 1 is read. Its first 16 bytes stay as they are in the file: SQLCipher keeps its salt there.
/// The caller has opened the file with this key, so SQLCipher has checked the page.
fn page_1(db: &Path, key: &str) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    use std::io::Read;
    let mut page = [0u8; FIRST_WRITE as usize];
    std::fs::File::open(db)?.read_exact(&mut page)?;
    decrypt_page_1(&page, key)
}

fn decrypt_page_1(page: &[u8; FIRST_WRITE as usize], key: &str) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    const DATA: usize = FIRST_WRITE as usize - 80;
    let mut k = [0u8; 32];
    if key.len() != 64 || !key.is_ascii() {
        return Err("the key is not in the expected form".into());
    }
    for (i, b) in k.iter_mut().enumerate() {
        *b = u8::from_str_radix(&key[2 * i..2 * i + 2], 16)?;
    }
    let mut out = page[..DATA].to_vec();
    let mut len = 0;
    // SAFETY: key 32 and start value 16 bytes long; without padding a decrypt of whole blocks
    // writes as many bytes as it reads, and both ranges are DATA - 16 long.
    let ok = unsafe {
        let c = EVP_CIPHER_CTX_new();
        let ok = !c.is_null()
            && EVP_DecryptInit_ex(c, EVP_aes_256_cbc(), std::ptr::null_mut(), k.as_ptr(), page[DATA..DATA + 16].as_ptr()) == 1
            && EVP_CIPHER_CTX_set_padding(c, 0) == 1
            && EVP_DecryptUpdate(c, out[16..].as_mut_ptr(), &mut len, page[16..].as_ptr(), (DATA - 16) as i32) == 1;
        EVP_CIPHER_CTX_free(c);
        ok
    };
    crate::secret::wipe(&mut k);
    // page size 4096, 80 bytes kept free, and three numbers that never change
    if !ok || len as usize != DATA - 16 || out[16..18] != [16, 0] || out[20..24] != [80, 64, 32, 32] {
        return Err("page 1 is not as SQLCipher 4 writes it".into());
    }
    Ok(out)
}

/// `now` is `old` itself, or `old` after the switch to WAL mode. The switch writes these
/// bytes of page 1 and no others (https://www.sqlite.org/fileformat2.html#the_database_header):
/// * 18 and 19, the format's write and read version: 1 becomes 2;
/// * 24-27, the change counter: a new one (in an encrypted file not simply one more, because
///   SQLite counts up from the encrypted bytes);
/// * 92-95, the change counter for which 96-99 is valid: the same as the counter;
/// * 96-99, the version number of the SQLite that wrote it.
fn only_the_switch(old: &[u8], now: &[u8]) -> bool {
    if old == now {
        return true;
    }
    old.len() == now.len()
        && old.len() > 100
        && (0..old.len()).all(|at| old[at] == now[at] || matches!(at, 18 | 19 | 24..=27 | 92..=99))
        && old[18..20] == [1, 1]
        && now[18..20] == [2, 2]
        && now[92..96] == now[24..28]
}

/// How many bills, and the number of the last one. Changes nothing.
fn bills(db: &Path, key: &str) -> rusqlite::Result<(i64, Option<String>)> {
    open_immutable(db, key)?.query_row("SELECT COUNT(*), (SELECT number FROM bills ORDER BY rowid DESC LIMIT 1) FROM bills", [], |r| Ok((r.get(0)?, r.get(1)?)))
}

fn open_immutable(db: &Path, key: &str) -> rusqlite::Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let c = Connection::open_with_flags(immutable_uri(db)?, flags)?;
    apply_key(&c, key)?;
    Ok(c)
}

const UNDO_FOLDER: &str = "bookledger-till-undo-";
/// Made first in every such folder. Without it the folder is not ours to remove.
const UNDO_MARKER: &str = ".bookledger-undo-copy";
/// Older than this, a folder of ours in the temp folder was left by a till that was killed.
const UNDO_FOLDER_STALE: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// Makes a new folder that only this user can open, with the marker in it. On Unix that is
/// mode 0700. On Windows it takes the access of the temp folder, which by default is inside
/// the user's profile: the user, SYSTEM and administrators.
fn make_undo_folder(temp: &Path) -> std::io::Result<PathBuf> {
    static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let mut b = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
    loop {
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let p = temp.join(format!("{UNDO_FOLDER}{}-{n}", std::process::id()));
        match b.create(&p) {
            Ok(()) => {
                std::fs::File::create_new(p.join(UNDO_MARKER))?;
                return Ok(p);
            }
            // never a folder that is already there: it may be someone else's, or a link
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
}

/// All that such a folder may hold, but for the marker.
const UNDO_FILES: [&str; 4] = ["till.db", "till.db-journal", "till.db-wal", "till.db-shm"];

/// A data folder with a name like our temp copies is refused: the till removes those.
pub fn folder_problem(dir: &Path) -> Option<OpenFail> {
    let ours = |p: &Path| p.file_name().is_some_and(|n| n.to_string_lossy().to_lowercase().starts_with(UNDO_FOLDER));
    let real = std::fs::canonicalize(dir).ok();
    (ours(dir) || real.is_some_and(|p| ours(&p))).then(|| {
        OpenFail::Io(format!(
            "The till's data cannot be kept in {}: folder names that start with {UNDO_FOLDER} are for temporary copies, which the till removes. Rename the folder, or choose another one",
            dir.display()
        ))
    })
}

/// At the start of the till: removes the copies that a killed till left in the temp folder.
pub fn remove_stale_undo_folders() {
    sweep_undo_folders(&std::env::temp_dir(), std::time::SystemTime::now());
}

/// Only folders directly in `temp`, named as `make_undo_folder` names them, in which nothing
/// has changed for a while: another till may be using a newer one. `folder::remove_ours` looks
/// inside and removes through an open handle, so a folder swapped in meanwhile is safe.
fn sweep_undo_folders(temp: &Path, now: std::time::SystemTime) {
    let named = |name: &str| {
        let number = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
        name.strip_prefix(UNDO_FOLDER).and_then(|r| r.split_once('-')).is_some_and(|(pid, n)| number(pid) && number(n))
    };
    let old = |t: std::time::SystemTime| now.duration_since(t).is_ok_and(|age| age > UNDO_FOLDER_STALE);
    let Ok(all) = std::fs::read_dir(temp) else { return };
    for name in all.flatten().filter_map(|e| e.file_name().into_string().ok()).filter(|n| named(n)) {
        if let Err(why) = crate::folder::remove_ours(temp, &name, UNDO_MARKER, &UNDO_FILES, &old, &|| {}) {
            log::warn!("could not remove {}: {why}", temp.join(name).display());
        }
    }
}

/// Same length, and the same bytes from the second page on.
fn same_after_page_1(a: &Path, b: &Path) -> std::io::Result<bool> {
    use std::io::{BufReader, Read, Seek, SeekFrom};
    let (a, b) = (std::fs::File::open(a)?, std::fs::File::open(b)?);
    let mut left = a.metadata()?.len();
    if left != b.metadata()?.len() {
        return Ok(false);
    }
    left = left.saturating_sub(FIRST_WRITE);
    let (mut a, mut b) = (BufReader::new(a), BufReader::new(b));
    a.seek(SeekFrom::Start(FIRST_WRITE))?;
    b.seek(SeekFrom::Start(FIRST_WRITE))?;
    let (mut x, mut y) = (vec![0u8; 1 << 16], vec![0u8; 1 << 16]);
    while left > 0 {
        let n = left.min(x.len() as u64) as usize;
        a.read_exact(&mut x[..n])?;
        b.read_exact(&mut y[..n])?;
        if x[..n] != y[..n] {
            return Ok(false);
        }
        left -= n as u64;
    }
    Ok(true)
}

/// Puts the torn first write of a first setup aside, so that the setup can start again.
/// Nothing is deleted. The `-journal` goes first: cut off in between, the next start finds
/// the same torn file and goes on; the other way round an old undo file would lie beside
/// the new till.db.
fn put_aside(dir: &Path, now_unix: i64) -> std::io::Result<()> {
    let t = bookledger_core::clock::Stamp::from_unix(now_unix, 0);
    let when = format!("{:04}{:02}{:02}-{:02}{:02}Z", t.year, t.month, t.day, t.hour, t.minute);
    for name in [format!("{DB_FILE}-journal"), DB_FILE.to_string()] {
        let from = dir.join(&name);
        crate::store::chaos_pause();
        if !from.exists() {
            continue;
        }
        // a rename would replace a file that is already there
        let to = (1..)
            .map(|n| dir.join(if n == 1 { format!("{name}.torn-{when}") } else { format!("{name}.torn-{when}-{n}") }))
            .find(|p| !p.exists())
            .expect("a free name");
        std::fs::rename(&from, to)?;
        #[cfg(unix)]
        std::fs::File::open(dir)?.sync_all()?;
    }
    crate::store::chaos_pause();
    Ok(())
}

/// `file:///...?immutable=1` for a path on any system.
pub(crate) fn immutable_uri(db: &Path) -> rusqlite::Result<String> {
    let p = std::path::absolute(db).ok().and_then(|p| p.to_str().map(str::to_owned)).ok_or_else(|| rusqlite::Error::InvalidPath(db.into()))?;
    let p = if cfg!(windows) { p.replace('\\', "/") } else { p };
    let mut uri = String::from(if p.starts_with('/') { "file://" } else { "file:///" });
    for b in p.bytes() {
        match b {
            b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'/' | b':' | b'-' | b'_' | b'.' | b'~' => uri.push(b as char),
            _ => uri.push_str(&format!("%{b:02X}")),
        }
    }
    uri.push_str("?immutable=1");
    Ok(uri)
}

/// None = there is no such file.
fn file_size(file: &Path) -> Result<Option<u64>, OpenFail> {
    match std::fs::metadata(file) {
        Ok(m) => Ok(Some(m.len())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(OpenFail::Io(format!("{}: {e}", file.display()))),
    }
}

/// What the data folder says about the first setup.
struct Setup {
    /// The marker is there and nothing says that the setup ended.
    running: bool,
    /// Something says that it ended: `DONE_FILE`, or a `-wal`, which only a till.db with
    /// tables in it can have had.
    finished: bool,
}

impl Setup {
    fn read(dir: &Path, printed: &Numbers) -> Setup {
        // a number in `last-bill` proves it too: that till has sold
        let finished = dir.join(DONE_FILE).exists() || has_beside(&dir.join(DB_FILE), "-wal") || !printed.is_empty();
        Setup { running: !finished && dir.join(SETUP_FILE).exists(), finished }
    }
}

/// Why the till must not go on with this mix of file, key and first-setup files.
fn lost(db: &Path, size: Option<u64>, has_key: bool, setup: &Setup) -> Option<OpenFail> {
    let (db, finished) = (db.to_path_buf(), setup.finished);
    match (size, has_key) {
        (Some(1..), true) => None,
        (Some(1..), false) => Some(OpenFail::KeyMissing(db)),
        _ if setup.running => None,
        (Some(0), false) => Some(OpenFail::KeyMissing(db)),
        (Some(0), true) => Some(OpenFail::EmptyFile { db, finished }),
        (None, has_key) if has_key || finished => Some(OpenFail::MissingFile { db, finished }),
        (None, _) => None,
    }
}

/// For `--status`, which must never make a till: Ok(false) = no till was set up here yet.
/// Only reads. While a first setup is running, one page is not a till yet.
pub fn has_till(dir: &Path, src: &KeySource) -> Result<bool, OpenFail> {
    if let Some(fail) = folder_problem(dir) {
        return Err(fail);
    }
    let db = dir.join(DB_FILE);
    let size = file_size(&db)?;
    let mut key = load_key(src, &db).map_err(OpenFail::KeyStore)?;
    let setup = Setup::read(dir, &printed(dir)?.numbers);
    let fail = lost(&db, size, key.is_some(), &setup);
    if let Some(k) = key.as_mut() {
        crate::secret::wipe_string(k);
    }
    let nothing = if setup.running { FIRST_WRITE } else { 0 };
    fail.map_or(Ok(size.is_some_and(|n| n > nothing)), Err)
}

fn printed(dir: &Path) -> Result<Printed, OpenFail> {
    lastbill::read(dir).map_err(|e| OpenFail::Io(format!("{}: {e}", dir.join(lastbill::LAST_BILL_FILE).display())))
}

/// Makes the first-setup marker, on the disk before the key is stored.
fn mark_setup(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    make_file(dir, SETUP_FILE)
}

/// Makes an empty file that is still there after a power cut.
fn make_file(dir: &Path, name: &str) -> std::io::Result<()> {
    std::fs::File::create(dir.join(name))?.sync_all()?;
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    Ok(())
}

fn had_last_bill(dir: &Path) -> bool {
    std::fs::read(dir.join(DONE_FILE)).is_ok_and(|b| b == lastbill::LAST_BILL_FILE.as_bytes())
}

/// After a good open: records that the setup ended, then removes the marker. What fails is
/// tried again at the next start; [`setup_problem`] says so on the screen.
fn finish_setup(dir: &Path) {
    let done = dir.join(DONE_FILE);
    // It also says that `last-bill` was there: an older till.db does not know that.
    if !had_last_bill(dir) && dir.join(lastbill::LAST_BILL_FILE).is_file() {
        let _ = std::fs::write(&done, lastbill::LAST_BILL_FILE).and_then(|()| std::fs::File::options().write(true).open(&done)?.sync_all());
    } else if !done.exists() {
        let _ = make_file(dir, DONE_FILE);
    }
    if dir.join(SETUP_FILE).exists() {
        let _ = std::fs::remove_file(dir.join(SETUP_FILE));
    }
}

/// After a good open: the line to show if the first-setup marker would not go away. The
/// till works; support should remove the file.
pub fn setup_problem(dir: &Path) -> Option<String> {
    let marker = dir.join(SETUP_FILE);
    marker.exists().then(|| format!("Could not remove {}. Billing works. Tell bookledger support.", marker.display()))
}

/// For a restore: may this till use the backup copy `file`? Call it BEFORE the copy
/// replaces anything; it changes nothing. (The till has no restore yet. A copy put in
/// place by hand is checked by `open_till_store` like any other file.) The restore must also
/// switch the copy to WAL mode BEFORE it puts it in place: docs/till-support.md.
pub fn check_backup(file: &Path, key: &crate::secret::SecretBytes) -> Result<(), OpenFail> {
    if file_size(file)? == Some(0) {
        return Err(OpenFail::EmptyFile { db: file.into(), finished: true });
    }
    let mut hex: String = key.bytes().iter().map(|x| format!("{x:02x}")).collect();
    let r = look_first(file, &hex, &Numbers::new());
    crate::secret::wipe_string(&mut hex);
    match r {
        Ok(v) => v.map(|_| ()),
        Err(e) if e.sqlite_error_code() == Some(ErrorCode::NotADatabase) => Err(OpenFail::KeyWrong(file.into())),
        Err(e) => Err(OpenFail::Io(e.to_string())),
    }
}

/// Opens (or on first run creates) the till's database in `dir`.
pub fn open_till_store(dir: &Path, src: &KeySource, now_unix: i64) -> Result<SqlStore, OpenFail> {
    open_store(dir, src, now_unix, true)
}

/// The same while another process, the running till, has it open (`--status`): without the
/// upkeep that only one may do.
pub fn open_beside_the_till(dir: &Path, src: &KeySource, now_unix: i64) -> Result<SqlStore, OpenFail> {
    open_store(dir, src, now_unix, false)
}

fn open_store(dir: &Path, src: &KeySource, now_unix: i64, alone: bool) -> Result<SqlStore, OpenFail> {
    if let Some(fail) = folder_problem(dir) {
        return Err(fail);
    }
    let db = dir.join(DB_FILE);
    let size = file_size(&db)?;
    // Before the database: a bill saved meanwhile by this till's other thread is in the
    // database first, so it can only be ahead.
    let printed = printed(dir)?;
    let setup = Setup::read(dir, &printed.numbers);
    let mut key = load_key(src, &db).map_err(OpenFail::KeyStore)?;
    if let Some(fail) = lost(&db, size, key.is_some(), &setup) {
        if let Some(k) = key.as_mut() {
            crate::secret::wipe_string(k);
        }
        return Err(fail);
    }
    let size = size.unwrap_or(0);
    if size == 0 && !setup.running {
        mark_setup(dir).map_err(|e| OpenFail::Io(format!("{}: {e}", dir.join(SETUP_FILE).display())))?;
    }
    let mut key = match key {
        Some(k) => k,
        None => {
            // First run: store the key, read it back, and only then make the file.
            let k = new_key().map_err(OpenFail::KeyStore)?;
            store_key(src, &db, &k).map_err(OpenFail::KeyStore)?;
            match load_key(src, &db).map_err(OpenFail::KeyStore)? {
                Some(back) if back == k => k,
                _ => return Err(OpenFail::KeyStore("the key could not be read back after saving it".into())),
            }
        }
    };
    // This till's other thread has the file open: it has been looked at. A second
    // look in the middle of its work could see till.db and the -wal at two different moments.
    let here = OpenHere::new(&db);
    let first = here.first && alone;
    if size > 0 && here.first {
        // finished: not from a -wal here, a first setup cut off after its tables has one too
        let fail = match refuse_open(&db, size, &key, dir.join(DONE_FILE).exists() || !printed.numbers.is_empty(), &printed.numbers) {
            // One page at most, in a setup that never ended (`running`: the marker is there,
            // no setup-done, no -wal): a torn first write, or the wrong key for a file with
            // no bill in it. The same key goes on: its spare copy may be on the server.
            Some(OpenFail::KeyWrong(_)) if setup.running && size <= FIRST_WRITE => {
                put_aside(dir, now_unix).err().map(|e| OpenFail::Io(format!("{}: {e}", db.display())))
            }
            other => other,
        };
        if let Some(fail) = fail {
            crate::secret::wipe_string(&mut key);
            return Err(fail);
        }
    }
    let mut c = Connection::open(&db).map_err(|e| OpenFail::Io(e.to_string()))?;
    let applied = apply_key(&c, &key).and_then(|()| if alone { SqlStore::fold_helper(&db, &key).map(Some) } else { Ok(None) });
    crate::secret::wipe_string(&mut key);
    let helper = applied.map_err(|e| OpenFail::Io(e.to_string()))?;
    if let Err(e) = readable(&c) {
        return Err(match e.sqlite_error_code() {
            Some(ErrorCode::NotADatabase) => OpenFail::KeyWrong(db),
            _ => OpenFail::Io(e.to_string()),
        });
    }
    // Again on the real connection, for when the look above was not possible.
    check_version(&c).map_err(|e| OpenFail::Io(e.to_string()))?.map_err(|p| OpenFail::version(&db, p))?;
    if let Some(fail) = behind(&db, &printed.numbers, &c) {
        return Err(fail);
    }
    prepare(&mut c).map_err(|e| OpenFail::Io(e.to_string()))?;
    let mut s = SqlStore::from_connection(c);
    s.helper = helper;
    s.seed_if_empty(now_unix).map_err(|e| OpenFail::Io(e.to_string()))?;
    if first {
        s.new_generation().map_err(|e| OpenFail::Io(e.to_string()))?;
    }
    keep_last_bill(dir, printed, &mut s, first);
    s.open_here = Some(here);
    finish_setup(dir);
    Ok(s)
}

/// In the settings from the first time `last-bill` is there: from then on it must be there.
const LAST_BILL_SETTING: &str = "last_bill_file";

/// Opens `last-bill` for the store. A failure does not stop the till: the bills are safe in
/// the database, and the till says it (`TillStore::take_problem`).
fn keep_last_bill(dir: &Path, printed: Printed, s: &mut SqlStore, first: bool) {
    let known = s.setting(LAST_BILL_SETTING).is_some();
    let r = numbers(s.conn()).map_err(|e| e.to_string()).and_then(|n| {
        if !printed.whole && !n.is_empty() && (known || had_last_bill(dir)) {
            // Before the file is there again, so that a stop in between does not lose the
            // question. It stays until someone answers it.
            s.set_setting(REMADE_SETTING, &lastbill::newest(&n)).map_err(|e| e.to_string())?;
        }
        LastBill::open(dir, printed, &n, first).map_err(|e| e.to_string())
    });
    match r {
        Ok(l) => {
            s.last_bill = Some(l);
            if !known {
                let _ = s.set_setting(LAST_BILL_SETTING, "1");
            }
        }
        Err(e) => {
            // said now and again at every bill
            s.problem = Some(crate::store::last_bill_problem(&e));
            s.no_last_bill = Some(e);
        }
    }
}

/// `last-bill` was gone or damaged and was made again: the last numbers in the data at that
/// time, until someone has compared them with the last printed bill.
pub(crate) const REMADE_SETTING: &str = "last_bill_remade";

/// Data files that this process has open, so that only the first open looks at them.
static OPEN: std::sync::Mutex<Vec<PathBuf>> = std::sync::Mutex::new(Vec::new());

pub(crate) struct OpenHere {
    db: PathBuf,
    first: bool,
}

impl OpenHere {
    fn new(db: &Path) -> OpenHere {
        let db = db.parent().and_then(|d| std::fs::canonicalize(d).ok()).map_or_else(|| db.into(), |d| d.join(DB_FILE));
        let mut open = OPEN.lock().unwrap_or_else(|e| e.into_inner());
        let first = !open.contains(&db);
        open.push(db.clone());
        OpenHere { db, first }
    }
}

impl Drop for OpenHere {
    fn drop(&mut self) {
        let mut open = OPEN.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(i) = open.iter().position(|p| *p == self.db) {
            open.swap_remove(i);
        }
    }
}

/// The database key of the till whose data folder is `dir`, as raw bytes (wiped when
/// dropped), for the spare copy on the server. Errors never contain the key.
pub fn database_key(dir: &Path, src: &KeySource) -> Result<crate::secret::SecretBytes, String> {
    let mut hex = load_key(src, &dir.join(DB_FILE)).map_err(|e| format!("the credential store failed: {e}"))?.ok_or("there is no database key on this PC")?;
    let ok = hex.len() == 64 && hex.bytes().all(|b| b.is_ascii_hexdigit());
    let mut out = Vec::with_capacity(32);
    if ok {
        for pair in hex.as_bytes().chunks(2) {
            let d = |c: u8| (c as char).to_digit(16).unwrap_or(0) as u8;
            out.push(d(pair[0]) << 4 | d(pair[1]));
        }
    }
    crate::secret::wipe_string(&mut hex);
    if !ok {
        return Err("the database key is not in the expected form".into());
    }
    Ok(crate::secret::SecretBytes::new(out))
}

/// Writes, reads back and deletes a throwaway entry in the OS credential store.
/// Used by the self-test to show whether the store works on this machine.
pub fn probe_os_store() -> Result<(), String> {
    let e = keyring::Entry::new(SERVICE, "selftest-probe").map_err(|e| e.to_string())?;
    let v = new_key()?;
    e.set_password(&v).map_err(|e| format!("set: {e}"))?;
    let back = e.get_password().map_err(|e| format!("get: {e}"))?;
    e.delete_credential().map_err(|e| format!("delete: {e}"))?;
    if back != v {
        return Err("read back a different value".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::TillStore;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("till-secure-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn first_run_creates_an_encrypted_file_and_reopens() {
        let d = tmp("first");
        let src = KeySource::TestFile(d.join("test.key"));
        {
            let s = open_till_store(&d, &src, 1_797_046_320).unwrap();
            assert!(s.product_count() > 200);
        }
        let s = open_till_store(&d, &src, 1_797_046_320).unwrap();
        assert!(s.product_count() > 200);
        drop(s);
        // no readable text in the file
        let bytes = std::fs::read(d.join(DB_FILE)).unwrap();
        assert!(!bytes.windows(10).any(|w| w == b"Wheat atta"), "plaintext found");
        assert!(!bytes.starts_with(b"SQLite format 3"));
        // without the key: unreadable
        let c = Connection::open(d.join(DB_FILE)).unwrap();
        assert!(readable(&c).is_err());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn missing_key_never_replaces_an_existing_file() {
        let d = tmp("missing");
        let key = d.join("test.key");
        let src = KeySource::TestFile(key.clone());
        drop(open_till_store(&d, &src, 0).unwrap());
        let before = std::fs::metadata(d.join(DB_FILE)).unwrap().len();
        std::fs::remove_file(&key).unwrap();
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::KeyMissing(d.join(DB_FILE))));
        assert!(!key.exists(), "no new key was made");
        assert_eq!(std::fs::metadata(d.join(DB_FILE)).unwrap().len(), before, "file untouched");
        // a different key: refused, file untouched
        std::fs::write(&key, "00".repeat(32)).unwrap();
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::KeyWrong(d.join(DB_FILE))));
        let _ = std::fs::remove_dir_all(&d);
    }

    /// A crash left bills in the -wal, and the key in the safe store is wrong.
    #[test]
    fn a_wrong_key_changes_nothing_and_the_right_key_still_finds_the_wal() {
        for with_shm in [true, false] {
            let (d, src) = folder("wrong-key-src", "");
            let mut s = open_till_store(&d, &src, 0).unwrap();
            s.set_setting("k", "only in the wal").unwrap();
            // copy the files while they are open: what a power cut leaves
            let left = tmp("wrong-key");
            std::fs::create_dir_all(&left).unwrap();
            for f in ["till.db", "till.db-wal", "test.key"] {
                std::fs::copy(d.join(f), left.join(f)).unwrap();
            }
            if with_shm {
                std::fs::write(left.join("till.db-shm"), vec![7u8; 32768]).unwrap();
            }
            // the value really is only in the -wal
            let main_only = tmp("wrong-key-main");
            std::fs::create_dir_all(&main_only).unwrap();
            std::fs::copy(left.join(DB_FILE), main_only.join(DB_FILE)).unwrap();
            assert_eq!(open_till_store(&main_only, &src, 0).unwrap().setting("k"), None);

            let wrong = d.join("wrong.key");
            std::fs::write(&wrong, "00".repeat(32)).unwrap();
            let before = snapshot(&left);
            assert_eq!(open_till_store(&left, &KeySource::TestFile(wrong), 0).err(), Some(OpenFail::KeyWrong(left.join(DB_FILE))));
            assert!(snapshot(&left) == before, "a file changed, appeared or went (shm={with_shm})");

            let right = open_till_store(&left, &src, 0).unwrap();
            assert_eq!(right.setting("k").as_deref(), Some("only in the wal"));
            drop((s, right));
            for x in [&d, &left, &main_only] {
                let _ = std::fs::remove_dir_all(x);
            }
        }
    }

    /// A cut or overwritten start of the file looks like a wrong key, and is left alone.
    #[test]
    fn a_damaged_start_of_the_file_is_refused_and_not_touched() {
        for (i, damage) in [
            (|b: &mut Vec<u8>| b.truncate(100)) as fn(&mut Vec<u8>),
            |b| b.truncate(2000),
            |b| b[..4096].fill(0),
            |b| b[1000] ^= 1,
            |b| b.fill(b'x'),
        ]
        .iter()
        .enumerate()
        {
            for with_wal in [false, true] {
                let (d, src) = folder(&format!("cut{i}{with_wal}"), "");
                let mut bytes = std::fs::read(d.join(DB_FILE)).unwrap();
                damage(&mut bytes);
                std::fs::write(d.join(DB_FILE), bytes).unwrap();
                if with_wal {
                    std::fs::write(d.join("till.db-wal"), b"not a real one").unwrap();
                }
                let before = snapshot(&d);
                assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::KeyWrong(d.join(DB_FILE))), "damage {i}, wal={with_wal}");
                assert!(snapshot(&d) == before, "damage {i}, wal={with_wal}: a file changed, appeared or went");
                let _ = std::fs::remove_dir_all(&d);
            }
        }
    }

    /// An SQLite undo file by hand: the database had `pages` pages, and `saved` are the old
    /// contents of page 1, 2, ...
    fn undo_file(pages: u32, saved: &[[u8; 4096]]) -> Vec<u8> {
        let mut j = vec![0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7];
        for n in [saved.len() as u32, 1, pages, 512, 4096] {
            j.extend(n.to_be_bytes());
        }
        j.resize(512, 0);
        for (i, page) in saved.iter().enumerate() {
            j.extend((i as u32 + 1).to_be_bytes());
            j.extend(page);
            // SQLite's checksum: the nonce (1) plus every 200th byte from the end
            let sum = (1..=20).map(|k| page[4096 - 200 * k] as u32).sum::<u32>() + 1;
            j.extend(sum.to_be_bytes());
        }
        j
    }

    /// A till.db with only what SQLite writes first.
    fn first_write(d: &Path) {
        raw(d).pragma_update(None, "journal_mode", "WAL").unwrap();
        assert_eq!(std::fs::metadata(d.join(DB_FILE)).unwrap().len(), FIRST_WRITE);
    }

    /// Undo files beside a used till.db: playing one back empties or breaks the file.
    #[test]
    fn an_undo_file_beside_a_used_till_is_never_played_back() {
        for (journal, pages, saved) in [("0 pages", 0u32, vec![]), ("1 page", 1, vec![]), ("old pages", 3, vec![[9u8; 4096], [8; 4096]])] {
            for marker in [false, true] {
                for done in [false, true] {
                    for wal in [false, true] {
                        for right_key in [false, true] {
                            let case = format!("{journal}, marker={marker}, done={done}, wal={wal}, right key={right_key}");
                            let (src_dir, src) = folder("undo-src", "");
                            let mut s = open_till_store(&src_dir, &src, 0).unwrap();
                            s.set_setting("k", "v").unwrap();
                            let d = tmp("undo");
                            std::fs::create_dir_all(&d).unwrap();
                            if !wal {
                                drop(s); // closing folds the -wal in
                            }
                            std::fs::copy(src_dir.join(DB_FILE), d.join(DB_FILE)).unwrap();
                            if wal {
                                std::fs::copy(src_dir.join("till.db-wal"), d.join("till.db-wal")).unwrap();
                            }
                            std::fs::write(d.join("till.db-journal"), undo_file(pages, &saved)).unwrap();
                            if marker {
                                std::fs::write(d.join(SETUP_FILE), b"").unwrap();
                            }
                            if done {
                                std::fs::write(d.join(DONE_FILE), b"").unwrap();
                            }
                            let key = if right_key { std::fs::read_to_string(src_dir.join("test.key")).unwrap() } else { "00".repeat(32) };
                            std::fs::write(d.join("test.key"), key).unwrap();
                            let before = snapshot(&d);
                            let r = open_till_store(&d, &KeySource::TestFile(d.join("test.key")), 0).err();
                            if right_key {
                                assert!(matches!(r, Some(OpenFail::Io(_))), "{case}: {r:?}");
                            } else {
                                assert_eq!(r, Some(OpenFail::KeyWrong(d.join(DB_FILE))), "{case}");
                            }
                            assert!(snapshot(&d) == before, "{case}: a file changed, appeared or went");
                            // without the undo file the right key still finds everything
                            if right_key {
                                std::fs::remove_file(d.join("till.db-journal")).unwrap();
                                assert_eq!(open_till_store(&d, &KeySource::TestFile(d.join("test.key")), 0).unwrap().setting("k").as_deref(), Some("v"), "{case}");
                            }
                            let _ = std::fs::remove_dir_all(&d);
                            let _ = std::fs::remove_dir_all(&src_dir);
                        }
                    }
                }
            }
        }
    }

    /// A folder where a power cut tore the first write: marker, key, torn page, undo file.
    fn torn_setup(name: &str) -> (PathBuf, KeySource) {
        let d = tmp(name);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(SETUP_FILE), b"").unwrap();
        std::fs::write(d.join("test.key"), "11".repeat(32)).unwrap();
        first_write(&d);
        let mut b = std::fs::read(d.join(DB_FILE)).unwrap();
        b[2048..].fill(0);
        std::fs::write(d.join(DB_FILE), b).unwrap();
        std::fs::write(d.join("till.db-journal"), undo_file(0, &[])).unwrap();
        let src = KeySource::TestFile(d.join("test.key"));
        (d, src)
    }

    /// Names and bytes of what was put aside, `till.db` first.
    fn aside(d: &Path) -> Vec<(String, Vec<u8>)> {
        let mut v: Vec<_> = snapshot(d).into_iter().filter(|f| f.0.contains(".torn-")).map(|f| (f.0, f.1)).collect();
        v.sort_by_key(|f| f.0.contains("-journal"));
        v
    }

    #[test]
    fn a_torn_first_write_is_put_aside_and_setup_starts_again_with_the_same_key() {
        for damage in [|_: &mut Vec<u8>| {}, |b: &mut Vec<u8>| b.truncate(100), |b: &mut Vec<u8>| b.fill(0)] {
            for journal in [true, false] {
                let (d, src) = torn_setup("torn");
                let mut torn = std::fs::read(d.join(DB_FILE)).unwrap();
                damage(&mut torn);
                std::fs::write(d.join(DB_FILE), &torn).unwrap();
                if !journal {
                    std::fs::remove_file(d.join("till.db-journal")).unwrap();
                }
                assert_eq!(has_till(&d, &src), Ok(false), "--status does not start it again");
                // 24 Dec 2026, 10:15 UTC
                let now = 1_798_107_300;
                let s = open_till_store(&d, &src, now).unwrap();
                assert!(s.product_count() > 200);
                drop(s);
                assert_eq!(std::fs::read_to_string(d.join("test.key")).unwrap(), "11".repeat(32), "the same key");
                assert!(d.join(DONE_FILE).exists() && !d.join(SETUP_FILE).exists());
                let mut want = vec![("till.db.torn-20261224-1015Z".to_string(), torn.clone())];
                if journal {
                    want.push(("till.db-journal.torn-20261224-1015Z".into(), undo_file(0, &[])));
                }
                assert!(aside(&d) == want, "{:?}", aside(&d).iter().map(|f| &f.0).collect::<Vec<_>>());

                // torn again in the same minute: the first one is not replaced
                std::fs::remove_file(d.join(DONE_FILE)).unwrap();
                std::fs::write(d.join(SETUP_FILE), b"").unwrap();
                std::fs::write(d.join(DB_FILE), b"another").unwrap();
                assert!(open_till_store(&d, &src, now).is_ok());
                let names: Vec<_> = aside(&d);
                assert!(names.iter().any(|f| f.0 == "till.db.torn-20261224-1015Z" && f.1 == torn));
                assert!(names.iter().any(|f| f.0 == "till.db.torn-20261224-1015Z-2" && f.1 == b"another"));
                let _ = std::fs::remove_dir_all(&d);
            }
        }
    }

    /// Each condition for starting again, missing alone.
    #[test]
    fn a_torn_file_is_refused_and_not_touched_unless_every_condition_holds() {
        let cases: [(&str, fn(&Path)); 4] = [
            ("no marker", |d| std::fs::remove_file(d.join(SETUP_FILE)).unwrap()),
            ("setup-done", |d| std::fs::write(d.join(DONE_FILE), b"").unwrap()),
            ("a -wal with data", |d| std::fs::write(d.join("till.db-wal"), b"x").unwrap()),
            ("one byte too long", |d| {
                let mut b = std::fs::read(d.join(DB_FILE)).unwrap();
                b.push(0);
                std::fs::write(d.join(DB_FILE), b).unwrap();
            }),
        ];
        for (case, change) in cases {
            let (d, src) = torn_setup("torn-not");
            change(&d);
            let before = snapshot(&d);
            assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::KeyWrong(d.join(DB_FILE))), "{case}");
            assert!(snapshot(&d) == before, "{case}: a file changed, appeared or went");
            let _ = std::fs::remove_dir_all(&d);
        }
        // the key opens it: not torn, so nothing is put aside and the setup just goes on
        let (d, src) = torn_setup("torn-opens");
        std::fs::remove_file(d.join(DB_FILE)).unwrap();
        std::fs::remove_file(d.join("till.db-journal")).unwrap();
        first_write(&d);
        assert!(open_till_store(&d, &src, 0).is_ok());
        assert!(aside(&d).is_empty());
        let _ = std::fs::remove_dir_all(&d);
    }

    // ---- kill tests: a real process, killed for real ----

    /// Not a test: the process the kill tests start and kill. Does nothing in a normal run.
    #[test]
    fn child_of_the_kill_tests() {
        let Ok(dir) = std::env::var("TILL_KILL_TEST_DIR").map(PathBuf::from) else { return };
        let src = KeySource::TestFile(dir.join("test.key"));
        if matches!(std::env::var("TILL_KILL_TEST_JOB").as_deref(), Ok("torn" | "undo-copy")) {
            crate::store::CHAOS_PAUSE_US.store(100_000, std::sync::atomic::Ordering::Relaxed);
            let _ = open_till_store(&dir, &src, 0);
            return;
        }
        if let Ok("sell") = std::env::var("TILL_KILL_TEST_JOB").as_deref() {
            // folds the -wal in all the time, slowly, and sells in between
            crate::store::CHAOS_PAUSE_US.store(300, std::sync::atomic::Ordering::Relaxed);
            let mut s = open_till_store(&dir, &src, 0).expect("child open");
            loop {
                sell(&mut s);
                s.new_generation().unwrap();
            }
        }
        if let Ok("fold") = std::env::var("TILL_KILL_TEST_JOB").as_deref() {
            // a long -wal that is folded in all the time, at full speed
            let mut s = open_till_store(&dir, &src, 0).expect("child open");
            loop {
                sell(&mut s);
                s.conn().execute("UPDATE fat SET b = randomblob(4000)", []).unwrap();
                assert!(s.new_generation().unwrap());
            }
        }
        if let Ok("two") = std::env::var("TILL_KILL_TEST_JOB").as_deref() {
            // as in the till: the server link writes and folds on its own connection, at full
            // speed, while bills are saved and folded in here
            let mut s = open_till_store(&dir, &src, 0).expect("child open");
            let mut link = open_till_store(&dir, &src, 0).expect("child open");
            link.let_bills_go_first().unwrap();
            // what the link did: (update or fold, begun, how long; None = not done yet)
            type Steps = Vec<(&'static str, std::time::Instant, Option<std::time::Duration>)>;
            static LINK: std::sync::Mutex<Steps> = std::sync::Mutex::new(Vec::new());
            fn step(what: &'static str, job: impl FnOnce()) {
                let t = std::time::Instant::now();
                LINK.lock().unwrap().push((what, t, None));
                job();
                LINK.lock().unwrap().last_mut().unwrap().2 = Some(t.elapsed());
            }
            std::thread::spawn(move || loop {
                step("update", || {
                    link.conn().execute("UPDATE fat SET b = randomblob(4000)", []).unwrap();
                });
                step("fold", || {
                    let _ = link.new_generation();
                });
            });
            for n in 0.. {
                // A bill waits 5 s for the link's one write (`turn`). A disk that stands still can take longer
                // for it: then the cashier is told and tries again, and so does this, once. Any other refusal is
                // a fault: a second one, one for another reason, or one while the link did several things in turn.
                for again in [false, true] {
                    let t = std::time::Instant::now();
                    let sold = try_to_sell(&mut s);
                    let waited = t.elapsed();
                    let mut link = LINK.lock().unwrap();
                    // how much of the wait the longest single step of the link took
                    let one = link.iter().map(|l| l.2.map_or(t + waited, |d| (l.1 + d).min(t + waited)).saturating_duration_since(l.1.max(t))).max().unwrap_or_default();
                    if waited.as_secs() >= 1 || sold.is_err() {
                        // begun so many ms after the bill (below 0: before it), and for how long
                        let ms = |at: std::time::Instant| at.duration_since(t).as_millis() as i64 - t.duration_since(at).as_millis() as i64;
                        let during = link.iter().filter(|l| l.2.is_none_or(|d| l.1 + d > t));
                        let during: Vec<String> = during.map(|l| format!("{} at {} ms: {}", l.0, ms(l.1), l.2.map_or("not done".into(), |d| format!("{} ms", d.as_millis())))).collect();
                        eprintln!("{SLOW} {} ms, {}; the link's steps: {}", waited.as_millis(), sold.as_ref().map_or_else(|e| format!("{e:?}"), |_| "saved".into()), during.join(", "));
                    }
                    link.retain(|l| l.2.is_none());
                    drop(link);
                    let Err(e) = sold else { break };
                    let locked = matches!(&e, crate::store::StoreError::Db(why) if why.contains("in use for too long") && why.contains("database is locked"));
                    assert!(!again && locked && one.as_secs() >= 4, "refused after {waited:?} (again: {again}), {one:?} of it for one step of the link: {e:?}");
                }
                if n % 5 == 0 {
                    let _ = s.new_generation();
                }
            }
        }
        // "switch": put the old-mode copy back and open it, over and over
        for _ in 0..100_000 {
            let s = open_till_store(&dir, &src, 0).expect("child open");
            assert_eq!(s.setting("k").as_deref(), Some("kept"));
            drop(s);
            std::io::Write::write_all(&mut std::fs::File::options().create(true).append(true).open(dir.join(OPENS)).unwrap(), b"x").unwrap();
            std::fs::copy(dir.join("old-mode.db"), dir.join("next.db")).unwrap();
            std::fs::rename(dir.join("next.db"), dir.join(DB_FILE)).unwrap();
        }
    }

    /// The "switch" child adds a byte to this file each time it has opened the till.
    const OPENS: &str = "opens";

    fn start_child(dir: &Path, job: &str) -> std::process::Child {
        start_child_in(dir, job, None)
    }

    fn start_child_in(dir: &Path, job: &str, temp: Option<&Path>) -> std::process::Child {
        let mut c = std::process::Command::new(std::env::current_exe().unwrap());
        if let Some(t) = temp {
            // Unix reads the first, Windows the others
            c.env("TMPDIR", t).env("TMP", t).env("TEMP", t);
        }
        c.args(["secure::tests::child_of_the_kill_tests", "--exact", "--nocapture"])
            .env("TILL_KILL_TEST_DIR", dir)
            .env("TILL_KILL_TEST_JOB", job)
            .stdout(std::process::Stdio::null())
            // not beside the till's files (some tests compare the folder), and no pipe: nobody empties it
            .stderr(std::fs::File::create(said(dir)).unwrap())
            .spawn()
            .unwrap()
    }

    /// Where a child of the kill tests writes why it stopped.
    fn said(dir: &Path) -> PathBuf {
        let mut f = dir.as_os_str().to_owned();
        f.push("-child.txt");
        f.into()
    }

    /// Until `ok`, for 30 s since `t0`. A child that has ended by itself is told from one that is slow.
    #[track_caller]
    fn until(child: &mut std::process::Child, dir: &Path, t0: std::time::Instant, nap: std::time::Duration, what: &str, mut ok: impl FnMut() -> bool) {
        while !ok() {
            let ended = child.try_wait().unwrap();
            if ended.is_some() && ok() {
                return; // the last thing it did
            }
            if ended.is_some() || t0.elapsed().as_secs() >= 30 {
                let _ = child.kill();
                let _ = child.wait();
                let text = String::from_utf8_lossy(&std::fs::read(said(dir)).unwrap_or_default()).into_owned();
                let last: Vec<&str> = text.lines().rev().take(12).collect();
                let how = ended.map_or("it was still running".into(), |e| format!("it had ended by itself, {e}"));
                panic!("the child never {what} in {} ms; {how}; it said: {}", t0.elapsed().as_millis(), last.into_iter().rev().collect::<Vec<_>>().join(" | "));
            }
            std::thread::sleep(nap);
        }
    }

    /// So begins what the child says of a bill that waited long.
    const SLOW: &str = "a bill waited";

    fn kill(mut child: std::process::Child, dir: &Path) {
        child.kill().unwrap();
        child.wait().unwrap();
        // past the test's capture: a slow disk is seen in every log, also when all went well
        for l in String::from_utf8_lossy(&std::fs::read(said(dir)).unwrap_or_default()).lines().filter(|l| l.starts_with(SLOW)) {
            let _ = std::io::Write::write_all(&mut std::io::stderr(), format!("{l}\n").as_bytes());
        }
        let _ = std::fs::remove_file(said(dir));
    }

    #[test]
    fn killed_while_putting_a_torn_file_aside_the_next_start_goes_on() {
        let _alone = crate::backup::tests::alone();
        // how many files are aside at the kill: 0 = before the first rename, 1 = between
        // the two, 2 = after both, before the new till.db
        for at in 0..=2 {
            let (d, src) = torn_setup("torn-kill");
            let torn = std::fs::read(d.join(DB_FILE)).unwrap();
            let mut child = start_child(&d, "torn");
            let t0 = std::time::Instant::now();
            // names only: the child is renaming these files, so they must not be opened
            let count = || std::fs::read_dir(&d).unwrap().filter(|e| e.as_ref().is_ok_and(|e| e.file_name().to_string_lossy().contains(".torn-"))).count();
            until(&mut child, &d, t0, std::time::Duration::from_millis(2), "got there", || count() >= at);
            kill(child, &d);
            assert_eq!(aside(&d).len(), at, "killed at the wrong place");
            assert_eq!(d.join(DB_FILE).exists(), at < 2);
            assert!(open_till_store(&d, &src, 0).unwrap().product_count() > 200, "killed at {at}");
            let kept = aside(&d);
            assert_eq!(kept.len(), 2, "killed at {at}");
            assert!(kept[0].1 == torn && kept[1].1 == undo_file(0, &[]), "killed at {at}: both files kept as they were");
            assert!(!d.join(SETUP_FILE).exists() && d.join(DONE_FILE).exists());
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    // ---- a data file put back in SQLite's older mode ----

    /// A used till whose file is in the older mode, with "k" = "kept" in it.
    fn old_mode(name: &str) -> (PathBuf, KeySource) {
        let (d, src) = folder(name, "");
        open_till_store(&d, &src, 0).unwrap().set_setting("k", "kept").unwrap();
        let mode: String = raw(&d).query_row("PRAGMA journal_mode = DELETE", [], |r| r.get(0)).unwrap();
        assert_eq!(mode, "delete");
        (d, src)
    }

    fn page_1(d: &Path) -> [u8; 4096] {
        std::fs::read(d.join(DB_FILE)).unwrap()[..4096].try_into().unwrap()
    }

    fn pages(d: &Path) -> u32 {
        (std::fs::metadata(d.join(DB_FILE)).unwrap().len() / 4096) as u32
    }

    #[test]
    fn a_switch_to_wal_mode_cut_off_before_or_after_its_write_is_put_right() {
        for written in [false, true] {
            let (d, src) = old_mode("switch");
            let undo = undo_file(pages(&d), &[page_1(&d)]);
            if written {
                let mode: String = raw(&d).query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0)).unwrap();
                assert_eq!(mode, "wal");
            }
            std::fs::write(d.join("till.db-journal"), undo).unwrap();
            // with a wrong key it is refused like any other
            let wrong = d.join("wrong.key");
            std::fs::write(&wrong, "00".repeat(32)).unwrap();
            let before = snapshot(&d);
            assert_eq!(open_till_store(&d, &KeySource::TestFile(wrong), 0).err(), Some(OpenFail::KeyWrong(d.join(DB_FILE))));
            assert!(snapshot(&d) == before);

            let s = open_till_store(&d, &src, 0).unwrap_or_else(|e| panic!("written={written}: {e:?}"));
            assert_eq!(s.setting("k").as_deref(), Some("kept"));
            assert!(s.product_count() > 200);
            drop(s);
            assert!(!d.join("till.db-journal").exists());
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    #[test]
    fn killed_while_it_tries_the_undo_file_only_a_private_copy_stays_and_is_swept_later() {
        let _alone = crate::backup::tests::alone();
        for _ in 0..5 {
            let (d, src) = old_mode("undo-copy");
            std::fs::write(d.join("till.db-journal"), undo_file(pages(&d), &[page_1(&d)])).unwrap();
            let before = snapshot(&d);
            // the child's own temp folder
            let temp = tmp("undo-copy-temp");
            std::fs::create_dir_all(&temp).unwrap();
            let left = || std::fs::read_dir(&temp).unwrap().map(|e| e.unwrap().path()).collect::<Vec<_>>();
            let mut child = start_child_in(&d, "undo-copy", Some(&temp));
            let t0 = std::time::Instant::now();
            until(&mut child, &d, t0, std::time::Duration::from_millis(2), "got there", || left().iter().any(|p| p.join("till.db-journal").exists()));
            kill(child, &d);
            assert_eq!(left().len(), 1);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                assert_eq!(std::fs::metadata(&left()[0]).unwrap().permissions().mode() & 0o777, 0o700);
            }
            assert!(snapshot(&d) == before, "the data folder is as it was");
            // too new to be sure that no till uses it
            sweep_undo_folders(&temp, std::time::SystemTime::now());
            assert_eq!(left().len(), 1);
            sweep_undo_folders(&temp, std::time::SystemTime::now() + UNDO_FOLDER_STALE * 2);
            assert!(left().is_empty());
            assert_eq!(open_till_store(&d, &src, 0).unwrap().setting("k").as_deref(), Some("kept"));
            for x in [&d, &temp] {
                let _ = std::fs::remove_dir_all(x);
            }
        }
    }

    /// A folder in `temp` with these files in it. A name that ends in "/" is a folder.
    fn temp_folder(temp: &Path, name: &str, files: &[&str]) -> PathBuf {
        let p = temp.join(name);
        std::fs::create_dir_all(&p).unwrap();
        for f in files {
            if let Some(sub) = f.strip_suffix('/') {
                std::fs::create_dir_all(p.join(sub)).unwrap();
            } else {
                std::fs::write(p.join(f), f).unwrap();
            }
        }
        p
    }

    #[test]
    fn the_sweep_takes_only_our_own_old_folders() {
        let temp = tmp("sweep");
        let later = std::time::SystemTime::now() + UNDO_FOLDER_STALE * 2;
        // other names, though the marker is there
        for name in ["bookledger-till-undo-", "bookledger-till-undo-12", "bookledger-till-undo-12-x", "bookledger-till-undo-1-2-3", "bookledger-till", "my-bookledger-till-undo-1-2"] {
            temp_folder(&temp, name, &[UNDO_MARKER, "till.db"]);
        }
        // our name, but something in it is not ours, or the marker is not there
        let not_ours: [&[&str]; 12] = [
            &[],
            &["till.db"],
            &["till.db", "till.db-journal", "till.db-wal", "till.db-shm"],
            &[UNDO_MARKER, "till.db", "setup-done"],
            &[UNDO_MARKER, "till.db", "first-setup"],
            &[UNDO_MARKER, "till.db", "till.lock"],
            &[UNDO_MARKER, "till.db", "till-config.txt"],
            &[UNDO_MARKER, "till.db.torn-20261224-1015Z"],
            &[UNDO_MARKER, "till.db", "copy of till.db"],
            &[UNDO_MARKER, "till.db", "sub/"],
            &[UNDO_MARKER, "till.db/"],
            &[".bookledger-undo-copy/", "till.db"],
        ];
        for (i, files) in not_ours.iter().enumerate() {
            temp_folder(&temp, &format!("bookledger-till-undo-7-{i}"), files);
        }
        std::fs::write(temp.join("bookledger-till-undo-3-0"), b"a file").unwrap();
        // links: to a folder that would be removed under its own name, and one inside
        #[cfg(unix)]
        {
            let target = temp_folder(&temp, "target", &[UNDO_MARKER, "till.db"]);
            std::os::unix::fs::symlink(&target, temp.join("bookledger-till-undo-4-0")).unwrap();
            let p = temp_folder(&temp, "bookledger-till-undo-4-1", &[UNDO_MARKER]);
            std::os::unix::fs::symlink(target.join("till.db"), p.join("till.db")).unwrap();
        }
        let before = tree(&temp);
        let ours = [
            temp_folder(&temp, "bookledger-till-undo-12-0", &[UNDO_MARKER]),
            temp_folder(&temp, "bookledger-till-undo-12-1", &[UNDO_MARKER, "till.db"]),
            temp_folder(&temp, "bookledger-till-undo-12-2", &[UNDO_MARKER, "till.db", "till.db-journal", "till.db-wal", "till.db-shm"]),
        ];
        sweep_undo_folders(&temp, std::time::SystemTime::now());
        assert!(ours.iter().all(|p| p.join(UNDO_MARKER).exists()), "new ones stay");
        sweep_undo_folders(&temp, later);
        assert!(!ours.iter().any(|p| p.exists()));
        assert!(tree(&temp) == before, "something else changed");
        // a folder that is already there is never taken over
        let a = make_undo_folder(&temp).unwrap();
        let b = make_undo_folder(&temp).unwrap();
        assert!(a != b && a.join(UNDO_MARKER).is_file() && b.join(UNDO_MARKER).is_file());
        let _ = std::fs::remove_dir_all(&temp);
    }

    /// Everything below `p`: paths, and the bytes of files. Links are not followed.
    fn tree(p: &Path) -> Vec<(PathBuf, Vec<u8>)> {
        let mut v = Vec::new();
        for e in std::fs::read_dir(p).unwrap().map(|e| e.unwrap()) {
            let t = e.file_type().unwrap();
            v.push((e.path(), if t.is_file() { std::fs::read(e.path()).unwrap() } else { Vec::new() }));
            if t.is_dir() {
                v.extend(tree(&e.path()));
            }
        }
        v.sort();
        v
    }

    /// A real till in a folder with such a name (made before the name was refused).
    #[test]
    fn a_data_folder_with_the_temp_copies_name_is_never_swept_and_is_refused() {
        let temp = tmp("sweep-real");
        std::fs::create_dir_all(&temp).unwrap();
        let (d, _) = folder("sweep-real-data", "");
        let named = temp.join("bookledger-till-undo-55-0");
        std::fs::rename(&d, &named).unwrap();
        let src = KeySource::TestFile(named.join("test.key"));
        let before = tree(&temp);
        sweep_undo_folders(&temp, std::time::SystemTime::now() + UNDO_FOLDER_STALE * 100);
        assert!(tree(&temp) == before);
        let mut ways = vec![named.clone(), named.join("."), temp.join("BookLedger-Till-Undo-new"), temp.join("bookledger-till-undo-")];
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&named, temp.join("link")).unwrap();
            ways.push(temp.join("link"));
        }
        let before = tree(&temp);
        ways.push(named.join("..").join("bookledger-till-undo-55-0"));
        for way in ways {
            for r in [open_till_store(&way, &src, 0).err(), has_till(&way, &src).err(), folder_problem(&way)] {
                assert!(matches!(&r, Some(OpenFail::Io(why)) if why.contains("temporary copies")), "{}: {r:?}", way.display());
            }
        }
        assert!(tree(&temp) == before);
        for fine in ["data", "bookledger-till", "my-bookledger-till-undo-1"] {
            assert_eq!(folder_problem(&temp.join(fine)), None);
        }
        let _ = std::fs::remove_dir_all(&temp);
    }

    /// A junction is Windows' link between folders; it needs no special rights.
    #[cfg(windows)]
    #[test]
    fn a_junction_is_never_followed_or_removed() {
        let junction = |at: &Path, to: &Path| {
            let r = std::process::Command::new("cmd").args(["/C", "mklink", "/J"]).arg(at).arg(to).output().unwrap();
            assert!(r.status.success(), "{r:?}");
            assert!(at.join("till.db").exists(), "the junction works");
        };
        let temp = tmp("junction");
        std::fs::create_dir_all(&temp).unwrap();
        let (data, src) = folder("junction-data", "");
        // it would be removed under its own name
        let bait = tmp("junction-bait");
        temp_folder(&bait, "x", &[UNDO_MARKER, "till.db"]);
        junction(&temp.join("bookledger-till-undo-1-0"), &data);
        junction(&temp.join("bookledger-till-undo-1-1"), &bait.join("x"));
        // and one inside a folder of ours
        let ours = temp_folder(&temp, "bookledger-till-undo-1-2", &[UNDO_MARKER]);
        junction(&ours.join("till.db-wal"), &data);
        let (before, bait_before) = (snapshot(&data), tree(&bait));
        sweep_undo_folders(&temp, std::time::SystemTime::now() + UNDO_FOLDER_STALE * 100);
        assert!(snapshot(&data) == before && tree(&bait) == bait_before);
        for left in ["bookledger-till-undo-1-0", "bookledger-till-undo-1-1", "bookledger-till-undo-1-2"] {
            assert!(temp.join(left).symlink_metadata().is_ok(), "{left}");
        }
        assert!(folder_problem(&temp.join("bookledger-till-undo-1-0")).is_some());
        assert!(open_till_store(&data, &src, 0).unwrap().product_count() > 200);
        // remove the junctions themselves before the folders
        for j in [temp.join("bookledger-till-undo-1-0"), temp.join("bookledger-till-undo-1-1"), ours.join("till.db-wal")] {
            std::fs::remove_dir(j).unwrap();
        }
        for d in [&temp, &data, &bait] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// Looks like the switch's undo file, but is not: refused, nothing touched.
    #[test]
    fn an_undo_file_that_would_undo_more_than_the_switch_is_refused() {
        let cases: [(&str, fn(&Path) -> Vec<u8>); 4] = [
            ("an older page 1 of this very till", |d| {
                let old = page_1(d);
                raw(d).execute_batch("PRAGMA user_version = 5").unwrap();
                undo_file(pages(d), &[old])
            }),
            ("page 1 and page 2", |d| {
                let b = std::fs::read(d.join(DB_FILE)).unwrap();
                undo_file(pages(d), &[page_1(d), std::array::from_fn(|i| b[4096 + i] ^ 1)])
            }),
            ("one page fewer", |d| undo_file(pages(d) - 1, &[page_1(d)])),
            ("nothing to undo, beside a file in WAL mode", |d| {
                raw(d).query_row("PRAGMA journal_mode = WAL", [], |_| Ok(())).unwrap();
                undo_file(pages(d), &[])
            }),
        ];
        for (case, make) in cases {
            let (d, src) = old_mode("switch-not");
            let undo = make(&d);
            std::fs::write(d.join("till.db-journal"), undo).unwrap();
            let before = snapshot(&d);
            let r = open_till_store(&d, &src, 0).err();
            assert!(matches!(r, Some(OpenFail::Io(_))), "{case}: {r:?}");
            assert!(snapshot(&d) == before, "{case}: a file changed, appeared or went");
            let _ = std::fs::remove_dir_all(&d);
        }
        // the right undo file, but bills are waiting in a -wal
        let (d, src) = old_mode("switch-wal");
        std::fs::write(d.join("till.db-journal"), undo_file(pages(&d), &[page_1(&d)])).unwrap();
        std::fs::write(d.join("till.db-wal"), vec![7u8; 5000]).unwrap();
        let before = snapshot(&d);
        assert!(matches!(open_till_store(&d, &src, 0).err(), Some(OpenFail::Io(_))));
        assert!(snapshot(&d) == before);
        let _ = std::fs::remove_dir_all(&d);
    }

    // ---- undo files that SQLite itself accepts: right key, right checksums ----

    // The OpenSSL that is linked in with SQLCipher anyway.
    extern "C" {
        fn AES_set_encrypt_key(key: *const u8, bits: i32, out: *mut u32) -> i32;
        fn AES_set_decrypt_key(key: *const u8, bits: i32, out: *mut u32) -> i32;
        fn AES_cbc_encrypt(from: *const u8, to: *mut u8, len: usize, key: *const u32, iv: *mut u8, encrypt: i32);
        fn EVP_sha512() -> *const std::ffi::c_void;
        fn HMAC(md: *const std::ffi::c_void, key: *const u8, key_len: i32, data: *const u8, len: usize, out: *mut u8, out_len: *mut u32) -> *mut u8;
        fn PKCS5_PBKDF2_HMAC(pass: *const u8, pass_len: i32, salt: *const u8, salt_len: i32, rounds: i32, md: *const std::ffi::c_void, out_len: i32, out: *mut u8) -> i32;
    }

    fn cbc(key: &[u8], iv: &[u8], from: &[u8], encrypt: bool) -> Vec<u8> {
        let (mut k, mut iv, mut to) = ([0u32; 80], iv.to_vec(), vec![0u8; from.len()]);
        assert!(key.len() == 32 && iv.len() == 16 && from.len() % 16 == 0);
        // SAFETY: the sizes are checked, and AES_KEY is 244 bytes.
        unsafe {
            if encrypt {
                AES_set_encrypt_key(key.as_ptr(), 256, k.as_mut_ptr());
            } else {
                AES_set_decrypt_key(key.as_ptr(), 256, k.as_mut_ptr());
            }
            AES_cbc_encrypt(from.as_ptr(), to.as_mut_ptr(), from.len(), k.as_ptr(), iv.as_mut_ptr(), encrypt as i32);
        }
        to
    }

    /// Changes page 1 under the encryption: the result opens with the till's key.
    /// SQLCipher 4 page 1: salt 16, data (AES-256-CBC), IV 16, HMAC-SHA512 64.
    fn change_page_1(d: &Path, page: &[u8; 4096], change: impl FnOnce(&mut [u8])) -> [u8; 4096] {
        let key = database_key(d, &KeySource::TestFile(d.join("test.key"))).unwrap();
        let mut p = *page;
        // the first 16 bytes of the plain page are "SQLite format 3"; `plain` counts from 0
        let mut plain = [&[0u8; 16][..], &cbc(key.bytes(), &p[4016..4032], &p[16..4016], false)].concat();
        change(&mut plain);
        let data = cbc(key.bytes(), &p[4016..4032], &plain[16..], true);
        p[16..4016].copy_from_slice(&data);
        let salt: Vec<u8> = p[..16].iter().map(|b| b ^ 0x3a).collect();
        let mut signed = p[16..4032].to_vec();
        signed.extend(1u32.to_le_bytes());
        let (mut mac_key, mut mac, mut n) = ([0u8; 32], [0u8; 64], 0u32);
        // SAFETY: every length is that of the buffer beside it.
        unsafe {
            PKCS5_PBKDF2_HMAC(key.bytes().as_ptr(), 32, salt.as_ptr(), 16, 2, EVP_sha512(), 32, mac_key.as_mut_ptr());
            HMAC(EVP_sha512(), mac_key.as_ptr(), 32, signed.as_ptr(), signed.len(), mac.as_mut_ptr(), &mut n);
        }
        p[4032..].copy_from_slice(&mac);
        p
    }

    fn hex_key(d: &Path) -> String {
        std::fs::read_to_string(d.join("test.key")).unwrap()
    }

    /// An `old_mode` till with bills and free pages. Then page 1 in the older mode, and
    /// till.db as it is before (`written` = false) or after the switch wrote it.
    fn half_switched(name: &str, written: bool) -> (PathBuf, KeySource, [u8; 4096]) {
        let (d, src) = old_mode(name);
        raw(&d).execute_batch("CREATE TABLE x (b BLOB); INSERT INTO x SELECT randomblob(20000) FROM products LIMIT 5; DROP TABLE x").unwrap();
        let old = page_1(&d);
        if written {
            raw(&d).query_row("PRAGMA journal_mode = WAL", [], |_| Ok(())).unwrap();
            assert!(page_1(&d) != old);
        }
        (d, src, old)
    }

    fn write_undo(d: &Path, undo: &[u8]) {
        std::fs::write(d.join("till.db-journal"), undo).unwrap();
    }

    fn refused(d: &Path, src: &KeySource, case: &str) {
        let before = snapshot(d);
        let r = open_till_store(d, src, 0).err();
        assert!(matches!(&r, Some(OpenFail::Io(why)) if why.contains("-journal")), "{case}: {r:?}");
        assert!(snapshot(d) == before, "{case}: a file changed, appeared or went");
    }

    #[test]
    fn page_1_with_a_wrong_key_is_an_error() {
        let (d, _) = folder("page-1-key", "");
        assert!(super::page_1(&d.join(DB_FILE), &hex_key(&d)).is_ok());
        assert!(super::page_1(&d.join(DB_FILE), &"0".repeat(64)).is_err());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn crafted_pages_are_what_sqlcipher_reads() {
        let (d, _, old) = half_switched("craft", false);
        let same = change_page_1(&d, &old, |_| {});
        assert!(same == old, "same data and start value give the same page");
        let mut seen = Vec::new();
        change_page_1(&d, &old, |p| seen = p.to_vec());
        assert!(super::page_1(&d.join(DB_FILE), &hex_key(&d)).unwrap()[16..] == seen[16..]);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn an_undo_file_that_changes_any_header_field_is_refused() {
        let add = |at: usize| move |p: &mut [u8]| p[at + 3] = p[at + 3].wrapping_add(1);
        for written in [false, true] {
            // the fault of the first version: another free page at the head of the list
            let fields: [(&str, usize); 14] = [
                ("page count", 28),
                ("first free page", 32),
                ("number of free pages", 36),
                ("schema cookie", 40),
                ("schema format", 44),
                ("cache size", 48),
                ("largest root page", 52),
                ("text encoding", 56),
                ("user_version", 60),
                ("incremental vacuum", 64),
                ("application id", 68),
                ("reserved", 72),
                ("reserved, last", 88),
                ("tables in page 1", 100),
            ];
            for (field, at) in fields {
                let (d, src, old) = half_switched("field", written);
                write_undo(&d, &undo_file(pages(&d), &[change_page_1(&d, &old, add(at))]));
                refused(&d, &src, &format!("{field}, written={written}"));
                let _ = std::fs::remove_dir_all(&d);
            }
            let (d, src, old) = half_switched("field-ok", written);
            write_undo(&d, &undo_file(pages(&d), &[change_page_1(&d, &old, |_| {})]));
            let s = open_till_store(&d, &src, 0).unwrap();
            assert_eq!(crate::store::integrity_problems(s.conn()), Vec::<String>::new());
            drop(s);
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    /// Every byte of page 1, one at a time.
    #[test]
    fn only_the_bytes_of_the_switch_may_differ() {
        let (d, _, old) = half_switched("bytes", true);
        let key = hex_key(&d);
        let (mut old_plain, now) = (Vec::new(), super::page_1(&d.join(DB_FILE), &key).unwrap());
        change_page_1(&d, &old, |p| old_plain = p.to_vec());
        old_plain[..16].copy_from_slice(&now[..16]);
        assert!(only_the_switch(&old_plain, &now) && only_the_switch(&now, &now) && !only_the_switch(&now, &old_plain));
        // what the switch really wrote is inside the list
        let wrote: Vec<usize> = (0..now.len()).filter(|i| old_plain[*i] != now[*i]).collect();
        assert!(wrote.starts_with(&[18, 19]) && wrote.iter().all(|i| matches!(i, 18 | 19 | 24..=27 | 92..=99)), "{wrote:?}");
        for at in 0..now.len() {
            let mut p = old_plain.clone();
            p[at] ^= 1;
            // what the old page said there is written over by the switch
            assert_eq!(only_the_switch(&p, &now), matches!(at, 24..=27 | 92..=99), "old page, byte {at}");
            let mut p = now.clone();
            p[at] ^= 1;
            assert_eq!(only_the_switch(&old_plain, &p), (96..100).contains(&at), "new page, byte {at}");
        }
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn an_undo_file_that_is_not_whole_or_not_ours_is_refused() {
        let (other, _, others) = half_switched("journal-other", false);
        for written in [false, true] {
            let (d, src, old) = half_switched("journal", written);
            let n = pages(&d);
            let good = undo_file(n, &[old]);
            let with = |at: usize, v: u32| {
                let mut j = good.clone();
                j[at..at + 4].copy_from_slice(&v.to_be_bytes());
                j
            };
            let unmarked = [&[0; 12][..], &good[12..]].concat();
            let page_2: [u8; 4096] = std::fs::read(d.join(DB_FILE)).unwrap()[4096..8192].try_into().unwrap();
            let mut only_page_2 = undo_file(n, &[page_2]);
            only_page_2[512..516].copy_from_slice(&2u32.to_be_bytes());
            let mut second_header = good.clone();
            second_header.resize(5120, 0);
            second_header.extend(&good);
            let mut cases = vec![
                ("says 5 records, cut off after page 1".to_string(), with(8, 5)),
                ("says 2 records".into(), with(8, 2)),
                ("count from the size".into(), with(8, u32::MAX)),
                ("another nonce".into(), with(12, 9)),
                ("one page more".into(), with(16, n + 1)),
                ("one page fewer".into(), with(16, n - 1)),
                ("no pages".into(), with(16, 0)),
                ("another sector size".into(), with(20, 1024)),
                ("odd sector size".into(), with(20, 513)),
                ("another page size".into(), with(24, 1024)),
                ("wrong checksum".into(), with(good.len() - 4, 1)),
                ("not a journal".into(), with(0, 1)),
                ("page 1 and an unchanged page 2".into(), undo_file(n, &[old, page_2])),
                ("page 2 only".into(), only_page_2.clone()),
                ("a second header".into(), second_header),
                ("page 1 twice".into(), [&with(8, 2)[..], &good[512..]].concat()),
                ("one byte more".into(), [&good[..], &[0]].concat()),
                ("another till's page 1".into(), undo_file(n, &[others])),
                ("marked, but no records".into(), with(8, 0)),
                ("counted, but not marked".into(), [&[0; 8][..], &good[8..]].concat()),
                ("not marked, and page 1 twice".into(), [&unmarked[..], &good[512..]].concat()),
                ("not marked, one page fewer".into(), [&unmarked[..16], &(n - 1).to_be_bytes(), &unmarked[20..]].concat()),
                ("only zeros".into(), vec![0; 4616]),
            ];
            only_page_2[..12].fill(0);
            cases.push(("not marked, page 2 only".into(), only_page_2));
            for cut in [1, 100, 511, 512, 515, 516, 3000, good.len() - 5, good.len() - 1] {
                cases.push((format!("cut off at {cut}"), good[..cut].to_vec()));
            }
            for (case, undo) in &cases {
                write_undo(&d, undo);
                refused(&d, &src, &format!("{case}, written={written}"));
            }
            // Stopped before the mark was written: SQLite has nothing to undo, wherever the
            // record ends. The data file is then still in the older mode.
            for cut in [512, 516, 3000, good.len()] {
                write_undo(&d, &unmarked[..cut]);
                assert!(undoes_only_the_wal_switch(&d.join(DB_FILE), &hex_key(&d)).unwrap() != written, "not marked, {cut} bytes, written={written}");
            }
            let _ = std::fs::remove_dir_all(&d);
        }
        let _ = std::fs::remove_dir_all(&other);
    }

    /// The same bad list of free pages in the file and in the undo file: page 1 agrees with
    /// itself, and only the full check sees it.
    #[test]
    fn an_undo_file_beside_a_file_that_fails_the_full_check_is_refused() {
        let (d, src, old) = half_switched("bad-file", false);
        // the first table page as the head of the free pages
        let bad = change_page_1(&d, &old, |p| p[32..36].copy_from_slice(&2u32.to_be_bytes()));
        let mut db = std::fs::read(d.join(DB_FILE)).unwrap();
        db[..4096].copy_from_slice(&bad);
        std::fs::write(d.join(DB_FILE), db).unwrap();
        write_undo(&d, &undo_file(pages(&d), &[bad]));
        refused(&d, &src, "bad free list in both");
        let _ = std::fs::remove_dir_all(&d);
    }

    /// `TILL_KILLS=400` for a long run.
    #[test]
    fn killed_while_switching_to_wal_mode_the_next_start_works() {
        let _alone = crate::backup::tests::alone();
        let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(40u64);
        let (d, src) = old_mode("switch-kill");
        std::fs::copy(d.join(DB_FILE), d.join("old-mode.db")).unwrap();
        let opens = || std::fs::metadata(d.join(OPENS)).map_or(0, |m| m.len());
        let undo_file = || has_beside(&d.join(DB_FILE), "-journal");
        let mut undo_files = 0;
        for i in 0..kills {
            let before = opens();
            let t0 = std::time::Instant::now();
            let mut child = start_child(&d, "switch");
            until(&mut child, &d, t0, std::time::Duration::from_millis(1), "opened the till", || opens() > before);
            if i % 2 == 0 {
                std::thread::sleep(std::time::Duration::from_micros((i * 7_919) % 60_000));
            } else {
                until(&mut child, &d, t0, std::time::Duration::ZERO, "switched it again", undo_file);
            }
            kill(child, &d);
            undo_files += undo_file() as u64;
            let s = open_till_store(&d, &src, 0).unwrap_or_else(|e| panic!("kill {i}: {e:?}"));
            assert_eq!(s.setting("k").as_deref(), Some("kept"), "kill {i}");
            assert_eq!(crate::store::integrity_problems(s.conn()), Vec::<String>::new(), "kill {i}");
        }
        // past the test's capture: how often it hits is seen in every log
        let _ = std::io::Write::write_all(&mut std::io::stderr(), format!("switch: {kills} kills, {undo_files} left an undo file, the till opened {} times\n", opens()).as_bytes());
        assert!(undo_files >= kills / 10, "only {undo_files} of {kills} kills hit a switch");
        let _ = std::fs::remove_dir_all(&d);
    }

    // ---- files put in place by hand: an older till.db, or a -wal that is not its own ----

    fn sell(s: &mut SqlStore) -> String {
        try_to_sell(s).unwrap()
    }

    fn try_to_sell(s: &mut SqlStore) -> Result<String, crate::store::StoreError> {
        use crate::bill::{Bill, Line, TaxMode, MILLI};
        let at = crate::clock::Stamp::civil(2026, 12, 1, 12, 0, 330);
        if s.shift().is_none() {
            s.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: at, opening_cash: 0, count_skipped: false }).unwrap();
        }
        let p = s.search_products("sugar 1", 1).0.remove(0);
        let line = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
        let b = Bill { lines: vec![line], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let total = b.totals().total;
        s.save_bill(at, b, vec![(crate::store::Method::Cash, total)], 0).map(|b| b.number)
    }

    /// The last bill's running number, and nothing wrong in the file.
    fn sound(c: &Connection) -> i64 {
        assert_eq!(c.query_row("PRAGMA integrity_check", [], |r| r.get::<_, String>(0)).unwrap(), "ok");
        assert_eq!(crate::store::integrity_problems(c), Vec::<String>::new());
        c.query_row("SELECT COUNT(*) FROM bills", [], |r| r.get(0)).unwrap()
    }

    /// Every till.db of a till's life beside every -wal of it, also each till.db as a kill
    /// leaves it in the middle of a fold. What is let through must open as exactly the moment
    /// of that -wal.
    #[test]
    fn a_till_db_beside_a_wal_of_another_moment_is_refused_or_whole() {
        let (d, src) = folder("pairs", "");
        let key = hex_key(&d);
        let mut s = Some(open_till_store(&d, &src, 0).unwrap());
        let read = |f: &str| std::fs::read(d.join(f)).unwrap();
        // (till.db, which -wal is its own); (-wal, bills)
        let mut files: Vec<(Vec<u8>, Option<usize>)> = vec![];
        let mut wals: Vec<(Vec<u8>, i64)> = vec![];
        for step in 0..14 {
            let before = read(DB_FILE);
            match step % 7 {
                3 | 6 => assert!(s.as_mut().unwrap().new_generation().unwrap()),
                // closed and opened again
                5 => {
                    drop(s.take());
                    s = Some(open_till_store(&d, &src, 0).unwrap());
                }
                _ => drop(sell(s.as_mut().unwrap())),
            }
            let bills = s.as_ref().unwrap().conn().query_row("SELECT COUNT(*) FROM bills", [], |r| r.get(0)).unwrap();
            let after = read(DB_FILE);
            if before != after {
                // SQLite writes the changed pages in order, page 1 first, and that with the
                // count of the first step, one less than in the end
                let count = count_in(&super::page_1(&d.join(DB_FILE), &key).unwrap()) as i32;
                let first = change_page_1(&d, after[..4096].try_into().unwrap(), |p| p[60..64].copy_from_slice(&(count - 1).to_be_bytes()));
                let page = |b: &[u8], n: usize| b.get(n * 4096..(n + 1) * 4096).map(<[u8]>::to_vec);
                let changed: Vec<usize> = (1..after.len() / 4096).filter(|n| page(&before, *n) != page(&after, *n)).collect();
                // (only page 1: the second step, a whole file)
                for k in [0, 1, changed.len() / 2, changed.len().saturating_sub(1), changed.len()].into_iter().filter(|_| !changed.is_empty()) {
                    let mut torn = before.clone();
                    torn[..4096].copy_from_slice(&first);
                    for n in &changed[..k] {
                        torn.resize(torn.len().max((n + 1) * 4096), 0);
                        torn[n * 4096..(n + 1) * 4096].copy_from_slice(&page(&after, *n).unwrap());
                    }
                    files.push((torn, None));
                }
            }
            files.push((after, Some(wals.len())));
            wals.push((read("till.db-wal"), bills));
        }
        drop(s);
        let x = tmp("pairs-x");
        std::fs::create_dir_all(&x).unwrap();
        let db = x.join(DB_FILE);
        let (mut refused, mut whole) = (0, 0);
        for (i, (file, own)) in files.iter().enumerate() {
            for (j, (wal, bills)) in wals.iter().enumerate() {
                std::fs::write(&db, file).unwrap();
                std::fs::write(x.join("till.db-wal"), wal).unwrap();
                let before = tree(&x);
                let fail = wal_problem(&db, &key);
                assert!(tree(&x) == before, "{i}/{j}: a file changed, appeared or went");
                if fail.is_some() {
                    assert_ne!(*own, Some(j), "its own -wal is refused");
                    refused += 1;
                } else {
                    std::fs::copy(d.join("test.key"), x.join("test.key")).unwrap();
                    assert_eq!(sound(&raw(&x)), *bills, "till.db {i} (whole: {}) with the -wal of {j}", own.is_some());
                    whole += 1;
                }
                for f in ["till.db", "till.db-wal", "till.db-shm", "test.key"] {
                    let _ = std::fs::remove_file(x.join(f));
                }
            }
        }
        println!("{refused} pairs refused, {whole} whole");
        assert!(refused > 200 && whole >= 14);
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// A working till is killed again and again, often while it folds its -wal in. After every
    /// kill its own folder opens, and each till.db that earlier kills left, put beside the
    /// -wal and the last-bill of now, is refused or opens as exactly this moment.
    /// `TILL_KILLS=400` for a long run.
    #[test]
    fn a_till_db_left_by_an_earlier_kill_is_never_mixed_with_a_newer_wal() {
        let _alone = crate::backup::tests::alone();
        const BLOB: &str = "CREATE TABLE fat (b BLOB); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) INSERT INTO fat SELECT randomblob(4000) FROM n;";
        let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(24usize);
        // as many of the earlier files, spread over all of them
        let beside = 12;
        let (d, src) = folder("old-main", BLOB);
        let x = tmp("old-main-x");
        let key = hex_key(&d);
        let mut old: Vec<(Vec<u8>, bool)> = Vec::new();
        let (mut refused, mut behind, mut same, mut halves) = (0, 0, 0, 0);
        for i in 0..kills {
            let size = || std::fs::metadata(d.join(lastbill::LAST_BILL_FILE)).map_or(0, |m| m.len());
            let before = size();
            let t0 = std::time::Instant::now();
            let mut child = start_child(&d, if i % 2 == 0 { "fold" } else { "two" });
            until(&mut child, &d, t0, std::time::Duration::from_millis(1), "sold", || size() > before);
            if i % 3 == 0 {
                std::thread::sleep(std::time::Duration::from_micros((i as u64 * 7_919) % 60_000));
            } else {
                // SQLite writes page 1 first: once it changes, a fold has just begun
                let page_1 = || {
                    use std::io::Read;
                    let mut b = [0u8; 4096];
                    std::fs::File::open(d.join(DB_FILE)).unwrap().read_exact(&mut b).unwrap();
                    b
                };
                let was = page_1();
                until(&mut child, &d, t0, std::time::Duration::ZERO, "folded", || page_1() != was);
            }
            kill(child, &d);

            let read = |f: &str| std::fs::read(d.join(f)).unwrap_or_default();
            let (db, wal, last_bill) = (read(DB_FILE), read("till.db-wal"), read(lastbill::LAST_BILL_FILE));
            let confirmed = lastbill::read(&d).unwrap().numbers.values().max().copied().unwrap();
            let put = |db: &[u8], wal: &[u8]| {
                let _ = std::fs::remove_dir_all(&x);
                std::fs::create_dir_all(&x).unwrap();
                for (f, b) in [(DB_FILE, db), ("till.db-wal", wal), (lastbill::LAST_BILL_FILE, &last_bill), ("test.key", key.as_bytes()), (DONE_FILE, b"")] {
                    std::fs::write(x.join(f), b).unwrap();
                }
            };
            put(&db, &wal);
            let now = sound(open_till_store(&x, &src, 0).unwrap_or_else(|e| panic!("kill {i}: its own folder: {e:?}")).conn());
            assert!(now >= confirmed, "kill {i}: {now} bills, {confirmed} confirmed");
            // is it half folded in?
            put(&db, b"");
            let half = !open_immutable(&x.join(DB_FILE), &key).and_then(|c| c.query_row("PRAGMA integrity_check(1)", [], |r| r.get::<_, String>(0))).is_ok_and(|r| r == "ok");
            halves += half as usize;
            let step = old.len().div_ceil(beside).max(1);
            for (k, (file, half)) in old.iter().enumerate().rev().step_by(step).chain(old.iter().enumerate().filter(|(_, o)| o.1).rev().take(beside)) {
                put(file, &wal);
                let files = snapshot(&x);
                match open_till_store(&x, &src, 0) {
                    Ok(s) => {
                        assert_eq!(sound(s.conn()), now, "till.db of kill {k} (half: {half}) with the -wal of {i}");
                        same += 1;
                    }
                    Err(e) => {
                        match e {
                            OpenFail::WalNotOurs(_) => refused += 1,
                            OpenFail::Behind { .. } => behind += 1,
                            e => panic!("till.db of kill {k} with the -wal of {i}: {e:?}"),
                        }
                        assert!(snapshot(&x) == files, "a file changed, appeared or went");
                    }
                }
            }
            old.push((db, half));
        }
        println!("{kills} kills, {halves} left till.db half folded in; older files: {refused} do not belong, {behind} too old, {same} opened whole");
        assert!(refused > kills && halves > kills / 12, "too few folds were hit");
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    #[test]
    fn a_wal_that_is_not_the_files_own_is_refused_and_not_touched() {
        let (d, src) = folder("not-own", "");
        let older = std::fs::read(d.join(DB_FILE)).unwrap();
        let mut s = open_till_store(&d, &src, 0).unwrap();
        sell(&mut s);
        // a crash: till.db and its -wal, as they are
        let x = tmp("not-own-x");
        std::fs::create_dir_all(&x).unwrap();
        for f in [DB_FILE, "till.db-wal", "test.key", DONE_FILE] {
            std::fs::copy(d.join(f), x.join(f)).unwrap();
        }
        let own = std::fs::read(x.join(DB_FILE)).unwrap();
        let refused = |what: &str| {
            let before = snapshot(&x);
            assert_eq!(open_till_store(&x, &src, 0).err(), Some(OpenFail::WalNotOurs(x.join(DB_FILE))), "{what}");
            assert!(snapshot(&x) == before, "{what}: a file changed, appeared or went");
        };
        std::fs::write(x.join(DB_FILE), &older).unwrap();
        refused("an older till.db");
        // another till's -wal: another key
        std::fs::write(x.join(DB_FILE), &own).unwrap();
        let (other, other_src) = folder("not-own-other", "");
        let o = open_till_store(&other, &other_src, 0).unwrap();
        std::fs::copy(other.join("till.db-wal"), x.join("till.db-wal")).unwrap();
        refused("another till's -wal");
        // its own: fine
        std::fs::copy(d.join("till.db-wal"), x.join("till.db-wal")).unwrap();
        assert_eq!(sound(open_till_store(&x, &src, 0).unwrap().conn()), 1);
        drop((s, o));
        for d in [&d, &x, &other] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    #[test]
    fn an_older_copy_never_gives_a_number_twice() {
        let (d, src) = folder("behind", "");
        let mut s = open_till_store(&d, &src, 0).unwrap();
        let first = sell(&mut s);
        drop(s);
        let copy = std::fs::read(d.join(DB_FILE)).unwrap();
        let mut s = open_till_store(&d, &src, 0).unwrap();
        let mut last = String::new();
        for _ in 0..3 {
            last = sell(&mut s);
        }
        let id = s.recent_bills(1).remove(0).id;
        let at = crate::clock::Stamp::civil(2026, 12, 1, 13, 0, 330);
        s.save_return(at, &id, &[crate::bill::MILLI], crate::store::Method::Cash).unwrap();
        // both are in the file before the till says "saved"
        assert!(lastbill::read(&d).unwrap().numbers.values().eq([&4, &1]));
        drop(s);
        let newest = std::fs::read(d.join(DB_FILE)).unwrap();
        std::fs::write(d.join(DB_FILE), &copy).unwrap();
        // the marks of the setup make no difference
        for mark in ["", DONE_FILE] {
            let _ = std::fs::remove_file(d.join(mark));
            let before = snapshot(&d);
            let want = OpenFail::Behind { db: d.join(DB_FILE), printed: last.clone(), has: first.clone() };
            for _ in 0..2 {
                assert_eq!(open_till_store(&d, &src, 0).err(), Some(want.clone()));
            }
            assert!(snapshot(&d) == before, "a file changed, appeared or went");
        }
        // the newer data back: it goes on
        std::fs::write(d.join(DB_FILE), &newest).unwrap();
        let mut s = open_till_store(&d, &src, 0).unwrap();
        assert_eq!(s.take_problem(), None);
        assert!(sell(&mut s).ends_with("/5"));
        drop(s);
        // the numbers cannot be read at all
        let c = raw(&d);
        c.execute_batch("ALTER TABLE series RENAME TO series_gone").unwrap();
        drop(c);
        let before = snapshot(&d);
        assert!(matches!(open_till_store(&d, &src, 0).err(), Some(OpenFail::Behind { printed, has, .. }) if printed.ends_with("/5") && has == UNREADABLE));
        assert!(snapshot(&d) == before);
        raw(&d).execute_batch("ALTER TABLE series_gone RENAME TO series").unwrap();
        // only the return is missing
        let c = raw(&d);
        c.execute("UPDATE series SET last_n = 0 WHERE series LIKE '%R'", []).unwrap();
        drop(c);
        assert!(matches!(open_till_store(&d, &src, 0).err(), Some(OpenFail::Behind { printed, has, .. }) if printed.ends_with("/R1") && has == "none"));
        let _ = std::fs::remove_dir_all(&d);
    }

    /// The older data with its own -wal, as a crash left them: also refused before SQLite
    /// makes a -shm or folds anything in.
    #[test]
    fn an_older_pair_of_files_is_refused_and_not_touched() {
        let (d, src) = folder("behind-pair", "");
        let mut s = open_till_store(&d, &src, 0).unwrap();
        sell(&mut s);
        let x = tmp("behind-pair-x");
        std::fs::create_dir_all(&x).unwrap();
        for f in [DB_FILE, "till.db-wal", "test.key", DONE_FILE] {
            std::fs::copy(d.join(f), x.join(f)).unwrap();
        }
        sell(&mut s);
        std::fs::copy(d.join(lastbill::LAST_BILL_FILE), x.join(lastbill::LAST_BILL_FILE)).unwrap();
        let before = snapshot(&x);
        assert!(matches!(open_till_store(&x, &src, 0).err(), Some(OpenFail::Behind { printed, has, .. }) if printed.ends_with("/2") && has.ends_with("/1")));
        assert!(snapshot(&x) == before, "a file changed, appeared or went");
        drop(s);
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// Killed between the bill and its number: the next start brings the file up to date.
    #[test]
    fn a_last_bill_that_is_behind_is_brought_up_to_date() {
        let (d, src) = folder("lift", "");
        let f = d.join(lastbill::LAST_BILL_FILE);
        let mut s = open_till_store(&d, &src, 0).unwrap();
        sell(&mut s);
        let at_1 = std::fs::read(&f).unwrap();
        sell(&mut s);
        drop(s);
        std::fs::write(&f, at_1).unwrap();
        assert_eq!(open_till_store(&d, &src, 0).unwrap().take_problem(), None);
        assert!(lastbill::read(&d).unwrap().numbers.values().eq([&2]));
        let _ = std::fs::remove_dir_all(&d);
    }

    /// With `last-bill` there and a number in it, nothing starts as a new till.
    #[test]
    fn last_bill_proves_a_used_till_and_a_new_folder_starts_at_1() {
        let (d, src) = folder("used", "");
        sell(&mut open_till_store(&d, &src, 0).unwrap());
        let printed = std::fs::read(d.join(lastbill::LAST_BILL_FILE)).unwrap();
        for f in [DONE_FILE, DB_FILE] {
            std::fs::remove_file(d.join(f)).unwrap();
        }
        let refused = |d: &Path, src: &KeySource, want: OpenFail| {
            let before = snapshot(d);
            assert_eq!(open_till_store(d, src, 0).err(), Some(want));
            assert!(snapshot(d) == before, "a file changed, appeared or went");
        };
        refused(&d, &src, OpenFail::MissingFile { db: d.join(DB_FILE), finished: true });
        std::fs::write(d.join(DB_FILE), b"").unwrap();
        std::fs::write(d.join(SETUP_FILE), b"").unwrap();
        refused(&d, &src, OpenFail::EmptyFile { db: d.join(DB_FILE), finished: true });
        // a first setup torn by a power cut is started again, but not here
        let (t, t_src) = torn_setup("used-torn");
        std::fs::write(t.join(lastbill::LAST_BILL_FILE), &printed).unwrap();
        refused(&t, &t_src, OpenFail::KeyWrong(t.join(DB_FILE)));
        // the whole folder moved away: a new till
        let moved = tmp("used-moved");
        std::fs::rename(&d, &moved).unwrap();
        let mut s = open_till_store(&d, &src, 0).unwrap();
        assert_eq!(s.take_problem(), None);
        assert!(sell(&mut s).ends_with("/1"));
        drop(s);
        for d in [&d, &t, &moved] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    #[test]
    fn a_missing_or_damaged_last_bill_is_made_again_and_told() {
        let (d, src) = folder("no-last-bill", "");
        let f = d.join(lastbill::LAST_BILL_FILE);
        sell(&mut open_till_store(&d, &src, 0).unwrap());
        let remade = || lastbill::read(&d).unwrap().numbers.values().eq([&1]);
        for damage in [|f: &Path| std::fs::remove_file(f).unwrap(), |f: &Path| std::fs::write(f, b"").unwrap(), |f: &Path| std::fs::write(f, [0u8; 300]).unwrap()] {
            damage(&f);
            // asked at every start until it is answered
            for _ in 0..2 {
                let s = open_till_store(&d, &src, 0).unwrap();
                assert!(s.last_bill_remade().is_some_and(|m| m.ends_with("/1")));
                assert!(remade());
            }
            open_till_store(&d, &src, 0).unwrap().confirm_last_bill().unwrap();
            assert_eq!(open_till_store(&d, &src, 0).unwrap().last_bill_remade(), None);
        }
        // the data is from before the file, so it does not know: `setup-done` does
        std::fs::remove_file(&f).unwrap();
        raw(&d).execute("DELETE FROM settings WHERE key = ?1", [LAST_BILL_SETTING]).unwrap();
        let mut s = open_till_store(&d, &src, 0).unwrap();
        assert!(s.last_bill_remade().is_some());
        s.confirm_last_bill().unwrap();
        drop(s);
        // it cannot be written: the till sells, and says so at every bill
        let mut read_only = std::fs::metadata(&f).unwrap().permissions();
        read_only.set_readonly(true);
        std::fs::set_permissions(&f, read_only.clone()).unwrap();
        let mut s = open_till_store(&d, &src, 0).unwrap();
        for n in 1..=3 {
            assert!(s.take_problem().is_some_and(|m| m.contains("could not be written")), "bill {n}");
            sell(&mut s);
        }
        drop(s);
        #[allow(clippy::permissions_set_readonly_false)]
        read_only.set_readonly(false);
        std::fs::set_permissions(&f, read_only).unwrap();
        assert!(open_till_store(&d, &src, 0).unwrap().take_problem().is_none());
        assert!(lastbill::read(&d).unwrap().numbers.values().eq([&4]));
        // a till from before the file: made without a word
        std::fs::remove_file(&f).unwrap();
        std::fs::write(d.join(DONE_FILE), b"").unwrap();
        raw(&d).execute("DELETE FROM settings WHERE key = ?1", [LAST_BILL_SETTING]).unwrap();
        assert_eq!(open_till_store(&d, &src, 0).unwrap().last_bill_remade(), None);
        assert!(lastbill::read(&d).unwrap().numbers.values().eq([&4]));
        std::fs::remove_file(&f).unwrap();
        std::fs::create_dir(&f).unwrap();
        assert!(matches!(open_till_store(&d, &src, 0).err(), Some(OpenFail::Io(_))), "it cannot even be read: nobody knows the last number");
        let _ = std::fs::remove_dir_all(&d);
    }

    /// The till and its sender thread each have the file open.
    #[test]
    fn a_second_connection_of_the_same_till_opens_beside_the_first() {
        let (d, src) = folder("second", "");
        let mut a = open_till_store(&d, &src, 0).unwrap();
        for n in 1..=5 {
            let mut b = open_till_store(&d, &src, 0).unwrap();
            assert_eq!(b.setting("k").is_some(), n > 1);
            b.set_setting("k", "v").unwrap();
            assert!(sell(&mut a).ends_with(&format!("/{n}")));
            a.new_generation().unwrap();
        }
        assert_eq!(a.take_problem(), None);
        drop(a);
        // all closed: the next open is a first one again
        assert!(OpenHere::new(&d.join(DB_FILE)).first);
        let _ = std::fs::remove_dir_all(&d);
    }

    /// A shop's day without a restart: the -wal does not grow without end.
    #[test]
    fn the_wal_is_folded_in_while_the_till_sells() {
        let (d, src) = folder("long", "");
        let mut s = open_till_store(&d, &src, 0).unwrap();
        let count = |s: &SqlStore| s.conn().query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap();
        for _ in 0..2 {
            let (before, mut sold) = (count(&s), 0);
            // the backup tests beside this one can put it off for a while
            while count(&s) == before {
                sell(&mut s);
                sold += 1;
                assert!(sold < 5_000, "never folded in");
            }
            assert_eq!(count(&s), before + 3);
        }
        let _ = std::fs::remove_dir_all(&d);
    }

    /// Someone reads, for however long: the fold waits, and the file is not touched at all.
    /// A part folded in would give a file that no -wal copied earlier belongs to.
    #[test]
    fn a_fold_is_all_or_nothing_and_never_waits() {
        let (d, src) = folder("reader", "");
        let mut s = open_till_store(&d, &src, 0).unwrap();
        sell(&mut s);
        let reader = raw(&d);
        reader.execute_batch("BEGIN; SELECT * FROM bills").unwrap();
        for _ in 0..3 {
            sell(&mut s);
            let before = std::fs::read(d.join(DB_FILE)).unwrap();
            let t = std::time::Instant::now();
            assert!(!s.new_generation().unwrap());
            assert!(t.elapsed().as_secs() < 2, "it waited");
            assert!(std::fs::read(d.join(DB_FILE)).unwrap() == before, "a part was folded in");
        }
        // stopped here, it opens as it should
        let x = tmp("reader-x");
        std::fs::create_dir_all(&x).unwrap();
        for f in [DB_FILE, "till.db-wal", "test.key", DONE_FILE, lastbill::LAST_BILL_FILE] {
            std::fs::copy(d.join(f), x.join(f)).unwrap();
        }
        assert_eq!(sound(open_till_store(&x, &src, 0).unwrap().conn()), 4);
        // a writer in between ends the attempt as well
        reader.execute_batch("COMMIT; BEGIN IMMEDIATE").unwrap();
        s.conn().busy_timeout(std::time::Duration::ZERO).unwrap();
        assert!(!matches!(s.new_generation(), Ok(true)));
        reader.execute_batch("COMMIT").unwrap();
        assert!(s.new_generation().unwrap());
        assert_eq!(sound(s.conn()), 4);
        drop((s, reader));
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// The sender thread writes at any time. Every new -wal still begins with the counter.
    #[test]
    fn a_new_wal_begins_with_the_counter_whoever_writes() {
        let _alone = crate::backup::tests::alone();
        let (d, src) = folder("begins", "");
        let key = hex_key(&d);
        // also the first one after a clean close, before anything is folded in
        let mut s = open_beside_the_till(&d, &src, 0).unwrap();
        s.set_setting("k", "v").unwrap();
        assert!(first_count(&d.join(DB_FILE), &key).is_some());
        drop(s);
        let mut s = open_till_store(&d, &src, 0).unwrap();
        let mut other = open_till_store(&d, &src, 0).unwrap();
        let stop = std::sync::atomic::AtomicBool::new(false);
        let mut folded = 0;
        std::thread::scope(|t| {
            t.spawn(|| {
                let mut n = 0u64;
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    n += 1;
                    let t = std::time::Instant::now();
                    // This folds without a break, so on a slow PC the writer may find the lock
                    // taken at every look for 5 s. Refused sooner than that is a fault.
                    if let Err(e) = other.set_setting("k", &n.to_string()) {
                        assert!(t.elapsed().as_millis() > 4_500, "refused after {:?}: {e:?}", t.elapsed());
                        println!("a write waited in vain for {:?}", t.elapsed());
                    }
                    std::thread::sleep(std::time::Duration::from_micros(n * 37 % 900));
                }
            });
            let t0 = std::time::Instant::now();
            while t0.elapsed().as_secs() < 10 || (folded < 60 && t0.elapsed().as_secs() < 60) {
                // busy: the other one has just begun to write
                folded += s.new_generation().unwrap_or(false) as u32;
                let begins = first_count(&d.join(DB_FILE), &key);
                if begins.is_none() {
                    stop.store(true, std::sync::atomic::Ordering::Relaxed);
                    panic!("the -wal begins with something else");
                }
            }
            stop.store(true, std::sync::atomic::Ordering::Relaxed);
        });
        assert!(folded > 5, "only {folded} folds");
        drop((s, other));
        let _ = std::fs::remove_dir_all(&d);
    }

    /// The server link writes while the cashier's connection folds. A till.db copied in the
    /// middle of that fold is half new, and must never be taken for whole.
    #[test]
    fn a_till_db_copied_during_a_fold_that_others_wrote_into_is_refused() {
        let (d, src) = folder("others", "CREATE TABLE fat (b BLOB); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60) INSERT INTO fat SELECT randomblob(3000) FROM n;");
        let key = hex_key(&d);
        let x = tmp("others-x");
        std::fs::create_dir_all(&x).unwrap();
        let mut torn_files = 0;
        // the other one writes after this step; 0 = not at all
        for writes_after in 0..=4u8 {
            let mut s = open_till_store(&d, &src, 0).unwrap();
            sell(&mut s);
            let files = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
            let (seen, dir) = (files.clone(), d.clone());
            let other = raw(&d);
            other.query_row("PRAGMA wal_autocheckpoint = 0", [], |_| Ok(())).unwrap();
            other.query_row("SELECT COUNT(*) FROM fat", [], |_| Ok(())).unwrap();
            crate::store::BETWEEN.set(Some(Box::new(move |step| {
                if step == writes_after {
                    other.execute("UPDATE fat SET b = randomblob(3000)", []).unwrap();
                }
                seen.borrow_mut().push(std::fs::read(dir.join(DB_FILE)).unwrap());
            })));
            let r = s.new_generation();
            crate::store::BETWEEN.set(None);
            assert_eq!(r, Ok(writes_after == 0), "written after step {writes_after}");
            let files = files.take();
            // after 1 and 3 `helper` reads an older moment, and nothing is folded in
            assert_eq!(files.len(), [4, 1, 4, 3, 4][writes_after as usize]);
            // the -wal of now, and that of the next whole fold
            let mut wals = vec![std::fs::read(d.join("till.db-wal")).unwrap()];
            assert!(s.new_generation().unwrap());
            wals.push(std::fs::read(d.join("till.db-wal")).unwrap());
            // each fold as a copy taken in the middle of it sees it: page 1 and one more
            for pair in files.chunks_exact(2) {
                let [old, new] = pair else { unreachable!() };
                let changed = (1..new.len() / 4096).filter(|n| old.get(n * 4096..(n + 1) * 4096) != new.get(n * 4096..(n + 1) * 4096)).count();
                if changed < 2 {
                    continue;
                }
                let mut torn = old.clone();
                torn.resize(new.len(), 0);
                torn[..4096].copy_from_slice(&new[..4096]);
                torn_files += 1;
                for (later, wal) in wals.iter().enumerate() {
                    std::fs::write(x.join(DB_FILE), &torn).unwrap();
                    std::fs::write(x.join("till.db-wal"), wal).unwrap();
                    std::fs::copy(d.join("test.key"), x.join("test.key")).unwrap();
                    if wal_problem(&x.join(DB_FILE), &key).is_none() {
                        // let through: then nothing may be missing
                        let sum = |c: &Connection| c.query_row("SELECT group_concat(hex(b)) FROM fat", [], |r| r.get::<_, String>(0)).unwrap();
                        assert!(sum(&raw(&x)) == sum(s.conn()), "half new, taken for whole: written after step {writes_after}, later={later}");
                    }
                    for f in [DB_FILE, "till.db-wal", "till.db-shm"] {
                        let _ = std::fs::remove_file(x.join(f));
                    }
                }
            }
            drop(s);
        }
        assert_eq!(torn_files, 5, "one for each first fold, and the second one after 2");
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// Two files of an older till (no counter) that agree on their length, but the -wal has
    /// pages for tables that are elsewhere in this till.db. Only the full check sees it.
    #[test]
    fn files_from_before_the_counter_of_the_same_length_but_damaged_together_are_refused() {
        let fill = |t: &str| format!("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60) INSERT INTO {t} SELECT i, randomblob(3000) FROM n;");
        let (d, src) = folder("same-length", &format!("CREATE TABLE a (i INTEGER PRIMARY KEY, b BLOB); CREATE TABLE c (i INTEGER PRIMARY KEY, b BLOB); {} PRAGMA user_version = 0;", fill("a")));
        let older = std::fs::read(d.join(DB_FILE)).unwrap();
        let c = raw(&d);
        c.query_row("PRAGMA wal_autocheckpoint = 0", [], |_| Ok(())).unwrap();
        // the pages of `a` go to `c`, the file stays as long as it was
        c.execute_batch(&format!("DELETE FROM a; {} DELETE FROM c WHERE i > 50; PRAGMA wal_checkpoint(TRUNCATE);", fill("c"))).unwrap();
        c.execute_batch("INSERT INTO c VALUES (1000, randomblob(3000)); DELETE FROM c WHERE i < 10").unwrap();
        let x = tmp("same-length-x");
        std::fs::create_dir_all(&x).unwrap();
        for f in [DB_FILE, "till.db-wal", "test.key", DONE_FILE] {
            std::fs::copy(d.join(f), x.join(f)).unwrap();
        }
        let own = std::fs::read(x.join(DB_FILE)).unwrap();
        assert_eq!(own.len(), older.len());
        let long: i64 = c.query_row("PRAGMA page_count", [], |r| r.get(0)).unwrap();
        assert_eq!(long as usize * 4096, older.len(), "the -wal says another length");
        assert_eq!(first_count(&x.join(DB_FILE), &hex_key(&d)), None);
        std::fs::write(x.join(DB_FILE), older).unwrap();
        let before = snapshot(&x);
        assert_eq!(open_till_store(&x, &src, 0).err(), Some(OpenFail::WalNotOurs(x.join(DB_FILE))));
        assert!(snapshot(&x) == before, "a file changed, appeared or went");
        std::fs::write(x.join(DB_FILE), own).unwrap();
        assert!(open_till_store(&x, &src, 0).is_ok(), "its own file");
        drop(c);
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// Without the counter (an older till) the full check still finds two files that make a
    /// damaged one.
    #[test]
    fn files_from_before_the_counter_that_do_not_fit_are_refused() {
        let (d, src) = folder("no-counter", "PRAGMA user_version = 0;");
        let older = std::fs::read(d.join(DB_FILE)).unwrap();
        let c = raw(&d);
        c.execute_batch("CREATE TABLE fat (b BLOB); INSERT INTO fat SELECT randomblob(4000) FROM products; PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO fat VALUES (1); INSERT INTO settings VALUES ('k', 'v')").unwrap();
        let x = tmp("no-counter-x");
        std::fs::create_dir_all(&x).unwrap();
        for f in [DB_FILE, "till.db-wal", "test.key", DONE_FILE] {
            std::fs::copy(d.join(f), x.join(f)).unwrap();
        }
        let own = std::fs::read(x.join(DB_FILE)).unwrap();
        std::fs::write(x.join(DB_FILE), older).unwrap();
        let before = snapshot(&x);
        assert_eq!(open_till_store(&x, &src, 0).err(), Some(OpenFail::WalNotOurs(x.join(DB_FILE))));
        assert!(snapshot(&x) == before, "a file changed, appeared or went");
        std::fs::write(x.join(DB_FILE), own).unwrap();
        assert_eq!(open_till_store(&x, &src, 0).unwrap().setting("k").as_deref(), Some("v"));
        drop(c);
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// The first start after the update, with a -wal that the older till left in a crash.
    #[test]
    fn a_wal_from_before_the_counter_still_opens() {
        let (d, src) = folder("before-counter", "");
        sell(&mut open_till_store(&d, &src, 0).unwrap());
        raw(&d).execute_batch("PRAGMA user_version = 0").unwrap();
        let c = raw(&d);
        c.execute_batch("UPDATE settings SET value = value; DELETE FROM settings WHERE key = 'last_bill_file'; INSERT INTO settings VALUES ('k', 'in the wal')").unwrap();
        let x = tmp("before-counter-x");
        std::fs::create_dir_all(&x).unwrap();
        for f in [DB_FILE, "till.db-wal", "test.key", DONE_FILE] {
            std::fs::copy(d.join(f), x.join(f)).unwrap();
        }
        assert_eq!(first_count(&x.join(DB_FILE), &hex_key(&d)), None);
        for _ in 0..2 {
            let s = open_till_store(&x, &src, 0).unwrap();
            assert_eq!(s.setting("k").as_deref(), Some("in the wal"));
            assert_eq!(sound(s.conn()), 1);
        }
        drop(c);
        for d in [&d, &x] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// `TILL_KILLS=400` for a long run.
    #[test]
    fn killed_while_selling_and_folding_the_wal_in_the_next_start_works() {
        let _alone = crate::backup::tests::alone();
        let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(60u64);
        let (d, src) = folder("fold-kill", "");
        let mut last = 0;
        for i in 0..kills {
            let size = || std::fs::metadata(d.join(lastbill::LAST_BILL_FILE)).map_or(0, |m| m.len());
            let before = size();
            let t0 = std::time::Instant::now();
            let mut child = start_child(&d, "sell");
            // every 4th while it opens, the others once it has sold: a slow PC needs longer to start
            if i % 4 != 3 {
                until(&mut child, &d, t0, std::time::Duration::from_millis(1), "sold", || size() > before);
            }
            std::thread::sleep(std::time::Duration::from_micros((i * 7_919) % 60_000));
            kill(child, &d);
            let printed = lastbill::read(&d).unwrap().numbers.values().max().copied().unwrap_or(0);
            let s = open_till_store(&d, &src, 0).unwrap_or_else(|e| panic!("kill {i}: {e:?}"));
            let bills = sound(s.conn());
            assert!(bills >= last && (bills == printed || bills == printed + 1), "kill {i}: {bills} bills, last-bill says {printed}");
            last = bills;
        }
        println!("{kills} kills, {last} bills");
        assert!(last > kills as i64 / 4, "{last} bills in {kills} kills");
        let _ = std::fs::remove_dir_all(&d);
    }

    /// The marker will not go away: billing works, it is said at every start, and a later
    /// loss of till.db is still seen.
    #[test]
    fn a_marker_that_stays_does_not_hide_lost_data() {
        let (d, src) = folder("stuck", "");
        std::fs::remove_file(d.join(DONE_FILE)).unwrap();
        // remove_file does not remove a folder, on any system
        std::fs::create_dir(d.join(SETUP_FILE)).unwrap();
        for _ in 0..2 {
            assert!(open_till_store(&d, &src, 0).is_ok());
            assert!(setup_problem(&d).is_some_and(|m| m.contains(SETUP_FILE)));
        }
        std::fs::remove_file(d.join(DB_FILE)).unwrap();
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::MissingFile { db: d.join(DB_FILE), finished: true }));
        std::fs::write(d.join(DB_FILE), b"").unwrap();
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::EmptyFile { db: d.join(DB_FILE), finished: true }));
        // a file with no tables is just as empty: all of it was in a -wal that is gone
        std::fs::remove_file(d.join(DB_FILE)).unwrap();
        first_write(&d);
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::EmptyFile { db: d.join(DB_FILE), finished: true }));
        // once it can be removed, the next good start does it
        std::fs::remove_dir(d.join(SETUP_FILE)).unwrap();
        std::fs::write(d.join(SETUP_FILE), b"").unwrap();
        std::fs::remove_file(d.join(DB_FILE)).unwrap();
        prepare(&mut raw(&d)).unwrap();
        assert!(open_till_store(&d, &src, 0).is_ok());
        assert_eq!(setup_problem(&d), None);
        let _ = std::fs::remove_dir_all(&d);
    }

    /// An older till finished the setup, so the marker stayed; the next start of this till
    /// puts that right. Marker, no record, but a -wal: tables were there.
    #[test]
    fn a_marker_left_by_an_older_till_does_not_hide_lost_data() {
        let (d, src) = folder("older-finished", "");
        std::fs::remove_file(d.join(DONE_FILE)).unwrap();
        std::fs::write(d.join(SETUP_FILE), b"").unwrap();
        assert!(open_till_store(&d, &src, 0).is_ok());
        assert!(d.join(DONE_FILE).exists() && !d.join(SETUP_FILE).exists());

        std::fs::remove_file(d.join(DONE_FILE)).unwrap();
        std::fs::write(d.join(SETUP_FILE), b"").unwrap();
        std::fs::remove_file(d.join(DB_FILE)).unwrap();
        std::fs::write(d.join("till.db-wal"), vec![7u8; 5000]).unwrap();
        let before = snapshot(&d);
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::MissingFile { db: d.join(DB_FILE), finished: true }));
        assert!(snapshot(&d) == before);
        let _ = std::fs::remove_dir_all(&d);
    }

    /// An older till was cut off right after it stored the key. It was never used, but
    /// nothing proves that, so it is refused and the screen says both.
    #[test]
    fn a_setup_cut_off_in_an_older_till_is_refused_as_unsure() {
        let d = tmp("older-cut");
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("test.key"), "11".repeat(32)).unwrap();
        let src = KeySource::TestFile(d.join("test.key"));
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::MissingFile { db: d.join(DB_FILE), finished: false }));
        std::fs::write(d.join(DB_FILE), b"").unwrap();
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::EmptyFile { db: d.join(DB_FILE), finished: false }));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_first_run_cut_off_at_any_step_starts_normally() {
        let key = "11".repeat(32);
        let put = |d: &Path, name: &str, b: &[u8]| std::fs::write(d.join(name), b).unwrap();
        type Step<'a> = (&'a str, Box<dyn Fn(&Path) + 'a>);
        let after_key = |d: &Path| {
            put(d, SETUP_FILE, b"");
            put(d, "test.key", key.as_bytes());
        };
        let steps: Vec<Step> = vec![
            ("before the marker", Box::new(|_| {})),
            ("after the marker", Box::new(|d| put(d, SETUP_FILE, b""))),
            ("after the key", Box::new(after_key)),
            (
                "after the empty file",
                Box::new(|d| {
                    after_key(d);
                    put(d, DB_FILE, b"");
                }),
            ),
            (
                "at the end of the first write, its undo file still there",
                Box::new(|d| {
                    after_key(d);
                    first_write(d);
                    put(d, "till.db-journal", &undo_file(0, &[]));
                }),
            ),
            (
                "after the version table",
                Box::new(|d| {
                    after_key(d);
                    crate::store::prepare_to(&mut raw(d), 0).unwrap();
                }),
            ),
            (
                "after the tables",
                Box::new(|d| {
                    after_key(d);
                    prepare(&mut raw(d)).unwrap();
                }),
            ),
            (
                "after everything but the marker",
                Box::new(|d| {
                    drop(open_till_store(d, &KeySource::TestFile(d.join("test.key")), 0).unwrap());
                    std::fs::remove_file(d.join(DONE_FILE)).unwrap();
                    put(d, SETUP_FILE, b"");
                }),
            ),
            (
                "after the end was recorded, the marker still there",
                Box::new(|d| {
                    drop(open_till_store(d, &KeySource::TestFile(d.join("test.key")), 0).unwrap());
                    put(d, SETUP_FILE, b"");
                }),
            ),
        ];
        for (step, make) in steps {
            let d = tmp("setup-step");
            std::fs::create_dir_all(&d).unwrap();
            make(&d);
            let src = KeySource::TestFile(d.join("test.key"));
            for again in [false, true] {
                let s = open_till_store(&d, &src, 0).unwrap_or_else(|e| panic!("{step} (again={again}): {e:?}"));
                assert!(s.product_count() > 200, "{step}");
                assert!(!d.join(SETUP_FILE).exists() && d.join(DONE_FILE).exists(), "{step}: setup is over");
                assert_eq!(setup_problem(&d), None);
            }
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    #[test]
    fn the_setup_marker_is_made_before_the_key_and_kept_until_the_end() {
        let d = tmp("setup-order");
        // the key cannot be stored: its folder does not exist
        let r = open_till_store(&d, &KeySource::TestFile(d.join("no folder").join("k")), 0);
        assert!(matches!(r.err(), Some(OpenFail::KeyStore(_))));
        assert!(d.join(SETUP_FILE).exists() && !d.join(DB_FILE).exists());
        assert!(open_till_store(&d, &KeySource::TestFile(d.join("test.key")), 0).is_ok());
        assert!(!d.join(SETUP_FILE).exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    /// A till set up by a build that had no marker.
    #[test]
    fn a_till_from_before_the_marker_opens_as_usual() {
        let d = tmp("before-marker");
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("test.key"), "11".repeat(32)).unwrap();
        prepare(&mut raw(&d)).unwrap();
        raw(&d).execute("INSERT INTO settings (key, value) VALUES ('k', 'kept')", []).unwrap();
        assert!(!d.join(SETUP_FILE).exists());
        let src = KeySource::TestFile(d.join("test.key"));
        assert_eq!(has_till(&d, &src), Ok(true));
        assert_eq!(open_till_store(&d, &src, 0).unwrap().setting("k").as_deref(), Some("kept"));
        assert!(!d.join(SETUP_FILE).exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_missing_file_of_a_used_till_is_refused_and_nothing_is_made() {
        for with_wal in [false, true] {
            let (d, src) = folder("gone", "");
            std::fs::remove_file(d.join(DB_FILE)).unwrap();
            if with_wal {
                std::fs::write(d.join("till.db-wal"), vec![7u8; 5000]).unwrap();
            }
            let before = snapshot(&d);
            assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::MissingFile { db: d.join(DB_FILE), finished: true }));
            assert_eq!(has_till(&d, &src), Err(OpenFail::MissingFile { db: d.join(DB_FILE), finished: true }));
            assert!(snapshot(&d) == before, "a file changed, appeared or went (wal={with_wal})");
            // the whole folder is gone, the key is not (it is kept elsewhere)
            let gone = tmp("gone-folder");
            assert_eq!(open_till_store(&gone, &src, 0).err(), Some(OpenFail::MissingFile { db: gone.join(DB_FILE), finished: false }));
            assert!(!gone.exists());
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    #[test]
    fn asking_for_the_status_never_makes_a_till() {
        let d = tmp("status");
        std::fs::create_dir_all(&d).unwrap();
        let src = KeySource::TestFile(d.join("test.key"));
        assert_eq!(has_till(&d, &src), Ok(false));
        assert!(snapshot(&d).is_empty());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn an_empty_file_of_a_used_till_is_refused_and_not_touched() {
        for with_wal in [false, true] {
            let (d, src) = folder("empty", "");
            std::fs::write(d.join(DB_FILE), b"").unwrap();
            if with_wal {
                std::fs::write(d.join("till.db-wal"), vec![7u8; 5000]).unwrap();
            }
            let before = snapshot(&d);
            assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::EmptyFile { db: d.join(DB_FILE), finished: true }));
            assert_eq!(check_backup(&d.join(DB_FILE), &database_key(&d, &src).unwrap()), Err(OpenFail::EmptyFile { db: d.join(DB_FILE), finished: true }));
            assert!(snapshot(&d) == before, "a file changed, appeared or went (wal={with_wal})");
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    // ---- files from other versions ----

    /// A till folder with the given versions recorded on top of a normal file.
    fn folder(name: &str, sql: &str) -> (PathBuf, KeySource) {
        let d = tmp(name);
        let src = KeySource::TestFile(d.join("test.key"));
        drop(open_till_store(&d, &src, 0).unwrap());
        raw(&d).execute_batch(sql).unwrap();
        (d, src)
    }

    fn raw(d: &Path) -> Connection {
        let c = Connection::open(d.join(DB_FILE)).unwrap();
        apply_key(&c, &std::fs::read_to_string(d.join("test.key")).unwrap()).unwrap();
        c
    }

    /// Every file in the folder with its bytes and modified time.
    fn snapshot(d: &Path) -> Vec<(String, Vec<u8>, std::time::SystemTime)> {
        let mut v: Vec<_> = std::fs::read_dir(d)
            .unwrap()
            .map(|e| {
                let e = e.unwrap();
                (e.file_name().to_string_lossy().into_owned(), std::fs::read(e.path()).unwrap(), e.metadata().unwrap().modified().unwrap())
            })
            .collect();
        v.sort();
        v
    }

    fn future() -> i64 {
        crate::store::known_version() + 1
    }

    fn add_future() -> String {
        format!("INSERT INTO schema_migrations VALUES ({}, 0); CREATE TABLE from_the_future (x);", future())
    }

    fn newer(db: PathBuf) -> OpenFail {
        OpenFail::NewerFile { db, file: future(), known: crate::store::known_version() }
    }

    #[test]
    fn a_file_from_a_newer_till_is_refused_and_not_touched() {
        // the folder name checks that the path is escaped for SQLite's file: form
        let (d, src) = folder(if cfg!(windows) { "newer 100% #1" } else { "newer 100% #1?" }, &add_future());
        let before = snapshot(&d);
        assert!(!before.iter().any(|f| f.0.ends_with("-wal")), "closed cleanly");
        assert_eq!(open_till_store(&d, &src, 0).err(), Some(newer(d.join(DB_FILE))));
        assert!(snapshot(&d) == before, "a file changed or appeared");
        let _ = std::fs::remove_dir_all(&d);
    }

    /// The newer till crashed: its version is only in the -wal, not in the main file.
    #[test]
    fn a_newer_version_recorded_only_in_the_wal_is_seen_and_nothing_is_touched() {
        for with_shm in [true, false] {
            let (d, _) = folder("newer-wal-src", "");
            let c = raw(&d);
            c.execute_batch(&add_future()).unwrap();
            // copy the files while they are open: what a power cut leaves
            let left = tmp("newer-wal");
            std::fs::create_dir_all(&left).unwrap();
            for f in ["till.db", "till.db-wal", "test.key"] {
                std::fs::copy(d.join(f), left.join(f)).unwrap();
            }
            if with_shm {
                // not a copy: Windows will not read a locked -shm. Stale content is fine.
                std::fs::write(left.join("till.db-shm"), vec![7u8; 32768]).unwrap();
            }
            drop(c);
            let src = KeySource::TestFile(left.join("test.key"));
            let before = snapshot(&left);
            assert_eq!(open_till_store(&left, &src, 0).err(), Some(newer(left.join(DB_FILE))));
            assert!(snapshot(&left) == before, "a file changed or appeared (shm={with_shm})");
            let _ = std::fs::remove_dir_all(&d);
            let _ = std::fs::remove_dir_all(&left);
        }
    }

    #[test]
    fn the_same_version_opens_also_while_open_and_after_a_crash() {
        let (d, src) = folder("same", "");
        let mut one = open_till_store(&d, &src, 0).unwrap();
        one.set_setting("k", "from the first").unwrap();
        // the sync thread opens the same file beside the screens
        let two = open_till_store(&d, &src, 0).unwrap();
        assert_eq!(two.setting("k").as_deref(), Some("from the first"));
        // a -wal left by a crash is still read, then used as before
        let left = tmp("same-crash");
        std::fs::create_dir_all(&left).unwrap();
        for f in ["till.db", "till.db-wal", "test.key"] {
            std::fs::copy(d.join(f), left.join(f)).unwrap();
        }
        let s = open_till_store(&left, &KeySource::TestFile(left.join("test.key")), 0).unwrap();
        assert_eq!(s.setting("k").as_deref(), Some("from the first"));
        drop((one, two, s));
        let _ = std::fs::remove_dir_all(&d);
        let _ = std::fs::remove_dir_all(&left);
    }

    #[test]
    fn an_older_file_is_brought_up_to_date() {
        let known = crate::store::known_version();
        for old in 1..known {
            let d = tmp("older");
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("test.key"), "11".repeat(32)).unwrap();
            let mut c = raw(&d);
            crate::store::prepare_to(&mut c, old).unwrap();
            assert_eq!(crate::store::schema_version(&c).unwrap(), old);
            drop(c);
            let s = open_till_store(&d, &KeySource::TestFile(d.join("test.key")), 0).unwrap();
            assert_eq!(crate::store::schema_version(s.conn()).unwrap(), known);
            drop(s);
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    #[test]
    fn a_damaged_version_record_is_refused_and_not_touched() {
        for (i, sql) in [
            "DROP TABLE schema_migrations",
            "DELETE FROM schema_migrations",
            "INSERT INTO schema_migrations VALUES (-5, 0)",
            "DELETE FROM schema_migrations WHERE version < 3",
            "DELETE FROM schema_migrations WHERE version = 2",
            "DELETE FROM schema_migrations WHERE version = 3",
            "DELETE FROM schema_migrations WHERE version > 1",
            "DROP TABLE schema_migrations; CREATE TABLE schema_migrations (version TEXT); INSERT INTO schema_migrations VALUES ('three')",
            "DROP TABLE schema_migrations; CREATE TABLE schema_migrations (other TEXT)",
        ]
        .iter()
        .enumerate()
        {
            let (d, src) = folder(&format!("damaged{i}"), sql);
            let before = snapshot(&d);
            let r = open_till_store(&d, &src, 0).err();
            // the reason is one short line on the screen, never SQL
            assert!(matches!(&r, Some(OpenFail::VersionUnreadable { why, .. }) if why.len() < 60), "{sql}: {r:?}");
            assert!(snapshot(&d) == before, "{sql}: a file changed or appeared");
            let _ = std::fs::remove_dir_all(&d);
        }
    }

    /// Power cut in the first run, after the version table and before the first migration.
    #[test]
    fn a_first_run_that_was_cut_off_still_starts() {
        let d = tmp("cutoff");
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("test.key"), "11".repeat(32)).unwrap();
        crate::store::prepare_to(&mut raw(&d), 0).unwrap();
        assert!(open_till_store(&d, &KeySource::TestFile(d.join("test.key")), 0).is_ok());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_backup_copy_is_checked_without_changing_it() {
        for (sql, want_ok) in [(String::new(), true), (add_future(), false)] {
            let (d, src) = folder("backup-src", &sql);
            let b = tmp("backup");
            std::fs::create_dir_all(&b).unwrap();
            let file = b.join("copy of till.db");
            std::fs::copy(d.join(DB_FILE), &file).unwrap();
            let before = snapshot(&b);
            let key = database_key(&d, &src).unwrap();
            assert_eq!(check_backup(&file, &key), if want_ok { Ok(()) } else { Err(newer(file.clone())) });
            let wrong = crate::secret::SecretBytes::new(vec![0; 32]);
            assert_eq!(check_backup(&file, &wrong), Err(OpenFail::KeyWrong(file.clone())));
            assert!(snapshot(&b) == before, "the backup changed");
            let _ = std::fs::remove_dir_all(&d);
            let _ = std::fs::remove_dir_all(&b);
        }
    }
}
