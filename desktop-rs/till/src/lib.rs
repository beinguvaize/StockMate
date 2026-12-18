//! bookledger till: screens, bill maths and the local encrypted store.
//! The screens talk to `store::TillStore`; `store::SqlStore` keeps bills, held bills,
//! shifts and the waiting list (outbox) in one SQLCipher file opened by `secure`.
//! No network, sync or sign-in code yet: waiting rows simply wait for the sender.

pub mod app;
pub mod bill;
pub mod chaos;
pub mod money;
pub mod fonts;
// The local store lives in `bookledger-store`; the till's code keeps its `crate::store` paths.
pub use bookledger_store::{clock, instance, secure, store};
// Printing lives in `bookledger-print`; the till's code keeps its `crate::printer` paths.
pub use bookledger_print::{fakeprinter, printer, raster, spool, transport};
pub mod headless;
pub mod ui;
pub mod drive;
pub mod config;
pub mod wire;
pub mod api;
pub mod auth;
pub mod outbox;
pub mod link;
pub mod pull;
pub mod sync;
pub mod keycopy;
pub mod synccheck;
pub mod receipt;
pub mod preview;
pub mod motion;
pub mod motioncheck;
/// The test server (tests/mock). Loopback only; used by tests, `--selftest` and
/// `--sync-chaos`.
#[path = "../tests/mock/mod.rs"]
pub mod mock;

slint::include_modules!();
