//! bookledger printing, shared by the till and (later) the full desktop app.
//! Receipts are drawn by `raster` with the bundled `fonts`, turned into ESC/POS bytes by
//! `printer`, sent by `transport` and queued (never resent by itself) by `spool`.
//! `fakeprinter` is the pretend network printer the tests and `--selftest` print to.

pub mod fakeprinter;
pub mod fonts;
pub mod pages;
pub mod printer;
pub mod raster;
pub mod spool;
pub mod transport;

// The modules above were written inside the till and name the core's money and receipt
// model as `crate::money` / `crate::receipt`; these keep those paths.
mod money {
    pub use bookledger_core::money::*;
}
mod receipt {
    pub use bookledger_core::receipt::*;
}
