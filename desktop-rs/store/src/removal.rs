//! Taking this PC out of the shop, when it was linked to the wrong one. Only a till that never made
//! anything: [`entries`]. `sync` asks the server (`till_unregister`); here is what is kept on the PC.
//!
//! The file [`FILE`] says how far it is, so that a till that is killed in the middle goes on with it at
//! the next start:
//! * [`Removal::Begun`], written BEFORE the server is asked: it may have been asked, and only it knows
//!   what came of that. No bill is made until it has answered.
//! * [`Removal::Done`]: the server has taken the PC out. What is left needs no internet: [`finish`].
//!
//! `finish` runs only while no other part of the till has the data open: when the program ends, or
//! before it opens them. The data go before their key: while they are there it is looked once more whether
//! there is a bill in them, and without the key nobody could.

use crate::autobackup;
use crate::lastbill;
use crate::secure::{self, KeySource, DB_FILE, DONE_FILE, SETUP_FILE};
use rusqlite::Connection;
use std::io::Write;
use std::path::Path;

/// The setting that says: the server has taken this PC out although something was made on it. Nothing is
/// deleted, no new bill is made, and only the server's word that the PC is in the shop ends it.
pub const TAKEN_OUT: &str = "taken_out";

/// In the data folder only while it goes on.
pub const FILE: &str = "removal";
const NEW: &str = "removal.new";
const BEGUN: &str = "begun";
const DONE: &str = "server done";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Removal {
    Begun,
    Done,
}

/// How far it is. None = nobody has asked for it. A file that cannot be read counts as begun: then the
/// server is asked, and nothing is deleted.
pub fn read(dir: &Path) -> Option<Removal> {
    match std::fs::read(dir.join(FILE)) {
        Ok(b) if b == DONE.as_bytes() => Some(Removal::Done),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        _ => Some(Removal::Begun),
    }
}

/// On the disk before this returns, whole or not at all.
pub fn write(dir: &Path, r: Removal) -> std::io::Result<()> {
    let new = dir.join(NEW);
    let mut f = std::fs::File::create(&new)?;
    f.write_all(match r { Removal::Begun => BEGUN, Removal::Done => DONE }.as_bytes())?;
    f.sync_all()?;
    drop(f);
    std::fs::rename(&new, dir.join(FILE))?;
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    Ok(())
}

/// The server has said that the PC is still in the shop: everything stays as it was.
pub fn clear(dir: &Path) -> std::io::Result<()> {
    gone(dir, FILE)
}

fn gone(dir: &Path, name: &str) -> std::io::Result<()> {
    match std::fs::remove_file(dir.join(name)) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// What this PC made: bills, returns, shifts, and whatever waits or was refused. 0 = it may be taken out.
pub fn entries(c: &Connection) -> rusqlite::Result<i64> {
    c.query_row(
        "SELECT (SELECT COUNT(*) FROM bills) + (SELECT COUNT(*) FROM returns) + (SELECT COUNT(*) FROM shifts)
              + (SELECT COUNT(*) FROM outbox WHERE state <> 'sent')",
        [],
        |r| r.get(0),
    )
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Finished {
    /// The next start is a first start.
    Gone,
    /// So many entries were made here after all: nothing was deleted, and [`TAKEN_OUT`] is set.
    Kept(i64),
}

/// After [`Removal::Done`]: the sign-in (`forget_sign_in`), the data and their key go, and last the file
/// that says so. Stopped anywhere, it is done again from the start. The next start is a first start.
/// The settings file for the server stays, and so do copies on a backup drive.
pub fn finish(dir: &Path, key: &KeySource, now_unix: i64, forget_sign_in: impl FnOnce() -> Result<(), String>) -> Result<Finished, String> {
    if read(dir) != Some(Removal::Done) {
        return Err("the server has not taken this PC out".into());
    }
    if std::fs::metadata(dir.join(DB_FILE)).is_ok_and(|m| m.len() > 0) {
        let mut s = secure::open_till_store(dir, key, now_unix).map_err(|e| format!("the data could not be looked at: {e:?}"))?;
        let n = entries(s.conn()).map_err(|e| format!("the data could not be looked at: {e}"))?;
        if n > 0 {
            s.set_setting(TAKEN_OUT, "1").map_err(|e| format!("the data could not be written: {e:?}"))?;
            drop(s);
            clear(dir).map_err(|e| format!("{FILE}: {e}"))?;
            return Ok(Finished::Kept(n));
        }
    }
    forget_sign_in()?;
    // till.db first: without it nothing of the rest means anything
    let of_db = ["", "-wal", "-shm", "-journal"].map(|end| format!("{DB_FILE}{end}"));
    let rest = [lastbill::LAST_BILL_FILE, lastbill::NEW_FILE, autobackup::STATE_FILE, autobackup::NEW_STATE, DONE_FILE, SETUP_FILE];
    for name in of_db.iter().map(String::as_str).chain(rest) {
        gone(dir, name).map_err(|e| format!("{name}: {e}"))?;
    }
    secure::forget_key(key, &dir.join(DB_FILE))?;
    clear(dir).map_err(|e| format!("{FILE}: {e}"))?;
    Ok(Finished::Gone)
}

#[cfg(test)]
#[path = "removal_tests.rs"]
mod tests;
