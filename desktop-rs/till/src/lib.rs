//! bookledger till: screens on sample data. See README in the plan folder for scope.
//! Storage, network, outbox and sign-in are deliberately absent: the screens talk to
//! `store::TillStore`, implemented here only by the in-memory `MemoryStore`.

pub mod app;
pub mod bill;
pub mod clock;
pub mod money;
pub mod sample;
pub mod store;

slint::include_modules!();
