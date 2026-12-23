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
    /// A newer till wrote this file (its data version, and the newest this till knows).
    /// Nothing was written to it.
    NewerFile { db: PathBuf, file: i64, known: i64 },
    /// The file's version record is missing or damaged. Nothing was written to it.
    VersionUnreadable { db: PathBuf, why: String },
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

/// 32 random bytes as 64 hex digits (SQLCipher raw key: no slow passphrase stretching).
fn new_key() -> Result<String, String> {
    let mut b = [0u8; 32];
    getrandom::fill(&mut b).map_err(|e| e.to_string())?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
}

fn apply_key(c: &Connection, key: &str) -> rusqlite::Result<()> {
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
fn look_first(db: &Path, key: &str) -> rusqlite::Result<Result<bool, VersionProblem>> {
    let c = if has_beside(db, "-wal") && !has_beside(db, "-journal") {
        let c = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        c.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)?;
        c.busy_timeout(std::time::Duration::ZERO)?;
        apply_key(&c, key)?;
        c.pragma_update(None, "locking_mode", "EXCLUSIVE")?;
        c
    } else {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let c = Connection::open_with_flags(immutable_uri(db)?, flags)?;
        apply_key(&c, key)?;
        c
    };
    if let Err(p) = check_version(&c)? {
        return Ok(Err(p));
    }
    c.query_row("SELECT NOT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name <> 'schema_migrations')", [], |r| r.get(0)).map(Ok)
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
fn refuse_open(db: &Path, size: u64, key: &str, finished: bool) -> Option<OpenFail> {
    let look = look_first(db, key);
    match &look {
        Ok(Err(p)) => return Some(OpenFail::version(db, p.clone())),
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
/// Tried on a copy of both files (they are encrypted) in the system's temp folder, not in the
/// data folder: this may end in a refusal, which must leave the data folder as it was, and a
/// copy left there by a kill could be taken for the till's data. The switch rewrites page 1 only, and in it only the mode and a
/// change counter. So afterwards the length and every other page must be the same byte for
/// byte, page 1 must say the same about the data, and the copy must be in the older mode.
fn undoes_only_the_wal_switch(db: &Path, key: &str) -> Result<bool, Box<dyn std::error::Error>> {
    struct Temp(PathBuf);
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    let t = Temp(make_undo_folder(&std::env::temp_dir())?);
    let copy = t.0.join(DB_FILE);
    std::fs::copy(db, &copy)?;
    std::fs::copy(db.with_file_name(format!("{DB_FILE}-journal")), t.0.join(format!("{DB_FILE}-journal")))?;
    crate::store::chaos_pause();
    {
        let c = Connection::open(&copy)?;
        apply_key(&c, key)?;
        readable(&c)?; // plays it back
        let mode: String = c.query_row("PRAGMA journal_mode", [], |r| r.get(0))?;
        if mode != "delete" {
            return Ok(false);
        }
    }
    Ok(same_after_page_1(db, &copy)? && page_1_facts(db, key)? == page_1_facts(&copy, key)?)
}

const UNDO_FOLDER: &str = "bookledger-till-undo-";
/// Older than this, a folder of ours in the temp folder was left by a till that was killed.
const UNDO_FOLDER_STALE: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// Makes a new, empty folder that only this user can open. On Unix that is mode 0700. On
/// Windows it takes the access of the temp folder, which by default is inside the user's
/// profile: the user, SYSTEM and administrators.
fn make_undo_folder(temp: &Path) -> std::io::Result<PathBuf> {
    static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let mut b = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
    loop {
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let p = temp.join(format!("{UNDO_FOLDER}{}-{n}", std::process::id()));
        match b.create(&p) {
            Ok(()) => return Ok(p),
            // never a folder that is already there: it may be someone else's, or a link
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
}

/// At the start of the till: removes the copies that a killed till left in the temp folder.
pub fn remove_stale_undo_folders() {
    sweep_undo_folders(&std::env::temp_dir(), std::time::SystemTime::now());
}

/// Only real folders (no links) directly in `temp`, named as `make_undo_folder` names them,
/// in which nothing has changed for a while: another till may be using a newer one.
fn sweep_undo_folders(temp: &Path, now: std::time::SystemTime) {
    let ours = |name: &str| {
        let number = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
        name.strip_prefix(UNDO_FOLDER).and_then(|r| r.split_once('-')).is_some_and(|(pid, n)| number(pid) && number(n))
    };
    let old = |m: std::io::Result<std::fs::Metadata>| {
        m.and_then(|m| m.modified()).is_ok_and(|t| now.duration_since(t).is_ok_and(|age| age > UNDO_FOLDER_STALE))
    };
    let Ok(all) = std::fs::read_dir(temp) else { return };
    for e in all.flatten() {
        // file_type and DirEntry::metadata do not follow links
        if !e.file_name().to_str().is_some_and(ours) || !e.file_type().is_ok_and(|t| t.is_dir()) || !old(e.metadata()) {
            continue;
        }
        let Ok(mut inside) = std::fs::read_dir(e.path()) else { continue };
        if inside.all(|f| f.is_ok_and(|f| old(f.metadata()))) {
            if let Err(why) = std::fs::remove_dir_all(e.path()) {
                eprintln!("bookledger till: could not remove {}: {why}", e.path().display());
            }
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

/// What page 1 says, but for the mode and the change counter. Changes nothing.
fn page_1_facts(db: &Path, key: &str) -> rusqlite::Result<Vec<String>> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let c = Connection::open_with_flags(immutable_uri(db)?, flags)?;
    apply_key(&c, key)?;
    let mut facts: Vec<String> = c
        .prepare("SELECT type || '|' || name || '|' || tbl_name || '|' || rootpage || '|' || COALESCE(sql, '') FROM sqlite_master ORDER BY rowid")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for p in ["schema_version", "user_version", "application_id", "page_count", "freelist_count", "auto_vacuum"] {
        facts.push(format!("{p}={}", c.query_row(&format!("PRAGMA {p}"), [], |r| r.get::<_, i64>(0))?));
    }
    Ok(facts)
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
fn immutable_uri(db: &Path) -> rusqlite::Result<String> {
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
    fn read(dir: &Path) -> Setup {
        let finished = dir.join(DONE_FILE).exists() || has_beside(&dir.join(DB_FILE), "-wal");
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
    let db = dir.join(DB_FILE);
    let size = file_size(&db)?;
    let mut key = load_key(src, &db).map_err(OpenFail::KeyStore)?;
    let setup = Setup::read(dir);
    let fail = lost(&db, size, key.is_some(), &setup);
    if let Some(k) = key.as_mut() {
        crate::secret::wipe_string(k);
    }
    let nothing = if setup.running { FIRST_WRITE } else { 0 };
    fail.map_or(Ok(size.is_some_and(|n| n > nothing)), Err)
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

/// After a good open: records that the setup ended, then removes the marker. What fails is
/// tried again at the next start; [`setup_problem`] says so on the screen.
fn finish_setup(dir: &Path) {
    if !dir.join(DONE_FILE).exists() {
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
    let r = look_first(file, &hex);
    crate::secret::wipe_string(&mut hex);
    match r {
        Ok(v) => v.map(|_| ()).map_err(|p| OpenFail::version(file, p)),
        Err(e) if e.sqlite_error_code() == Some(ErrorCode::NotADatabase) => Err(OpenFail::KeyWrong(file.into())),
        Err(e) => Err(OpenFail::Io(e.to_string())),
    }
}

/// Opens (or on first run creates) the till's database in `dir`.
pub fn open_till_store(dir: &Path, src: &KeySource, now_unix: i64) -> Result<SqlStore, OpenFail> {
    let db = dir.join(DB_FILE);
    let size = file_size(&db)?;
    let setup = Setup::read(dir);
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
    if size > 0 {
        // finished: not from a -wal here, a first setup cut off after its tables has one too
        let fail = match refuse_open(&db, size, &key, dir.join(DONE_FILE).exists()) {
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
    let applied = apply_key(&c, &key);
    crate::secret::wipe_string(&mut key);
    applied.map_err(|e| OpenFail::Io(e.to_string()))?;
    if let Err(e) = readable(&c) {
        return Err(match e.sqlite_error_code() {
            Some(ErrorCode::NotADatabase) => OpenFail::KeyWrong(db),
            _ => OpenFail::Io(e.to_string()),
        });
    }
    // Again on the real connection, for when the look above was not possible.
    check_version(&c).map_err(|e| OpenFail::Io(e.to_string()))?.map_err(|p| OpenFail::version(&db, p))?;
    prepare(&mut c).map_err(|e| OpenFail::Io(e.to_string()))?;
    let mut s = SqlStore::from_connection(c);
    s.seed_if_empty(now_unix).map_err(|e| OpenFail::Io(e.to_string()))?;
    finish_setup(dir);
    Ok(s)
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
        // "switch": put the old-mode copy back and open it, over and over
        for _ in 0..100_000 {
            drop(open_till_store(&dir, &src, 0).expect("child open"));
            std::fs::copy(dir.join("old-mode.db"), dir.join("next.db")).unwrap();
            std::fs::rename(dir.join("next.db"), dir.join(DB_FILE)).unwrap();
        }
    }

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
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap()
    }

    #[test]
    fn killed_while_putting_a_torn_file_aside_the_next_start_goes_on() {
        // how many files are aside at the kill: 0 = before the first rename, 1 = between
        // the two, 2 = after both, before the new till.db
        for at in 0..=2 {
            let (d, src) = torn_setup("torn-kill");
            let torn = std::fs::read(d.join(DB_FILE)).unwrap();
            let mut child = start_child(&d, "torn");
            let t0 = std::time::Instant::now();
            // names only: the child is renaming these files, so they must not be opened
            let count = || std::fs::read_dir(&d).unwrap().filter(|e| e.as_ref().is_ok_and(|e| e.file_name().to_string_lossy().contains(".torn-"))).count();
            while count() < at {
                assert!(t0.elapsed().as_secs() < 30, "the child never got there");
                std::thread::sleep(std::time::Duration::from_millis(2));
            }
            child.kill().unwrap();
            child.wait().unwrap();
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
            while !left().iter().any(|p| p.join("till.db-journal").exists()) {
                assert!(t0.elapsed().as_secs() < 30, "the child never got there");
                std::thread::sleep(std::time::Duration::from_millis(2));
            }
            child.kill().unwrap();
            child.wait().unwrap();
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

    #[test]
    fn the_sweep_takes_only_our_own_old_folders() {
        let temp = tmp("sweep");
        let keep = ["bookledger-till-undo-", "bookledger-till-undo-12", "bookledger-till-undo-12-x", "bookledger-till-undo-1-2-3", "bookledger-till", "my-bookledger-till-undo-1-2"];
        for name in keep.iter().chain(&["bookledger-till-undo-12-0", "bookledger-till-undo-12-1"]) {
            std::fs::create_dir_all(temp.join(name)).unwrap();
            std::fs::write(temp.join(name).join("till.db"), b"x").unwrap();
        }
        // a file with such a name, and a link with such a name to a folder with data
        std::fs::write(temp.join("bookledger-till-undo-3-0"), b"a file").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(temp.join("bookledger-till"), temp.join("bookledger-till-undo-4-0")).unwrap();
        // one of ours with a link inside: the link goes, what it points to stays
        #[cfg(unix)]
        std::os::unix::fs::symlink(temp.join("bookledger-till"), temp.join("bookledger-till-undo-12-1").join("link")).unwrap();
        let later = std::time::SystemTime::now() + UNDO_FOLDER_STALE * 2;

        sweep_undo_folders(&temp, std::time::SystemTime::now());
        assert!(temp.join("bookledger-till-undo-12-0").exists(), "new ones stay");
        sweep_undo_folders(&temp, later);
        assert!(!temp.join("bookledger-till-undo-12-0").exists() && !temp.join("bookledger-till-undo-12-1").exists());
        for name in keep {
            assert!(temp.join(name).join("till.db").exists(), "{name}");
        }
        assert!(temp.join("bookledger-till-undo-3-0").exists());
        #[cfg(unix)]
        assert!(temp.join("bookledger-till-undo-4-0").symlink_metadata().is_ok());
        // a folder that is already there is never taken over
        let a = make_undo_folder(&temp).unwrap();
        let b = make_undo_folder(&temp).unwrap();
        assert!(a != b && a.is_dir() && b.is_dir());
        let _ = std::fs::remove_dir_all(&temp);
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

    /// `TILL_KILLS=400` for a long run.
    #[test]
    fn killed_while_switching_to_wal_mode_the_next_start_works() {
        let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(40u64);
        let (d, src) = old_mode("switch-kill");
        std::fs::copy(d.join(DB_FILE), d.join("old-mode.db")).unwrap();
        let mut undo_files = 0;
        for i in 0..kills {
            let mut child = start_child(&d, "switch");
            std::thread::sleep(std::time::Duration::from_micros(40_000 + (i * 7_919) % 60_000));
            child.kill().unwrap();
            child.wait().unwrap();
            undo_files += has_beside(&d.join(DB_FILE), "-journal") as u32;
            let s = open_till_store(&d, &src, 0).unwrap_or_else(|e| panic!("kill {i}: {e:?}"));
            assert_eq!(s.setting("k").as_deref(), Some("kept"), "kill {i}");
            assert_eq!(crate::store::integrity_problems(s.conn()), Vec::<String>::new(), "kill {i}");
        }
        eprintln!("{kills} kills, {undo_files} left an undo file");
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
