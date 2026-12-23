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
//!   stops too, unless its first setup never finished (`SETUP_FILE`).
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
    EmptyFile(PathBuf),
    /// The same, but the data file is not there at all.
    MissingFile(PathBuf),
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
fn look_first(db: &Path, key: &str) -> rusqlite::Result<Result<(), VersionProblem>> {
    let mut wal = db.as_os_str().to_owned();
    wal.push("-wal");
    let has_wal = std::fs::metadata(&wal).is_ok_and(|m| m.len() > 0);
    let c = if has_wal {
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
    check_version(&c)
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

/// Why the till must not go on with this mix of file, key and first-setup marker.
fn lost(db: &Path, size: Option<u64>, has_key: bool, in_setup: bool) -> Option<OpenFail> {
    match (size, has_key) {
        (Some(1..), false) => Some(OpenFail::KeyMissing(db.into())),
        (Some(1..), true) => None,
        _ if in_setup => None,
        (Some(0), false) => Some(OpenFail::KeyMissing(db.into())),
        (Some(0), true) => Some(OpenFail::EmptyFile(db.into())),
        (None, true) => Some(OpenFail::MissingFile(db.into())),
        (None, false) => None,
    }
}

/// For `--status`, which must never make a till: Ok(false) = no till was set up here yet.
/// Only reads.
pub fn has_till(dir: &Path, src: &KeySource) -> Result<bool, OpenFail> {
    let db = dir.join(DB_FILE);
    let size = file_size(&db)?;
    let mut key = load_key(src, &db).map_err(OpenFail::KeyStore)?;
    let fail = lost(&db, size, key.is_some(), dir.join(SETUP_FILE).exists());
    if let Some(k) = key.as_mut() {
        crate::secret::wipe_string(k);
    }
    fail.map_or(Ok(size.is_some_and(|n| n > 0)), Err)
}

/// Makes the first-setup marker, on the disk before the key is stored.
fn mark_setup(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    std::fs::File::create(dir.join(SETUP_FILE))?.sync_all()?;
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    Ok(())
}

/// For a restore: may this till use the backup copy `file`? Call it BEFORE the copy
/// replaces anything; it changes nothing. (The till has no restore yet. A copy put in
/// place by hand is checked by `open_till_store` like any other file.)
pub fn check_backup(file: &Path, key: &crate::secret::SecretBytes) -> Result<(), OpenFail> {
    if file_size(file)? == Some(0) {
        return Err(OpenFail::EmptyFile(file.into()));
    }
    let mut hex: String = key.bytes().iter().map(|x| format!("{x:02x}")).collect();
    let r = look_first(file, &hex);
    crate::secret::wipe_string(&mut hex);
    match r {
        Ok(v) => v.map_err(|p| OpenFail::version(file, p)),
        Err(e) if e.sqlite_error_code() == Some(ErrorCode::NotADatabase) => Err(OpenFail::KeyWrong(file.into())),
        Err(e) => Err(OpenFail::Io(e.to_string())),
    }
}

/// Opens (or on first run creates) the till's database in `dir`.
pub fn open_till_store(dir: &Path, src: &KeySource, now_unix: i64) -> Result<SqlStore, OpenFail> {
    let db = dir.join(DB_FILE);
    let size = file_size(&db)?;
    let has_data = size.is_some_and(|n| n > 0);
    let setup = dir.join(SETUP_FILE);
    let in_setup = setup.exists();
    let mut key = load_key(src, &db).map_err(OpenFail::KeyStore)?;
    if let Some(fail) = lost(&db, size, key.is_some(), in_setup) {
        if let Some(k) = key.as_mut() {
            crate::secret::wipe_string(k);
        }
        return Err(fail);
    }
    if !has_data && !in_setup {
        mark_setup(dir).map_err(|e| OpenFail::Io(format!("{}: {e}", setup.display())))?;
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
    if has_data {
        // A power cut inside the very first write leaves a torn page and SQLite's undo file
        // for it. The ordinary open puts that right; there is no bill in it yet.
        let torn_setup = in_setup && dir.join(format!("{DB_FILE}-journal")).exists();
        // A wrong key must stop here too: closing an ordinary open folds a `-wal` left by a
        // crash into the file, even when the key could not read it.
        // Any other failure (file in use by this till's other thread, a cut-off first run)
        // is left to the ordinary open below, which handles it.
        let fail = match look_first(&db, &key) {
            Ok(Err(p)) => Some(OpenFail::version(&db, p)),
            Err(e) if e.sqlite_error_code() == Some(ErrorCode::NotADatabase) && !torn_setup => Some(OpenFail::KeyWrong(db.clone())),
            _ => None,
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
    if in_setup || !has_data {
        // If this fails the marker stays, and the next start tries again.
        let _ = std::fs::remove_file(&setup);
    }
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
                "inside the first write",
                Box::new(|d| {
                    after_key(d);
                    put(d, DB_FILE, &[7; 4096]);
                    // SQLite's undo file: "the database had 0 pages"
                    let mut j = vec![0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7];
                    for n in [0u32, 1, 0, 512, 4096] {
                        j.extend(n.to_be_bytes());
                    }
                    j.resize(512, 0);
                    put(d, "till.db-journal", &j);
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
                assert!(!d.join(SETUP_FILE).exists(), "{step}: setup is over");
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
            assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::MissingFile(d.join(DB_FILE))));
            assert_eq!(has_till(&d, &src), Err(OpenFail::MissingFile(d.join(DB_FILE))));
            assert!(snapshot(&d) == before, "a file changed, appeared or went (wal={with_wal})");
            // the whole folder is gone, the key is not (it is kept elsewhere)
            let gone = tmp("gone-folder");
            assert_eq!(open_till_store(&gone, &src, 0).err(), Some(OpenFail::MissingFile(gone.join(DB_FILE))));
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
            assert_eq!(open_till_store(&d, &src, 0).err(), Some(OpenFail::EmptyFile(d.join(DB_FILE))));
            assert_eq!(check_backup(&d.join(DB_FILE), &database_key(&d, &src).unwrap()), Err(OpenFail::EmptyFile(d.join(DB_FILE))));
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
