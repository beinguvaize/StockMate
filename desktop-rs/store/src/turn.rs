//! Bills first: whose turn it is to write.
//!
//! SQLite lets one connection write at a time, and one that waits only looks again and again.
//! A writer that goes on without a break can take the lock at every look, until the one that
//! waits gives up after [`PATIENCE`] ("database is locked").
//!
//! In this till only the server link writes beside the cashier. So:
//! * while the cashier's connection waits, it says so at every look (`ASKED`);
//! * the server link looks at that after EVERY write, from SQLite's own hook, which runs once
//!   the write lock is free, and begins no other write until the cashier's is done.
//!
//! So a bill waits for the one write that is running when it asks, never for a second one.

use rusqlite::hooks::Wal;
use rusqlite::Connection;
use std::cell::Cell;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// How long a write waits for its turn.
pub(crate) const PATIENCE: Duration = Duration::from_secs(5);
/// No look for this long: the one that waited has given up.
const GONE_MS: u64 = 500;

/// When the cashier's connection last looked at a lock that was taken. 0 = it is not waiting.
static ASKED: AtomicU64 = AtomicU64::new(0);

fn now_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64 + 1
}

/// One look at a lock that is taken. false = give up.
fn look_again(n: i32) -> bool {
    thread_local!(static SINCE: Cell<Option<Instant>> = const { Cell::new(None) });
    if n == 0 {
        SINCE.set(Some(Instant::now()));
    }
    if SINCE.get().is_none_or(|t| t.elapsed() >= PATIENCE) {
        return false;
    }
    std::thread::sleep(Duration::from_millis(if n < 50 { 1 } else { 5 }));
    true
}

fn cashier_waits(n: i32) -> bool {
    ASKED.store(now_ms(), SeqCst);
    let again = look_again(n);
    ASKED.store(if again { now_ms() } else { 0 }, SeqCst);
    again
}

fn cashier_wrote(_: &mut Wal, _: i32) -> rusqlite::Result<()> {
    ASKED.store(0, SeqCst);
    Ok(())
}

fn after_you(_: &mut Wal, _: i32) -> rusqlite::Result<()> {
    let t = Instant::now();
    while t.elapsed() < 2 * PATIENCE {
        let asked = ASKED.load(SeqCst);
        if asked == 0 || now_ms().saturating_sub(asked) > GONE_MS {
            break;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    Ok(())
}

/// How this connection waits for the write lock.
pub(crate) fn wait_like(c: &mut Connection, bills_first: bool) -> rusqlite::Result<()> {
    c.busy_handler(Some(if bills_first { look_again } else { cashier_waits }))
}

/// `bills_first`: this connection lets the cashier's go first. After `prepare`, whose
/// `wal_autocheckpoint` would take the hook away again.
pub(crate) fn set(c: &mut Connection, bills_first: bool) -> rusqlite::Result<()> {
    wait_like(c, bills_first)?;
    c.wal_hook(Some(if bills_first { after_you } else { cashier_wrote }))
}
