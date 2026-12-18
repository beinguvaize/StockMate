//! bookledger local store, shared by the till and (later) the full desktop app.
//! `store` keeps bills, held bills, shifts, products and the waiting list (outbox) in one
//! SQLCipher file that `secure` opens with a key from the OS credential store; `instance`
//! makes sure one app at a time uses a data folder. No screens, no network.

pub mod clock;
pub mod instance;
pub mod secret;
pub mod secure;
pub mod store;

mod sample;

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
