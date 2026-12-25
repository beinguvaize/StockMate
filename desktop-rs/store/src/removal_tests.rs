use super::*;
use crate::clock::Stamp;
use crate::store::{Shift, SqlStore, TillStore};
use std::path::PathBuf;

const NOW: i64 = 1_798_000_000;

struct Pc(PathBuf);

impl Pc {
    fn new(name: &str) -> Pc {
        let dir = std::env::temp_dir().join(format!("till-removal-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Pc(dir)
    }
    fn key(&self) -> KeySource {
        KeySource::TestFile(self.0.join("test.key"))
    }
    fn open(&self) -> SqlStore {
        secure::open_till_store(&self.0, &self.key(), NOW).unwrap()
    }
    fn files(&self) -> Vec<String> {
        let mut v: Vec<_> = std::fs::read_dir(&self.0).unwrap().map(|f| f.unwrap().file_name().into_string().unwrap()).collect();
        v.sort();
        v
    }
    fn finish(&self) -> Result<Finished, String> {
        finish(&self.0, &self.key(), NOW, || std::fs::remove_file(self.0.join("session")).or(Ok(())))
    }
}

impl Drop for Pc {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn how_far_it_is() {
    let pc = Pc::new("states");
    assert_eq!(read(&pc.0), None);
    write(&pc.0, Removal::Begun).unwrap();
    assert_eq!(read(&pc.0), Some(Removal::Begun));
    write(&pc.0, Removal::Done).unwrap();
    assert_eq!((read(&pc.0), pc.files()), (Some(Removal::Done), vec![FILE.to_string()]));
    clear(&pc.0).unwrap();
    clear(&pc.0).unwrap();
    assert_eq!(read(&pc.0), None);
    // damaged: the server is asked, nothing is deleted
    for bad in ["", "server", "server done\n", "SERVER DONE"] {
        std::fs::write(pc.0.join(FILE), bad).unwrap();
        assert_eq!(read(&pc.0), Some(Removal::Begun), "{bad:?}");
    }
}

#[test]
fn everything_goes_and_the_next_start_is_a_first_start() {
    let pc = Pc::new("finish");
    let mut s = pc.open();
    s.set_setting("device_id", "old").unwrap();
    drop(s);
    let key = std::fs::read(pc.0.join("test.key")).unwrap();
    std::fs::write(pc.0.join("session"), "s").unwrap();
    std::fs::write(pc.0.join("till-config.txt"), "c").unwrap();
    for early in [None, Some(Removal::Begun)] {
        if let Some(r) = early {
            write(&pc.0, r).unwrap();
        }
        pc.finish().unwrap_err();
        assert!(pc.0.join(DB_FILE).exists() && pc.0.join("session").exists(), "{early:?}");
    }
    write(&pc.0, Removal::Done).unwrap();
    pc.finish().unwrap();
    assert_eq!(pc.files(), ["till-config.txt"]);
    assert_eq!(secure::has_till(&pc.0, &pc.key()), Ok(false));
    let s = pc.open();
    assert_eq!(s.setting("device_id"), None);
    assert_ne!(std::fs::read(pc.0.join("test.key")).unwrap(), key);
}

/// Killed after each thing that goes, in the order in which it goes: the next start ends it. Never a till
/// whose data nobody can read, and never a key that is left with nothing.
#[test]
fn stopped_anywhere_it_is_ended_later() {
    let order = ["session", "till.db", "till.db-wal", "till.db-shm", "till.db-journal", "last-bill", "last-bill.new", "backup-state", "backup-state.new", "setup-done", "first-setup", "test.key"];
    for n in 0..=order.len() {
        let pc = Pc::new(&format!("stop{n}"));
        drop(pc.open());
        for name in order {
            // a last-bill that cannot be read would stop the look at the data, and rightly
            if !pc.0.join(name).exists() && !name.starts_with("till.db") && name != "last-bill" {
                std::fs::write(pc.0.join(name), "x").unwrap();
            }
        }
        write(&pc.0, Removal::Done).unwrap();
        for name in &order[..n] {
            let _ = std::fs::remove_file(pc.0.join(name));
        }
        let there = |name: &str| pc.0.join(name).exists();
        assert!(!there("till.db") || there("test.key"), "after {n}: data and no key");
        pc.finish().unwrap_or_else(|e| panic!("after {n}: {e}"));
        assert_eq!(pc.files(), Vec::<String>::new(), "after {n}");
        // a new till, that opens
        drop(pc.open());
    }
}

/// What cannot go now is named, the data and the key stay together, and the next start ends it.
#[test]
fn what_cannot_go_is_named() {
    for name in ["session", "till.db-journal", "backup-state.new"] {
        let pc = Pc::new(&format!("named-{name}"));
        drop(pc.open());
        write(&pc.0, Removal::Done).unwrap();
        // a folder in the place of the file: it cannot be removed as a file
        let _ = std::fs::remove_file(pc.0.join(name));
        std::fs::create_dir(pc.0.join(name)).unwrap();
        let forget = || std::fs::remove_file(pc.0.join("session")).or_else(|e| if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(format!("session: {e}")) });
        let why = finish(&pc.0, &pc.key(), NOW, forget).unwrap_err();
        assert!(why.contains(name), "{name}: {why}");
        assert!(pc.0.join("test.key").exists() && read(&pc.0) == Some(Removal::Done), "{name}");
        std::fs::remove_dir(pc.0.join(name)).unwrap();
        finish(&pc.0, &pc.key(), NOW, forget).unwrap();
        assert_eq!(pc.files(), Vec::<String>::new(), "{name}");
    }
}

/// Whatever the file says, a till with something in it is never emptied.
#[test]
fn a_till_with_a_shift_is_never_emptied() {
    let pc = Pc::new("shift");
    let mut s = pc.open();
    assert_eq!(entries(s.conn()), Ok(0));
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: Stamp::from_unix(NOW, 330), opening_cash: 0, count_skipped: true }).unwrap();
    assert!(entries(s.conn()).unwrap() > 0);
    drop(s);
    write(&pc.0, Removal::Done).unwrap();
    // the file is gone, or the till would never start again; what it says is in the data
    assert!(matches!(pc.finish(), Ok(Finished::Kept(n)) if n > 0));
    assert_eq!(read(&pc.0), None);
    let s = pc.open();
    assert_eq!(s.setting(TAKEN_OUT).as_deref(), Some("1"));
    assert!(entries(s.conn()).unwrap() > 0);
    drop(s);
    write(&pc.0, Removal::Done).unwrap();
    let before = pc.files();
    // the key does not fit: nobody can look, so nothing goes
    std::fs::write(pc.0.join("test.key"), "00".repeat(32)).unwrap();
    pc.finish().unwrap_err();
    assert_eq!(pc.files(), before);
}
