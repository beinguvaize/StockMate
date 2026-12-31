//! bookledger local store, shared by the till and (later) the full desktop app.
//! `store` keeps bills, held bills, shifts, products and the waiting list (outbox) in one
//! SQLCipher file that `secure` opens with a key from the OS credential store; `instance`
//! makes sure one app at a time uses a data folder. No screens, no network.
//!
//! Layout notes for tables the full app adds (measured in the stage 0 file-speed proof,
//! `desktop-rs/proofs/sqlite-speed` on `rust/stage0-proofs`; NOT applied to the till's
//! existing tables, whose format does not change here):
//! * Year reports over the ledger need a covering index, e.g. GL lines on
//!   `(account_code, at, debit, credit)`: trial balance over ~600,000 lines went from
//!   4.4 s to 76 ms on a 308 MB file.
//! * Document lines must sit in time order: key them by a time-ordered id (UUID v7, as
//!   `new_id` in store.rs already makes for the till's own bills) or carry the date in the
//!   key. Lines scattered by random v4 ids (what rows downloaded from the web and phone
//!   carry) made a year GST summary 954 ms; time order made it 132 ms.

pub mod autobackup;
pub mod backup;
pub mod clock;
mod folder;
pub mod instance;
mod kept;
pub mod lastbill;
pub mod removal;
pub mod secret;
pub mod secure;
pub mod sending;
pub mod staff;
pub mod store;
mod turn;
pub mod units;
pub mod usb;

mod pieces;
mod sample;
pub mod slip_shop;

#[cfg(test)]
mod entries_tests;
#[cfg(test)]
mod pieces_tests;
#[cfg(test)]
mod kept_tests;
#[cfg(test)]
mod slip_tests;

// The modules above were written inside the till and name the core's types as
// `crate::money` etc., and print settings as `crate::printer`; these keep those paths.
mod bill {
    pub use bookledger_core::bill::*;
}
mod money {
    pub use bookledger_core::money::*;
}
mod receipt {
    pub use bookledger_core::receipt::*;
}
use bookledger_print::printer;
