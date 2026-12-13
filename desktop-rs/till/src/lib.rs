//! bookledger till: screens, bill maths and the local encrypted store.
//! The screens talk to `store::TillStore`; `store::SqlStore` keeps bills, held bills,
//! shifts and the waiting list (outbox) in one SQLCipher file opened by `secure`.
//! No network, sync or sign-in code yet: waiting rows simply wait for the sender.

pub mod app;
pub mod bill;
pub mod chaos;
pub mod clock;
pub mod money;
pub mod sample;
pub mod secure;
pub mod store;
pub mod fonts;
pub mod headless;
pub mod ui;
pub mod drive;

slint::include_modules!();
