//! bookledger sync, shared by the till and (later) the full desktop app.
//! `sync` runs the sender thread: shop sign-in, device link, the waiting list sent in
//! order one item at a time, the changed-rows download and the spare key copy. Screens
//! read its state; they never talk to the server themselves.
//!
//! `mock` is a loopback-only stand-in for the server and `synccheck` the checks run by
//! the till's `--selftest` and `--sync-chaos`; both are used by tests too.

pub mod config;
pub mod figures;
pub mod mock;
pub mod pass;
pub mod shop;
pub mod sync;
pub mod synccheck;
pub mod uptime;

mod api;
mod auth;
mod faults;
mod keycopy;
mod link;
mod outbox;
mod people;
pub mod returned;
mod pull;
#[cfg(test)]
mod realserver_tests;
mod shopcopy;
mod wire;

// The modules above were written inside the till and name the core's and the store's
// modules as `crate::bill`, `crate::store` etc.; these keep those paths.
mod bill {
    pub use bookledger_core::bill::*;
}
mod money {
    pub use bookledger_core::money::*;
}
use bookledger_store::{clock, secure, store, units};

/// The tests that keep the disk busy, or measure how long a bill waits for it, run one at a time.
#[cfg(test)]
pub(crate) fn alone() -> std::sync::MutexGuard<'static, ()> {
    static DISK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    DISK.lock().unwrap_or_else(|p| p.into_inner())
}
