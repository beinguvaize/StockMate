//! bookledger till: the screens, the till's flow (`app`) and its checks.
//! Since the stage 2 split the parts the full desktop app will share live in their own
//! crates and are re-exported here under their old names, so `crate::store` etc. still
//! work: `bookledger-print` (fonts, receipt raster, printers), `bookledger-store` (the
//! encrypted local file) and `bookledger-sync` (sign-in, waiting list, sender, download,
//! test server). The screens talk to `store::TillStore`; only `sync` talks to the server.

pub mod app;
pub mod bill;
pub mod chaos;
pub mod money;
pub mod fonts;
// Sign-in, the waiting list's sender and the download live in `bookledger-sync`, with the
// test server (`mock`, loopback only) and the sync checks; the till keeps its paths.
pub use bookledger_sync::{config, mock, returned, shop, sync, synccheck};
// The local store lives in `bookledger-store`; the till's code keeps its `crate::store` paths.
pub use bookledger_store::{autobackup, backup, clock, instance, secure, store, units, usb};
// Printing lives in `bookledger-print`; the till's code keeps its `crate::printer` paths.
pub use bookledger_print::{fakeprinter, printer, raster, spool, transport};
pub mod backupcli;
pub mod backups;
pub mod headless;
pub mod logfile;
pub mod ui;
pub mod drive;
pub mod fitcheck;
pub mod setupcheck;
pub mod noticecheck;
pub mod synclook;
pub mod topbarcheck;
pub mod qty;
pub mod receipt;
pub mod preview;
pub mod motion;
pub mod motioncheck;
pub mod opening;

slint::include_modules!();
