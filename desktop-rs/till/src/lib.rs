//! bookledger till: screens on sample data.
//! Storage, network, outbox and sign-in are deliberately absent: the screens talk to
//! `store::TillStore`, implemented here only by the in-memory `MemoryStore`.

pub mod app;
pub mod bill;
pub mod clock;
pub mod money;
pub mod sample;
pub mod store;
pub mod fonts;
pub mod headless;
pub mod ui;
pub mod drive;

slint::include_modules!();
