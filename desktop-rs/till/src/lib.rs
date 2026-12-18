//! bookledger till: screens, bill maths and the local encrypted store.
//! The screens talk to `store::TillStore`; `store::SqlStore` keeps bills, held bills,
//! shifts and the waiting list (outbox) in one SQLCipher file opened by `secure`.
//! No network, sync or sign-in code yet: waiting rows simply wait for the sender.

pub mod app;
pub mod bill;
pub mod chaos;
pub mod money;
pub mod fonts;
// Sign-in, the waiting list's sender and the download live in `bookledger-sync`, with the
// test server (`mock`, loopback only) and the sync checks; the till keeps its paths.
pub use bookledger_sync::{config, mock, sync, synccheck};
// The local store lives in `bookledger-store`; the till's code keeps its `crate::store` paths.
pub use bookledger_store::{clock, instance, secure, store};
// Printing lives in `bookledger-print`; the till's code keeps its `crate::printer` paths.
pub use bookledger_print::{fakeprinter, printer, raster, spool, transport};
pub mod headless;
pub mod ui;
pub mod drive;
pub mod receipt;
pub mod preview;
pub mod motion;
pub mod motioncheck;

slint::include_modules!();
