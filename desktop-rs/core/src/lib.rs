//! bookledger core: the till's screen-free logic, shared by the desktop till and (later)
//! the browser. No screen, database, network, file, printer or system-clock code here:
//! "now" comes in through the `clock::Clock` trait, whose system-time reader stays in
//! the till.

pub mod ageing;
pub mod bill;
pub mod books;
pub mod clock;
pub mod day_book;
pub mod estimate;
pub mod gst_return;
pub mod loan;
pub mod method;
pub mod money;
pub mod payroll;
pub mod purchase;
pub mod receipt;
pub mod refund;
pub mod returns;
pub mod statement;
pub mod wide;
