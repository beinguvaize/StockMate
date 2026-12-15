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
//! A key file is used only by the crash test and self-test (`KeySource::TestFile`),
//! never by the till itself.

use crate::store::{prepare, SqlStore};
use rusqlite::{Connection, ErrorCode};
use std::path::{Path, PathBuf};

pub const DB_FILE: &str = "till.db";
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
    /// The key in the credential store does not open the data file.
    KeyWrong(PathBuf),
    /// The credential store could not be used (reason from the OS).
    KeyStore(String),
    /// The folder or the file could not be used (reason from the OS / SQLite).
    Io(String),
    /// Another till on this computer has this data folder open (see `instance.rs`).
    /// The database was not opened.
    AlreadyOpen(PathBuf),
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
    crate::keycopy::wipe_string(&mut pragma);
    r
}

/// True if this connection can read the file (i.e. the key is right).
fn readable(c: &Connection) -> rusqlite::Result<()> {
    c.query_row("SELECT COUNT(*) FROM sqlite_master", [], |r| r.get::<_, i64>(0)).map(|_| ())
}

/// Opens (or on first run creates) the till's database in `dir`.
pub fn open_till_store(dir: &Path, src: &KeySource, now_unix: i64) -> Result<SqlStore, OpenFail> {
    std::fs::create_dir_all(dir).map_err(|e| OpenFail::Io(format!("{}: {e}", dir.display())))?;
    let db = dir.join(DB_FILE);
    let exists = db.exists();
    let key = load_key(src, &db).map_err(OpenFail::KeyStore)?;
    let mut key = match (exists, key) {
        (true, None) => return Err(OpenFail::KeyMissing(db)),
        (_, Some(k)) => k,
        (false, None) => {
            // First run: store the key, read it back, and only then make the file.
            let k = new_key().map_err(OpenFail::KeyStore)?;
            store_key(src, &db, &k).map_err(OpenFail::KeyStore)?;
            match load_key(src, &db).map_err(OpenFail::KeyStore)? {
                Some(back) if back == k => k,
                _ => return Err(OpenFail::KeyStore("the key could not be read back after saving it".into())),
            }
        }
    };
    let mut c = Connection::open(&db).map_err(|e| OpenFail::Io(e.to_string()))?;
    let applied = apply_key(&c, &key);
    crate::keycopy::wipe_string(&mut key);
    applied.map_err(|e| OpenFail::Io(e.to_string()))?;
    if let Err(e) = readable(&c) {
        return Err(match e.sqlite_error_code() {
            Some(ErrorCode::NotADatabase) => OpenFail::KeyWrong(db),
            _ => OpenFail::Io(e.to_string()),
        });
    }
    prepare(&mut c).map_err(|e| OpenFail::Io(e.to_string()))?;
    let mut s = SqlStore::from_connection(c);
    s.seed_if_empty(now_unix).map_err(|e| OpenFail::Io(e.to_string()))?;
    Ok(s)
}

/// The database key of the till whose data folder is `dir`, as raw bytes (wiped when
/// dropped), for the spare copy on the server. Errors never contain the key.
pub fn database_key(dir: &Path, src: &KeySource) -> Result<crate::keycopy::SecretBytes, String> {
    let mut hex = load_key(src, &dir.join(DB_FILE)).map_err(|e| format!("the credential store failed: {e}"))?.ok_or("there is no database key on this PC")?;
    let ok = hex.len() == 64 && hex.bytes().all(|b| b.is_ascii_hexdigit());
    let mut out = Vec::with_capacity(32);
    if ok {
        for pair in hex.as_bytes().chunks(2) {
            let d = |c: u8| (c as char).to_digit(16).unwrap_or(0) as u8;
            out.push(d(pair[0]) << 4 | d(pair[1]));
        }
    }
    crate::keycopy::wipe_string(&mut hex);
    if !ok {
        return Err("the database key is not in the expected form".into());
    }
    Ok(crate::keycopy::SecretBytes::new(out))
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
}
