//! The till's data interface and its one implementation, a local SQLite database.
//!
//! The screens talk only to [`TillStore`]. [`SqlStore`] keeps everything in one
//! database file on this PC (encrypted with SQLCipher when opened through
//! `secure::open_till_store`); [`MemoryStore::sample`] is the same code on an
//! in-memory database with the sample catalogue, for unit tests and `--shots`.
//!
//! Rules kept here (offline design, approved 12 Dec 2026):
//! * Save first (decision 4): a bill, its lines, its payments and its waiting-list
//!   (outbox) row are written in ONE transaction, with the bill number, before the
//!   cashier sees "saved". Either all of it is on disk or none of it is.
//! * Bill numbers (decision 1): one series per till, `C<till>/<FY>/<n>`, financial
//!   year from the bill's own date, allocated inside that transaction, so a number is
//!   used only by a saved bill and the series has no gaps.
//! * The price on each line is stored on the line and never re-read (decision 5).
//! * Void only a bill still waiting on this PC, with a supervisor PIN; its outbox row
//!   is cancelled and a void row is queued under the same number (decision 8).
//! * Returns only against a bill stored on this PC (decision 8).
//! * Money and quantities are INTEGER columns only (CHECK typeof = 'integer').
//!
//! Nothing here talks to a network. Outbox rows simply wait for the sender.

use crate::units::Unit;
use std::collections::HashMap;
use crate::kept::{Kept, Reading};
use crate::sending::{self, SendFigures, SendRow, SendTab};
use crate::staff::{self, By, Staff, StaffFail};
use crate::bill::{Bill, Line, TaxMode, Totals};
use crate::clock::Stamp;
use crate::receipt::{DocKind, DocLine, Receipt, Shop, SlipCustomer};
use crate::pieces::Pieces;
use crate::sample;
use rusqlite::{params, Connection, ErrorCode, OptionalExtension, TransactionBehavior};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Product {
    pub id: u32,
    pub name: String,
    pub code: String,
    pub barcode: String,
    /// Price per unit, tax included, minor units.
    pub rate: i64,
    pub tax_bp: u32,
    /// Stock on this PC in thousandths. This till's own figure: the server's figure
    /// minus what this till sold since. May go below zero (decision 3).
    pub stock: i64,
    pub cost: i64,
    /// Loose / weighed item: sold in fractional quantities (0.5 kg).
    pub loose: bool,
    /// What it is weighed, poured or measured in. None: none of them, or this till does not know the unit.
    pub unit: Option<Unit>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Cashier,
    Owner,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cashier {
    pub id: u32,
    pub name: String,
    pub role: Role,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Customer {
    pub id: u32,
    pub name: String,
    /// Last 4 digits only: the till never shows a full phone number.
    pub phone_last4: String,
    pub gstin: String,
    /// What the customer owes the shop, minor units.
    pub owes: i64,
}

pub use bookledger_core::method::Method;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HeldBill {
    pub id: u64,
    pub held_at: Stamp,
    pub bill: Bill,
}

/// Where a document stands on the waiting list.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SendState {
    /// On this PC, not sent yet.
    Waiting,
    /// Sent, answer not received: may already be on the server. Never "not saved".
    Unconfirmed,
    /// The server confirmed it.
    Sent,
    /// The server said no. Kept for the owner, never deleted.
    Refused,
    /// Withdrawn before it was sent (a voided bill's sale row).
    Cancelled,
}

impl SendState {
    pub(crate) fn parse(s: &str) -> SendState {
        match s {
            "unconfirmed" => SendState::Unconfirmed,
            "sent" => SendState::Sent,
            "refused" => SendState::Refused,
            "cancelled" => SendState::Cancelled,
            _ => SendState::Waiting,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SavedBill {
    /// Client-made id (UUID v7): the sale id and the idempotency key on the server.
    pub id: String,
    pub number: String,
    pub at: Stamp,
    pub bill: Bill,
    pub totals: Totals,
    /// Amount taken per method (cash is what was kept, not what was tendered).
    pub payments: Vec<(Method, i64)>,
    pub change: i64,
    pub voided: bool,
    pub send: SendState,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SavedReturn {
    pub id: String,
    pub number: String,
    pub bill_id: String,
    pub bill_number: String,
    pub at: Stamp,
    /// Refund, minor units (positive).
    pub amount: i64,
    pub method: Method,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Shift {
    /// Made by the store when the shift opens.
    pub id: String,
    pub cashier_id: u32,
    pub opened_at: Stamp,
    pub opening_cash: i64,
    /// true if the cashier skipped the note count (goes in the shift log).
    pub count_skipped: bool,
}

/// Counts for the top bar.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Waiting {
    /// Bills, returns and voids not yet confirmed by the server (waiting + unconfirmed).
    pub bills: usize,
    pub unconfirmed: usize,
    pub refused: usize,
    /// Number of the oldest refused one (`refused()` has it first, too), or with none refused of the oldest
    /// unconfirmed one ("" if none).
    pub problem_number: String,
    /// The server's refusal code of the oldest refused item ("" if none).
    pub problem_code: String,
}

/// The open shift's sums. Voided bills are in none of them. All 0 with no open shift.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ShiftTakings {
    pub bills: usize,
    pub sales: i64,
    pub discounts: i64,
    /// Taken per way of paying: [cash, upi, card, credit].
    pub by_method: [i64; 4],
    pub returns: usize,
    /// Paid back per way: [cash, upi, card, credit].
    pub refunds: [i64; 4],
}

/// An item the server refused: kept on this PC for the owner, never deleted.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RefusedItem {
    pub seq: i64,
    /// sale, void, return, shift_open, shift_close, customer
    pub kind: String,
    /// Bill or return number when there is one, else the item's id.
    pub number: String,
    pub code: String,
    /// The server's own words.
    pub message: String,
}

/// What the offline-limit and clock checks need (decision 2 and the clock rule).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OfflineClock {
    pub install_unix: i64,
    /// The last contact, in the server's time. None until the server was reached once.
    pub last_sync_unix: Option<i64>,
    /// The server's clock minus this PC's, at that contact.
    pub server_offset_secs: i64,
    /// Was the clock put right since? Decided at the first bill after the contact, and kept until
    /// the next contact. None: no bill yet.
    pub put_right: Option<bool>,
    /// 7 or 30, by plan. Local setting for now; default 30.
    pub plan_days: i64,
    /// Latest bill time this PC has seen. Goes down only to the server's time, at a contact
    /// (`SqlStore::server_time_is`).
    pub high_water_unix: i64,
}

impl OfflineClock {
    /// How long ago the last contact was, when this PC's clock says `now`.
    ///
    /// The contact is in the server's time, the clock may be wrong: it is read either as it is,
    /// or with the difference it had at the contact (see [`looks_put_right`]).
    pub fn secs_without_contact(&self, now: i64) -> i64 {
        // Moving the clock back never adds days: count from the latest time seen.
        let seen = now.max(self.high_water_unix);
        let Some(contact) = self.last_sync_unix else { return (seen - self.install_unix).max(0) };
        (seen - contact + if self.is_put_right(contact, now) { 0 } else { self.server_offset_secs }).max(0)
    }

    /// How far this PC's clock was ahead of the server's at the last contact (below zero: behind). 0: not known,
    /// or put right since.
    pub fn secs_ahead(&self, now: i64) -> i64 {
        match self.last_sync_unix {
            Some(contact) if !self.is_put_right(contact, now) => -self.server_offset_secs,
            _ => 0,
        }
    }

    fn is_put_right(&self, contact: i64, now: i64) -> bool {
        self.put_right.unwrap_or_else(|| looks_put_right(contact, self.server_offset_secs, now))
    }
}

/// Has a clock that was wrong at the last contact been put right since, or is it still wrong?
/// A time before the contact is impossible, so it rules one of the two out. If both are possible
/// it is the one with the shorter time since the contact: a wrong clock alone does not stop a shop.
///
/// Asked anew every day this would change its answer once the days since the contact are more than
/// the clock was off, and give those days away. So it is asked at the first bill, and kept.
fn looks_put_right(contact: i64, offset: i64, now: i64) -> bool {
    let (as_it_is, as_it_was) = (now - contact, now + offset - contact);
    as_it_was < 0 || (as_it_is >= 0 && as_it_is < as_it_was)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StoreError {
    NoShift,
    Empty,
    /// Payments do not add up to the bill total.
    Payments,
    /// The bill is priced in another GST way than the shop's: the server would book another total.
    OtherGstWay,
    /// The disk is full: nothing was written.
    DiskFull,
    /// Any other database failure, with SQLite's own words.
    Db(String),
    NotFound,
    AlreadyVoided,
    /// The bill has left the waiting list (sent or being sent): voiding needs the server.
    NotWaiting,
    HasReturns,
    /// Line number and the quantity still returnable on it.
    TooMuch(usize, i64),
    NothingToReturn,
    /// The money cannot go back that way ([`refund_shut`]).
    RefundWay(Shut),
}

impl std::fmt::Display for StoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

/// Whether a return may be paid out that way. The server is not told how the money went back: it books
/// the return of a named customer as credit on the account and any other as cash. So whatever else the
/// till paid out would be wrong in the books. One switch each, for when `till_process_return` takes
/// `refund_method` (migration 20270291).
const CASH_TO_A_CUSTOMER: bool = false;
const UPI_REFUNDS: bool = false;
const CARD_REFUNDS: bool = false;

/// Why the money cannot go back that way.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shut {
    /// Credit, and nobody to give it to.
    NeedsCustomer = 1,
    /// The web app can pay a named customer out.
    FromTheWebApp = 2,
    NotYet = 3,
}

/// One rule for the screen and for the save. `named`: the bill has a customer.
pub fn refund_shut(m: Method, named: bool) -> Option<Shut> {
    let open = match m {
        Method::Credit => return (!named).then_some(Shut::NeedsCustomer),
        Method::Cash => !named || CASH_TO_A_CUSTOMER,
        Method::Upi => UPI_REFUNDS,
        Method::Card => CARD_REFUNDS,
    };
    (!open).then_some(if named { Shut::FromTheWebApp } else { Shut::NotYet })
}

/// What return mode starts with.
pub fn first_refund(named: bool) -> Method {
    if refund_shut(Method::Cash, named).is_none() { Method::Cash } else { Method::Credit }
}

/// What can still come back on each line of a bill: sold less already returned (never
/// below zero). `before` may be shorter than `sold` (missing = nothing returned).
pub fn left_to_return(sold: &[i64], before: &[i64]) -> Vec<i64> {
    sold.iter().enumerate().map(|(i, s)| (s - before.get(i).copied().unwrap_or(0)).max(0)).collect()
}

/// A line of a return on the server.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Back {
    /// The server's product id.
    pub product: String,
    /// Thousandths.
    pub qty: i64,
    /// The price (millionths) and the GST rate (basis points) that the server booked it at; nothing there is 0,
    /// as the server takes it.
    pub rate: i64,
    pub tax_bp: i64,
}

/// The server takes a returned price for the bill's when they are half a paisa apart or less (`sale_units_back`,
/// 20270253: 0.00501), in millionths.
const SAME_PRICE: i64 = 5_010;

/// What came back on a bill on other tills or on the web, as the server says it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Elsewhere {
    pub goods: Vec<Back>,
    /// What the server booked for it, in paise.
    pub given: i64,
    /// The bill has other lines, another total or another discount on the server than on this PC: it was
    /// edited there.
    pub edited: bool,
    /// The bill was voided or deleted there: goods and money are settled, nothing is paid for it.
    pub voided: bool,
    /// A bill without a customer here has one there: the server puts the refund on that account, so cash
    /// from the drawer would be the same money a second time.
    pub named: bool,
    /// A bill of a customer here has another one there, or none: the server puts the refund on that account.
    pub other_customer: bool,
    /// Who the bill belongs to there, when that is not as here: None = nobody, empty = a customer whose name is
    /// not on this PC.
    pub holder: Option<String>,
    /// The server said all of this: the bill itself, its lines and what came back. False: some of it is not
    /// known (no internet, no answer in time).
    pub checked: bool,
}

impl Elsewhere {
    /// The server has another bill than this PC: nothing is paid for it here, whatever else is known.
    pub fn other_bill(&self) -> bool {
        self.voided || self.edited || self.named || self.other_customer
    }
}

/// A line of a bill on the server: the product's id, quantity and price in millionths.
pub type ServerLine = (String, i64, i64);

/// The return limit, one rule for the screen and for the save: the first line asking for
/// more than is left on it, with what is left. Lines asking for 0 or less are not returns.
pub fn over_limit(sold: &[i64], before: &[i64], want: &[i64]) -> Option<(usize, i64)> {
    let left = left_to_return(sold, before);
    left.iter().enumerate().find(|(i, l)| want.get(*i).copied().unwrap_or(0) > **l).map(|(i, l)| (i, *l))
}

fn db_err(e: rusqlite::Error) -> StoreError {
    match e.sqlite_error_code() {
        Some(ErrorCode::DiskFull) => StoreError::DiskFull,
        Some(ErrorCode::DatabaseBusy) => StoreError::Db(format!("the data was in use for too long, try again ({e})")),
        _ => StoreError::Db(e.to_string()),
    }
}

/// Everything the till screens need from storage.
pub trait TillStore {
    /// The till's record of its last bill was gone and was made again: the last numbers in the
    /// data, to be compared with the last printed bill. Until `confirm_last_bill`.
    fn last_bill_remade(&self) -> Option<String> {
        None
    }
    fn confirm_last_bill(&mut self) -> Result<(), StoreError> {
        Ok(())
    }
    /// Something that went wrong beside a save that worked, for the owner. Told once.
    fn take_problem(&mut self) -> Option<String> {
        None
    }
    fn shop_name(&self) -> String;
    fn till_name(&self) -> String;
    /// Short code of this till, used in bill numbers ("C1").
    fn till_code(&self) -> String;

    /// Who can bill on this PC: of a linked shop the people who have a PIN here and may make
    /// sales, else the sample cashiers.
    fn cashiers(&self) -> Vec<Cashier>;
    /// The till is linked to a shop: its own people use it, and no sample PIN opens anything.
    fn has_shop(&self) -> bool;
    /// The shop's people, switched-off ones too. Empty: the list did not come yet.
    fn people(&self) -> Vec<Staff>;
    /// Checked on this PC so the till opens without internet.
    fn check_person(&mut self, id: u32, pin: &str, at: Stamp) -> Result<Cashier, StaffFail>;
    /// Whose PIN is it, of those who may approve a void or "No sale"? `asker` is signed in.
    fn check_approval(&mut self, asker: u32, pin: &str, at: Stamp) -> Result<Cashier, StaffFail>;
    fn check_owner(&mut self, id: u32, pin: &str, at: Stamp) -> Result<(), StaffFail>;
    /// Nobody is signed in: is it the PIN of one of the owners? Whose.
    fn check_any_owner(&mut self, pin: &str, at: Stamp) -> Result<u32, StaffFail>;
    fn set_pin(&mut self, id: u32, pin: &str, by: By, at: Stamp) -> Result<(), StaffFail>;
    fn clear_pin(&mut self, id: u32, by: By, at: Stamp) -> Result<(), StaffFail>;
    /// Minutes to wait after too many wrong PINs.
    fn pin_wait(&self) -> i64;
    /// The person at the till now: bills and returns from here on are theirs, also in a shift that
    /// somebody else opened. None = the one who opened the shift.
    fn set_biller(&mut self, id: Option<u32>);

    fn product_count(&self) -> usize;
    fn product(&self, id: u32) -> Option<Product>;
    /// The shop's GST way and these products as they are priced in it, read in one moment. A product
    /// that the shop has deleted is there too.
    fn priced(&self, ids: &[u32]) -> (TaxMode, Vec<Option<Product>>);
    /// Every typed word starts a word of the name or code; if nothing matches, the text
    /// anywhere in the name. Returns up to `limit` products and the total that match.
    fn search_products(&self, q: &str, limit: usize) -> (Vec<Product>, usize);
    /// The same, with the loose items first: a weight was typed.
    fn search_weighed(&self, q: &str, limit: usize) -> (Vec<Product>, usize);
    /// For what `search_products` finds nothing for: words begun and run together ("paroil" for "Parachute
    /// Oil"). A near match only: nobody may take the first of them without looking.
    /// `loose_first`: a weight was typed.
    fn search_near(&self, q: &str, limit: usize, loose_first: bool) -> (Vec<Product>, usize);
    fn find_barcode(&self, barcode: &str) -> Option<Product>;

    fn customers(&self, q: &str) -> Vec<Customer>;
    fn customer(&self, id: u32) -> Option<Customer>;
    fn add_customer(&mut self, name: &str, phone: &str, gstin: &str, at: Stamp) -> Result<Customer, StoreError>;

    /// Cash counted at the last close, if any.
    fn last_close_cash(&self) -> Option<i64>;
    fn open_shift(&mut self, shift: Shift) -> Result<Shift, StoreError>;
    fn shift(&self) -> Option<Shift>;
    /// Bills saved in the open shift, oldest first (voided ones included, flagged).
    fn shift_bills(&self) -> Vec<SavedBill>;
    fn shift_returns(&self) -> Vec<SavedReturn>;
    /// (sales total, bill count) of the open shift, voided bills left out. Asked at every key.
    fn shift_figures(&self) -> (i64, usize);
    /// The same shift for closing it.
    fn shift_takings(&self) -> ShiftTakings;
    /// Opening cash + cash kept on this shift's bills (not voided) - cash refunds.
    fn expected_cash(&self) -> i64;
    fn close_shift(&mut self, counted_cash: i64, note: &str, at: Stamp) -> Result<(), StoreError>;

    /// The number the next saved bill will get (shown before the first item).
    fn peek_bill_number(&self, at: &Stamp) -> String;
    fn save_bill(&mut self, at: Stamp, bill: Bill, payments: Vec<(Method, i64)>, change: i64) -> Result<SavedBill, StoreError>;

    fn hold(&mut self, at: Stamp, bill: Bill) -> Result<u64, StoreError>;
    fn held(&self) -> Vec<HeldBill>;
    /// Moves a held bill into the bill in progress, in one step.
    fn take_held(&mut self, id: u64) -> Result<Option<HeldBill>, StoreError>;
    fn delete_held(&mut self, id: u64) -> Result<bool, StoreError>;
    /// The bill in progress, kept after every change so a power cut keeps the cart.
    fn save_cart(&mut self, at: Stamp, bill: &Bill) -> Result<(), StoreError>;
    fn load_cart(&mut self) -> Option<Bill>;
    /// The product goes on the bill in progress in this unit. `first`: nothing of it is on the bill yet.
    fn note_unit(&mut self, product_id: u32, unit: Option<Unit>, first: bool);
    /// Is `now` still the unit in which the product is on the bill in progress? Yes too if that was not
    /// written down.
    fn unit_still(&self, product_id: u32, now: Option<Unit>) -> bool;
    /// The units in which the lines of a saved bill were sold, in line order. None: not known.
    fn sold_units(&self, bill_id: &str) -> Vec<Option<Unit>>;

    fn waiting(&self) -> Waiting;
    fn offline_clock(&self) -> OfflineClock;
    /// What prices mean on a new bill: the linked shop's tax mode (INCLUSIVE before).
    fn tax_mode(&self) -> TaxMode;
    /// The shop has another GST way by now, and this till still bills in the old one: the prices for it
    /// could not all be read yet.
    fn gst_waits(&self) -> bool;
    /// What the server refused, oldest first ("Needs the owner").
    fn refused(&self) -> Vec<RefusedItem>;
    /// For the sync centre. `midnight`: when today began on the shop's clock.
    fn send_figures(&self, midnight: i64) -> Result<SendFigures, StoreError>;
    fn send_list(&self, tab: SendTab, midnight: i64, offset_min: i64, limit: usize) -> Result<Vec<SendRow>, StoreError>;
    /// Highest waiting-list row number: changes whenever something new is to be sent.
    fn outbox_mark(&self) -> i64;

    /// This PC's bills, newest first.
    fn recent_bills(&self, limit: usize) -> Vec<SavedBill>;
    /// This PC's bills whose number is `q` (any case), or ends in "/`q`" ("14" finds
    /// C1/26-27/14), newest first.
    fn find_bills(&self, q: &str, limit: usize) -> Vec<SavedBill>;
    /// Quantity already returned per line of a bill (thousandths, line order).
    fn returned_qty(&self, bill_id: &str) -> Vec<i64>;
    /// The same with what came back elsewhere, on the lines the server takes it from: those of the product at
    /// that price and GST rate. What fits none of them goes in the order of the bill, where lines of one price
    /// and GST rate count as one, at the place of the first of them. Never more than was sold.
    fn returned_with(&self, bill_id: &str, others: &[Back]) -> Vec<i64>;
    /// The data file itself, for what is asked of it outside this trait. None: there is no file.
    fn file(&self) -> Option<&SqlStore> {
        None
    }
    /// Refunded on this bill so far, all its returns on this PC (minor units).
    fn returned_amount(&self, bill_id: &str) -> i64;
    fn void_bill(&mut self, bill_id: &str, by: &Cashier, reason: &str, at: Stamp) -> Result<(), StoreError>;
    /// `qty` per bill line (thousandths, 0 = not returned).
    fn save_return(&mut self, at: Stamp, bill_id: &str, qty: &[i64], method: Method) -> Result<SavedReturn, StoreError> {
        self.save_return_with(at, bill_id, qty, method, &Elsewhere::default())
    }
    /// The same, when it is known what came back elsewhere: that counts for the money, not for the limit
    /// (`over_limit` with `returned_with` is the screen's).
    fn save_return_with(&mut self, at: Stamp, bill_id: &str, qty: &[i64], method: Method, elsewhere: &Elsewhere) -> Result<SavedReturn, StoreError>;
    /// What the customer gets back for `qty`, per line: the figure on the screen and the one that is saved.
    fn refund_of(&self, bill: &SavedBill, qty: &[i64], elsewhere: &Elsewhere) -> Vec<i64>;

    // ---- printing (receipt.rs, printer.rs)

    /// The shop's details as the web's slip prints them (from the server's profile).
    fn shop(&self) -> Shop;
    /// A saved bill as its receipt: every figure as stored when it was saved.
    fn bill_receipt(&self, bill_id: &str) -> Option<Receipt>;
    /// A saved return as its slip (stored refund per line and in total).
    fn return_receipt(&self, return_id: &str) -> Option<Receipt>;
    fn print_settings(&self) -> crate::printer::Settings;
    fn save_print_settings(&mut self, s: &crate::printer::Settings) -> Result<(), StoreError>;
    /// A setting of this PC only (never sent, never pulled), e.g. `ui_motion`.
    fn local_setting(&self, key: &str) -> Option<String>;
    fn save_local_setting(&mut self, key: &str, value: &str) -> Result<(), StoreError>;
    /// "No sale": the drawer opened with no bill, with a supervisor's PIN and a reason.
    /// Kept on this PC only (the server contract has no place for it).
    fn record_no_sale(&mut self, at: Stamp, cashier_id: u32, supervisor_id: u32, reason: &str) -> Result<(), StoreError>;
    /// Newest first.
    fn no_sales(&self, limit: usize) -> Vec<NoSale>;
}

/// A drawer opened with no bill ("no sale").
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NoSale {
    pub at: Stamp,
    pub cashier_id: u32,
    pub supervisor_id: u32,
    pub reason: String,
    pub shift_id: Option<String>,
}

// ---------------------------------------------------------------------------- schema

/// Default FTS tokenizer, from the proof (b3): unicode61's default classes treat Indic
/// vowel signs and virama (Unicode M*) as separators, so a Malayalam prefix like "മു"
/// matched every "മ…" word. Keeping M* inside words fixes it for all four scripts.
pub const TOKENIZER: &str = "unicode61 remove_diacritics 0 categories 'L* N* Co M*'";

/// Versioned schema. A migration runs once, inside a transaction, and is recorded in
/// `schema_migrations`. Never edit a shipped migration: add the next one.
const MIGRATIONS: &[(i64, &str)] = &[
    (
    1,
    r#"
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);

CREATE TABLE products (
  id          INTEGER PRIMARY KEY,
  name        TEXT NOT NULL,
  code        TEXT NOT NULL DEFAULT '',
  barcode     TEXT,
  rate        INTEGER NOT NULL CHECK (typeof(rate) = 'integer'),
  tax_bp      INTEGER NOT NULL CHECK (typeof(tax_bp) = 'integer'),
  stock_milli INTEGER NOT NULL DEFAULT 0 CHECK (typeof(stock_milli) = 'integer'),
  cost        INTEGER NOT NULL DEFAULT 0 CHECK (typeof(cost) = 'integer'),
  loose       INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX products_barcode ON products(barcode) WHERE barcode IS NOT NULL;
CREATE VIRTUAL TABLE products_fts USING fts5(
  name, code, content='products', content_rowid='id',
  tokenize = "@TOKENIZER@", prefix = '1 2 3'
);
-- Mid-word search: trigram index over names (any script; needs 3+ code points).
CREATE VIRTUAL TABLE products_tri USING fts5(
  name, content='products', content_rowid='id', tokenize = 'trigram'
);
CREATE TRIGGER products_ai AFTER INSERT ON products BEGIN
  INSERT INTO products_fts(rowid, name, code) VALUES (new.id, new.name, new.code);
  INSERT INTO products_tri(rowid, name) VALUES (new.id, new.name);
END;
CREATE TRIGGER products_ad AFTER DELETE ON products BEGIN
  INSERT INTO products_fts(products_fts, rowid, name, code) VALUES ('delete', old.id, old.name, old.code);
  INSERT INTO products_tri(products_tri, rowid, name) VALUES ('delete', old.id, old.name);
END;
CREATE TRIGGER products_au AFTER UPDATE OF name, code ON products BEGIN
  INSERT INTO products_fts(products_fts, rowid, name, code) VALUES ('delete', old.id, old.name, old.code);
  INSERT INTO products_fts(rowid, name, code) VALUES (new.id, new.name, new.code);
  INSERT INTO products_tri(products_tri, rowid, name) VALUES ('delete', old.id, old.name);
  INSERT INTO products_tri(rowid, name) VALUES (new.id, new.name);
END;

CREATE TABLE customers (
  id          INTEGER PRIMARY KEY,
  uid         TEXT NOT NULL UNIQUE,
  name        TEXT NOT NULL,
  phone_last4 TEXT NOT NULL DEFAULT '',
  gstin       TEXT NOT NULL DEFAULT '',
  owes        INTEGER NOT NULL DEFAULT 0 CHECK (typeof(owes) = 'integer')
);

CREATE TABLE shifts (
  id             TEXT PRIMARY KEY,
  cashier_id     INTEGER NOT NULL,
  opened_unix    INTEGER NOT NULL,
  offset_min     INTEGER NOT NULL,
  opening_cash   INTEGER NOT NULL CHECK (typeof(opening_cash) = 'integer'),
  count_skipped  INTEGER NOT NULL,
  closed_unix    INTEGER,
  counted_cash   INTEGER,
  expected_cash  INTEGER,
  note           TEXT
);
CREATE UNIQUE INDEX shifts_one_open ON shifts((1)) WHERE closed_unix IS NULL;

-- One running number per series and financial year. Bumped inside the save.
CREATE TABLE series (
  series TEXT NOT NULL,
  fy     TEXT NOT NULL,
  last_n INTEGER NOT NULL,
  PRIMARY KEY (series, fy)
);

CREATE TABLE bills (
  id            TEXT PRIMARY KEY,
  number        TEXT NOT NULL UNIQUE,
  series        TEXT NOT NULL,
  fy            TEXT NOT NULL,
  n             INTEGER NOT NULL,
  shift_id      TEXT NOT NULL REFERENCES shifts(id),
  cashier_id    INTEGER NOT NULL,
  customer_id   INTEGER,
  at_unix       INTEGER NOT NULL,
  offset_min    INTEGER NOT NULL,
  line_count    INTEGER NOT NULL,
  pay_count     INTEGER NOT NULL,
  gross         INTEGER NOT NULL CHECK (typeof(gross) = 'integer'),
  discount      INTEGER NOT NULL CHECK (typeof(discount) = 'integer'),
  total         INTEGER NOT NULL CHECK (typeof(total) = 'integer'),
  taxable       INTEGER NOT NULL CHECK (typeof(taxable) = 'integer'),
  tax           INTEGER NOT NULL CHECK (typeof(tax) = 'integer'),
  change_given  INTEGER NOT NULL CHECK (typeof(change_given) = 'integer'),
  status        TEXT NOT NULL DEFAULT 'saved' CHECK (status IN ('saved','void')),
  void_by       INTEGER,
  void_unix     INTEGER,
  void_reason   TEXT,
  UNIQUE (series, fy, n)
);

CREATE TABLE bill_lines (
  bill_id           TEXT NOT NULL REFERENCES bills(id),
  line_no           INTEGER NOT NULL,
  product_id        INTEGER NOT NULL,
  name              TEXT NOT NULL,
  code              TEXT NOT NULL,
  qty_milli         INTEGER NOT NULL CHECK (typeof(qty_milli) = 'integer' AND qty_milli > 0),
  loose             INTEGER NOT NULL,
  rate              INTEGER NOT NULL CHECK (typeof(rate) = 'integer'),
  tax_bp            INTEGER NOT NULL,
  cost              INTEGER NOT NULL,
  amount            INTEGER NOT NULL CHECK (typeof(amount) = 'integer'),
  disc_share        INTEGER NOT NULL CHECK (typeof(disc_share) = 'integer'),
  stock_after_milli INTEGER,
  PRIMARY KEY (bill_id, line_no)
);

CREATE TABLE bill_payments (
  bill_id TEXT NOT NULL REFERENCES bills(id),
  n       INTEGER NOT NULL,
  method  TEXT NOT NULL CHECK (method IN ('cash','upi','card','credit')),
  amount  INTEGER NOT NULL CHECK (typeof(amount) = 'integer'),
  PRIMARY KEY (bill_id, n)
);

CREATE TABLE returns (
  id          TEXT PRIMARY KEY,
  number      TEXT NOT NULL UNIQUE,
  series      TEXT NOT NULL,
  fy          TEXT NOT NULL,
  n           INTEGER NOT NULL,
  bill_id     TEXT NOT NULL REFERENCES bills(id),
  shift_id    TEXT NOT NULL REFERENCES shifts(id),
  at_unix     INTEGER NOT NULL,
  offset_min  INTEGER NOT NULL,
  line_count  INTEGER NOT NULL,
  amount      INTEGER NOT NULL CHECK (typeof(amount) = 'integer'),
  method      TEXT NOT NULL CHECK (method IN ('cash','upi','card','credit')),
  UNIQUE (series, fy, n)
);
CREATE TABLE return_lines (
  return_id TEXT NOT NULL REFERENCES returns(id),
  line_no   INTEGER NOT NULL,
  qty_milli INTEGER NOT NULL CHECK (typeof(qty_milli) = 'integer' AND qty_milli > 0),
  amount    INTEGER NOT NULL CHECK (typeof(amount) = 'integer'),
  PRIMARY KEY (return_id, line_no)
);

-- The waiting list. Strict FIFO by seq; one sender (not built yet) takes the oldest.
CREATE TABLE outbox (
  seq          INTEGER PRIMARY KEY AUTOINCREMENT,
  op_id        TEXT NOT NULL UNIQUE,
  kind         TEXT NOT NULL CHECK (kind IN ('sale','void','return','shift_open','shift_close','customer')),
  ref_id       TEXT NOT NULL,
  payload      TEXT NOT NULL,
  state        TEXT NOT NULL DEFAULT 'waiting' CHECK (state IN ('waiting','unconfirmed','sent','refused','cancelled')),
  attempts     INTEGER NOT NULL DEFAULT 0,
  last_error   TEXT,
  created_unix INTEGER NOT NULL
);
CREATE INDEX outbox_ref ON outbox(ref_id);

-- Held bills, and the one bill in progress (kind = 'cart').
CREATE TABLE held (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  kind        TEXT NOT NULL CHECK (kind IN ('held','cart')),
  held_unix   INTEGER NOT NULL,
  offset_min  INTEGER NOT NULL,
  customer_id INTEGER,
  discount    INTEGER NOT NULL CHECK (typeof(discount) = 'integer'),
  line_count  INTEGER NOT NULL
);
CREATE UNIQUE INDEX held_one_cart ON held(kind) WHERE kind = 'cart';
CREATE TABLE held_lines (
  held_id    INTEGER NOT NULL REFERENCES held(id) ON DELETE CASCADE,
  line_no    INTEGER NOT NULL,
  product_id INTEGER NOT NULL,
  name       TEXT NOT NULL,
  code       TEXT NOT NULL,
  qty_milli  INTEGER NOT NULL CHECK (typeof(qty_milli) = 'integer'),
  loose      INTEGER NOT NULL,
  rate       INTEGER NOT NULL CHECK (typeof(rate) = 'integer'),
  tax_bp     INTEGER NOT NULL,
  cost       INTEGER NOT NULL,
  PRIMARY KEY (held_id, line_no)
);
"#,
    ),
    (
        2,
        r#"
-- Link to a shop on the server (the sender and the data pull). 12 Dec 2026.
-- Products and customers pulled from the server keep the server's id; local integer
-- ids stay the till's own (bill lines and held bills point at them).
ALTER TABLE products ADD COLUMN server_id TEXT;
ALTER TABLE products ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0;
ALTER TABLE products ADD COLUMN hsn TEXT;
-- The server's stock at this till's location, thousandths (stock_milli is the till's
-- own figure: this minus what the till sold since and the server has not seen yet).
ALTER TABLE products ADD COLUMN server_stock_milli INTEGER;
CREATE UNIQUE INDEX products_server_id ON products(server_id) WHERE server_id IS NOT NULL;
-- Server barcodes are not unique; the first match wins.
DROP INDEX products_barcode;
CREATE INDEX products_barcode ON products(barcode) WHERE barcode IS NOT NULL;

ALTER TABLE customers ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0;
ALTER TABLE customers ADD COLUMN from_server INTEGER NOT NULL DEFAULT 0;

-- The product's server id as it was when the bill was saved (what the server is sent).
ALTER TABLE bill_lines ADD COLUMN product_sid TEXT;
-- INCLUSIVE / EXCLUSIVE / NONE: what the prices on this bill mean.
ALTER TABLE bills ADD COLUMN tax_mode TEXT NOT NULL DEFAULT 'INCLUSIVE';

-- The server's answer: kept for the owner (flags, refusal reason, provisional close).
ALTER TABLE outbox ADD COLUMN result TEXT;
ALTER TABLE outbox ADD COLUMN code TEXT;
ALTER TABLE outbox ADD COLUMN done_unix INTEGER;
-- A shift close the server answered as provisional: sent again once the list is empty.
ALTER TABLE outbox ADD COLUMN recheck INTEGER NOT NULL DEFAULT 0;

-- Pull watermarks per server table: `since` is a server time; cur_* is the keyset
-- cursor of a table read that has not finished (resumes after a kill).
CREATE TABLE sync_marks (
  tbl     TEXT PRIMARY KEY,
  since   TEXT NOT NULL,
  cur_upd TEXT,
  cur_id  TEXT
);
-- Server rows the till keeps but does not use yet (price lists, units, categories).
CREATE TABLE server_rows (
  tbl        TEXT NOT NULL,
  id         TEXT NOT NULL,
  updated_at TEXT,
  deleted    INTEGER NOT NULL DEFAULT 0,
  row        TEXT NOT NULL,
  PRIMARY KEY (tbl, id)
);
CREATE TABLE stock_locations (
  id         TEXT PRIMARY KEY,
  type       TEXT,
  created_at TEXT,
  deleted    INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE stock_balances (
  id          TEXT PRIMARY KEY,
  product_sid TEXT NOT NULL,
  location_id TEXT,
  qty_milli   INTEGER NOT NULL CHECK (typeof(qty_milli) = 'integer')
);
CREATE INDEX stock_balances_product ON stock_balances(product_sid);
"#,
    ),
    (
        3,
        r#"
-- "No sale" drawer opens (12 Dec 2026): who, when, why, which supervisor allowed it.
-- On this PC only: the server contract has no table for it (nothing here is sent).
CREATE TABLE drawer_opens (
  id            INTEGER PRIMARY KEY,
  at_unix       INTEGER NOT NULL,
  offset_min    INTEGER NOT NULL,
  cashier_id    INTEGER NOT NULL,
  supervisor_id INTEGER NOT NULL,
  reason        TEXT NOT NULL,
  shift_id      TEXT
);
"#,
    ),
    // Was the copy of the shop, before any till was given out with it: see version 5.
    (4, "-- nothing"),
    (5, include_str!("shop.sql")),
    (6, include_str!("staff.sql")),
    (7, include_str!("staff2.sql")),
    (8, include_str!("staff3.sql")),
    (
        9,
        r#"
-- Sent entries stay for good, and the few that wait or were refused are looked up all the
-- time: this keeps that as quick with 200,000 entries as with 200. With the time in it, it also
-- finds what was sent today.
CREATE INDEX outbox_state ON outbox(state, done_unix);
-- The few closed shifts that are sent once more; looked for in every round.
CREATE INDEX outbox_recheck ON outbox(seq) WHERE recheck = 1;
"#,
    ),
    (
        10,
        r#"
-- What the prices on a held bill mean (as `bills.tax_mode`). Nobody wrote it down before, so a bill
-- that is here now has the shop's GST way of this moment.
ALTER TABLE held ADD COLUMN tax_mode TEXT NOT NULL DEFAULT 'INCLUSIVE';
UPDATE held SET tax_mode = COALESCE((SELECT value FROM settings WHERE key = 'tax_mode'), 'INCLUSIVE');
-- The product's price as the shop typed it, and whether GST is in it. `rate` is made of these for the
-- shop's GST way, so another way changes every rate at once, without the server. NULL = not read
-- since: all products are read once more.
ALTER TABLE products ADD COLUMN price INTEGER;
ALTER TABLE products ADD COLUMN price_inclusive INTEGER NOT NULL DEFAULT 0;
DELETE FROM sync_marks WHERE tbl = 'products';
"#,
    ),
    (11, include_str!("shop_gst_mode.sql")),
    (
        12,
        r#"
-- The product's unit as the shop typed it, for "100g*onion". '' = not read since: all products are read
-- once more. The sample shop's loose items are sold by the kilo.
ALTER TABLE products ADD COLUMN unit TEXT NOT NULL DEFAULT '';
UPDATE products SET unit = 'KG' WHERE loose = 1 AND server_id IS NULL;
DELETE FROM sync_marks WHERE tbl = 'products';
"#,
    ),
    (
        13,
        r#"
-- The unit that a line is sold in, for "100g" typed on it: the shop can give the product another one later.
-- '' = not a weight, or not written down (a line from before).
ALTER TABLE held_lines ADD COLUMN unit TEXT NOT NULL DEFAULT '';
ALTER TABLE bill_lines ADD COLUMN unit TEXT NOT NULL DEFAULT '';
"#,
    ),
    (
        14,
        r#"
-- What the shop chose for its slip was not kept: the shop's row is read once more.
DELETE FROM sync_marks WHERE tbl = 'business_profile';
-- In which order the server's answers came (1, 2, 3 ...), so that a customer's balance is known to have been
-- read after them or not. By this and not by a time: the PC's clock can be set back.
ALTER TABLE outbox ADD COLUMN sent_n INTEGER;
CREATE INDEX outbox_sent_n ON outbox(sent_n) WHERE sent_n IS NOT NULL;
"#,
    ),
];

/// Setting: the customers were read from the server when it had given this many answers (`outbox.sent_n`).
/// Missing = not since this till keeps count.
pub const CUSTOMERS_READ: &str = "customers_read_n";

/// The newest data version this build knows (its last migration).
pub fn known_version() -> i64 {
    MIGRATIONS.iter().map(|(v, _)| *v).max().unwrap_or(0)
}

/// Why this build must not touch a data file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum VersionProblem {
    /// A newer build has already changed the file's layout.
    Newer { file: i64, known: i64 },
    /// The version record is missing or damaged in a file that has data in it.
    Unreadable(String),
}

/// Reads the version recorded in `schema_migrations` (every build so far writes it).
/// Only reads. A new, empty file is fine; so is one that was cut off between making the
/// version table and the first migration.
pub fn check_version(c: &Connection) -> rusqlite::Result<Result<(), VersionProblem>> {
    let bad = |why: &str| Ok(Err(VersionProblem::Unreadable(why.into())));
    let (marker, others): (i64, i64) = c.query_row(
        "SELECT COALESCE(SUM(name = 'schema_migrations'), 0), COALESCE(SUM(name <> 'schema_migrations'), 0)
           FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if marker == 0 {
        return if others == 0 { Ok(Ok(())) } else { bad("the file has no version record") };
    }
    let row = c.query_row(
        "SELECT COUNT(DISTINCT version), COALESCE(SUM(typeof(version) <> 'integer' OR version < 1), 0), COALESCE(MAX(version), 0) FROM schema_migrations",
        [],
        |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, rusqlite::types::Value>(2)?)),
    );
    let (rows, damaged, max) = match row {
        Ok(x) => x,
        // the table is there but is not the one we write (a missing column)
        Err(rusqlite::Error::SqlInputError { .. }) => return bad("the version record is damaged"),
        Err(e) => return Err(e),
    };
    let known = known_version();
    match max {
        _ if rows == 0 && others > 0 => bad("the version record is empty"),
        rusqlite::types::Value::Integer(file) if damaged == 0 && file > known => Ok(Err(VersionProblem::Newer { file, known })),
        // versions are recorded one by one from 1, so a gap means lost rows; going on would
        // run an old migration again over its own tables
        rusqlite::types::Value::Integer(file) if damaged == 0 && file != rows => bad("the version record is incomplete"),
        // the newest rows are lost: the file already holds what the next migration makes
        rusqlite::types::Value::Integer(file) if damaged == 0 && file < known && ahead_of(c, file)? => bad("the version record is incomplete"),
        rusqlite::types::Value::Integer(_) if damaged == 0 => Ok(Ok(())),
        _ => bad("the version record is damaged"),
    }
}

/// True if the file holds a table, column, index or trigger that only a migration after
/// `version` makes. Each migration is one transaction, so a file really at `version` has
/// none of them. Only reads `c`; the comparison is built in memory.
fn ahead_of(c: &Connection, version: i64) -> rusqlite::Result<bool> {
    let made_by = |last: i64| {
        let mut m = Connection::open_in_memory()?;
        prepare_to(&mut m, last)?;
        schema_names(&m)
    };
    let (then, now, here) = (made_by(version)?, made_by(i64::MAX)?, schema_names(c)?);
    Ok(now.difference(&then).any(|x| here.contains(x)))
}

/// Names of the tables, indexes and triggers, and `table.column` for ordinary tables.
fn schema_names(c: &Connection) -> rusqlite::Result<std::collections::BTreeSet<String>> {
    c.prepare(
        "SELECT type || ' ' || name FROM sqlite_master
         UNION SELECT 'column ' || t.name || '.' || i.name FROM sqlite_master t JOIN pragma_table_info(t.name) i
          WHERE t.type = 'table' AND t.sql NOT LIKE 'CREATE VIRTUAL%'",
    )?
    .query_map([], |r| r.get(0))?
    .collect()
}

/// Applies connection settings and any migrations not yet recorded. Callers run
/// [`check_version`] first: this writes.
pub fn prepare(c: &mut Connection) -> rusqlite::Result<()> {
    prepare_to(c, i64::MAX)
}

/// `prepare`, stopping after version `last` (tests make older files with it).
pub(crate) fn prepare_to(c: &mut Connection, last: i64) -> rusqlite::Result<()> {
    // WAL keeps reads fast while a bill is written; FULL makes each commit durable
    // before it returns (a bill is "saved" only once it would survive a power cut).
    c.pragma_update(None, "journal_mode", "WAL")?;
    c.pragma_update(None, "synchronous", "FULL")?;
    // SqlStore::new_generation does it
    c.query_row("PRAGMA wal_autocheckpoint = 0", [], |_| Ok(()))?;
    c.pragma_update(None, "foreign_keys", "ON")?;
    c.busy_timeout(crate::turn::PATIENCE)?;
    // before anything else is written: this may begin a new -wal
    count_on(c, |_| Ok(()))?;
    c.execute_batch("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, applied_unix INTEGER NOT NULL)")?;
    for (v, sql) in MIGRATIONS.iter().filter(|(v, _)| *v <= last) {
        let done: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version = ?1)", [v], |r| r.get(0))?;
        if done {
            continue;
        }
        let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(&sql.replace("@TOKENIZER@", &TOKENIZER.replace('"', "\"\"")))?;
        tx.execute("INSERT INTO schema_migrations (version, applied_unix) VALUES (?1, strftime('%s','now'))", [v])?;
        tx.commit()?;
    }
    Ok(())
}

pub fn schema_version(c: &Connection) -> rusqlite::Result<i64> {
    c.query_row("SELECT COALESCE(MAX(version), 0) FROM schema_migrations", [], |r| r.get(0))
}

// ---------------------------------------------------------------------------- chaos hook

/// Test hook for the crash test: microseconds to pause between the writes of one save
/// (so a kill lands inside the transaction more often). Zero in normal use.
pub static CHAOS_PAUSE_US: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub(crate) fn chaos_pause() {
    let us = CHAOS_PAUSE_US.load(std::sync::atomic::Ordering::Relaxed);
    if us > 0 {
        std::thread::sleep(std::time::Duration::from_micros(us));
    }
}

// ---------------------------------------------------------------------------- store

/// How long the `-wal` gets, in pages.
const FOLD_PAGES: i64 = 1_000;

/// Test hook for the crash tests: less than `FOLD_PAGES`, so that a short run folds often.
pub static CHAOS_FOLD_PAGES: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(FOLD_PAGES);

fn fold_pages() -> i64 {
    CHAOS_FOLD_PAGES.load(std::sync::atomic::Ordering::Relaxed)
}

/// Backups of this process that are reading the data file now.
pub(crate) static LONG_READS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

pub(crate) fn last_bill_problem(why: &str) -> String {
    format!("the last bill number could not be written beside the data: {why}")
}

/// One step of the counter in page 1.
fn count(c: &Connection) -> rusqlite::Result<()> {
    let now: i64 = c.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    c.pragma_update(None, "user_version", now.max(0) + 1)
}

/// The same as a write of its own. `locked` runs once no other connection can write.
fn count_on(c: &mut Connection, locked: impl FnOnce(&Connection) -> rusqlite::Result<()>) -> rusqlite::Result<()> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    locked(&tx)?;
    count(&tx)?;
    tx.commit()
}

/// Folds the whole `-wal` into the database, or none of it. SQLite by itself folds in what no
/// reader needs any more, a part. But it asks the busy handler before it writes the first
/// page, and looks at the interrupt flag before every page, also the first: so the handler
/// interrupts. Ok(false) = someone reads or writes, nothing was folded in.
fn fold_all(c: &mut Connection, bills_first: bool) -> rusqlite::Result<bool> {
    thread_local!(static STOP: std::cell::RefCell<Option<rusqlite::InterruptHandle>> = const { std::cell::RefCell::new(None) });
    STOP.with_borrow_mut(|s| *s = Some(c.get_interrupt_handle()));
    c.busy_handler(Some(|_| {
        STOP.with_borrow(|s| s.iter().for_each(|h| h.interrupt()));
        false
    }))?;
    let r = c.query_row("PRAGMA wal_checkpoint(FULL)", [], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?)));
    STOP.with_borrow_mut(|s| *s = None);
    crate::turn::wait_like(c, bills_first)?;
    match r {
        Ok((busy, long, done)) => Ok(busy == 0 && long == done),
        Err(e) if e.sqlite_error_code() == Some(rusqlite::ErrorCode::OperationInterrupted) => Ok(false),
        Err(e) => Err(e),
    }
}

/// A stop between two steps of `new_generation`, for the crash test and the unit tests.
fn between_steps(_n: u8) {
    chaos_pause();
    #[cfg(test)]
    BETWEEN.with_borrow_mut(|f| f.iter_mut().for_each(|f| f(_n)));
}

#[cfg(test)]
thread_local!(pub(crate) static BETWEEN: std::cell::RefCell<Option<Box<dyn FnMut(u8)>>> = const { std::cell::RefCell::new(None) });

// Only in tests: this part of a save is over. "bill" = it is in the database, "number" = its number is in the file beside it.
#[cfg(test)]
thread_local!(pub(crate) static PART: std::cell::RefCell<Option<Box<dyn FnMut(&'static str)>>> = const { std::cell::RefCell::new(None) });

#[cfg(test)]
fn part_over(what: &'static str) {
    PART.with_borrow_mut(|f| f.iter_mut().for_each(|f| f(what)));
}

pub struct SqlStore {
    /// Reads only, to hold the `-wal` in place while it is folded in (`new_generation`). In
    /// every connection of the till itself, so that each folds in what it writes. Before `conn`: SQLite's last fold is for the one that
    /// is closed last, and this one cannot write.
    pub(crate) helper: Option<Connection>,
    conn: Connection,
    /// How long the `-wal` must be before the next try to fold it in.
    fold_at: i64,
    /// The server link's connection: lets the cashier's write first (`turn`).
    bills_first: bool,
    /// Product -> the unit it is on the bill in progress in; None: in two. (`Line` has no place for it.)
    on_bill: HashMap<u32, Option<Unit>>,
    cashiers: Vec<(Cashier, String)>,
    /// See [`TillStore::set_biller`].
    biller: Option<u32>,
    figures: Kept<(i64, usize)>,
    takings: Kept<ShiftTakings>,
    waits: Kept<Waiting>,
    /// The numbers kept outside the database. None in memory, or when it cannot be used.
    pub(crate) last_bill: Option<crate::lastbill::LastBill>,
    /// Why `last_bill` cannot be used.
    pub(crate) no_last_bill: Option<String>,
    /// See [`TillStore::take_problem`].
    pub(crate) problem: Option<String>,
    /// After `conn`: the file counts as open until that is closed.
    pub(crate) open_here: Option<crate::secure::OpenHere>,
}

/// The in-memory store used by unit tests and `--shots`: the real SQL code on an
/// in-memory database seeded with the sample catalogue. Forgets everything on close.
pub struct MemoryStore;

impl MemoryStore {
    pub fn sample() -> SqlStore {
        let mut c = Connection::open_in_memory().expect("in-memory database");
        prepare(&mut c).expect("schema");
        let mut s = SqlStore::from_connection(c);
        // "installed" at 08:00 on the sample day, so the sample screens show no banner
        s.seed_if_empty(Stamp::civil(2026, 12, 12, 8, 0, 330).unix).expect("seed");
        s.set_setting("last_close_cash", "584000").expect("setting");
        s
    }
}

fn cashier_of(p: &Staff) -> Cashier {
    Cashier { id: p.id, name: p.name.clone(), role: if p.rights.owner() { Role::Owner } else { Role::Cashier } }
}

fn new_id() -> String {
    uuid::Uuid::now_v7().to_string()
}

/// Setting: see `TillStore::gst_waits`.
pub const GST_WAITS: &str = "gst_waits";

/// "1": the server settles the roundings of a bill with the return that brings back the last of it
/// (20270295). It is seen by the column `sales.gst_mode`, which came with that. Not the setting of the
/// shop's copy for that column (`server_has`): a "no" there also means "not asked for a day", and a "yes"
/// has all bills read again.
pub const SERVER_CLOSES: &str = "server_closes_returns";

/// JSON string literal (payloads are built by hand; no serde in the till).
fn js(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for ch in s.chars() {
        match ch {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

fn opt_u32(v: Option<i64>) -> Option<u32> {
    v.map(|x| x as u32)
}

impl SqlStore {
    /// Wraps an open, prepared connection.
    pub fn from_connection(mut conn: Connection) -> SqlStore {
        // cannot fail: it only registers two functions
        let _ = crate::turn::set(&mut conn, false);
        SqlStore { helper: None, conn, fold_at: fold_pages(), bills_first: false, on_bill: HashMap::new(), cashiers: sample::cashiers(), biller: None, figures: Kept::default(), takings: Kept::default(), waits: Kept::default(), last_bill: None, no_last_bill: None, problem: None, open_here: None }
    }

    pub fn conn(&self) -> &Connection {
        &self.conn
    }

    /// For the server link's connection: from now on every write of this one waits until the
    /// cashier's is done, if the cashier's is waiting (`turn`).
    pub fn let_bills_go_first(&mut self) -> Result<(), StoreError> {
        self.bills_first = true;
        crate::turn::set(&mut self.conn, true).map_err(db_err)
    }

    /// For the sync thread's own transactions (pull pages, link).
    pub fn conn_mut(&mut self) -> &mut Connection {
        self.fold_in_when_long();
        &mut self.conn
    }

    /// Folds the `-wal` into the database so that `secure::wal_problem` can tell which file
    /// belongs to which `-wal`. The counter in page 1 only goes up, by one each time:
    /// 1. count, then fold everything in. A kill here leaves a file with some pages new and
    ///    some old, and this count (SQLite writes page 1 first) or an earlier one.
    /// 2. count again, then fold in that one page. Only a whole file ever says this count.
    /// 3. count again. This is the first write to the new `-wal`.
    ///
    /// No other connection may begin the new `-wal`: `helper` reads until step 3 has the
    /// write lock, and SQLite keeps a `-wal` that someone reads. A fold is all or nothing
    /// (`fold_all`). A new try after any stop counts on, so no count is ever used twice.
    ///
    /// `helper` also keeps a write that comes after it began to read out of a fold. But if
    /// another connection wrote between the two folds, before `helper` read again, step 2 has
    /// folded in more than its one page, and a copy of `till.db` taken during it can be half new with this count. Then
    /// step 3 does not begin a new `-wal`, which would take that copy for whole; the next try
    /// counts past it. This is looked at under the write lock, so no write can slip through.
    ///
    /// `helper` lets go only when the `-wal` holds a count that is not folded in yet: SQLite
    /// begins a new one only when all of the old one is. After an error that is not sure, so
    /// it reads on until the next try has counted.
    ///
    /// Ok(false) = not now: someone is reading or writing. Never waits, loses nothing.
    pub(crate) fn new_generation(&mut self) -> rusqlite::Result<bool> {
        let Some(helper) = &self.helper else { return Ok(false) };
        // changes when another connection has written
        let others = |c: &Connection| c.query_row("PRAGMA data_version", [], |r| r.get::<_, i64>(0));
        let read = || helper.execute_batch("BEGIN; SELECT COUNT(*) FROM sqlite_master;");
        let stop = || if helper.is_autocommit() { Ok(()) } else { helper.execute_batch("COMMIT") };
        let (c, bills_first) = (&mut self.conn, self.bills_first);
        let done = (|| {
            count_on(c, |_| Ok(()))?;
            stop()?;
            read()?;
            let before = others(c)?;
            between_steps(1);
            if !fold_all(c, bills_first)? {
                return Ok(false);
            }
            between_steps(2);
            count_on(c, |_| Ok(()))?;
            stop()?;
            read()?;
            between_steps(3);
            if !fold_all(c, bills_first)? {
                return Ok(false);
            }
            between_steps(4);
            let mut alone = false;
            count_on(c, |tx| {
                alone = others(tx)? == before;
                if alone { stop() } else { Ok(()) }
            })?;
            Ok(alone)
        })();
        if done.is_ok() {
            stop()?;
        }
        done
    }

    /// See `helper`.
    pub(crate) fn fold_helper(db: &std::path::Path, key: &str) -> rusqlite::Result<Connection> {
        let c = Connection::open_with_flags(db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        crate::secure::apply_key(&c, key)?;
        c.busy_timeout(std::time::Duration::from_secs(5))?;
        Ok(c)
    }

    /// As often as SQLite would do it by itself: from 1,000 pages on. After a save, and after
    /// each step of the server link.
    pub fn fold_in_when_long(&mut self) {
        // a backup of this till reads for a while: the first save after it does the work
        if self.helper.is_none() || LONG_READS.load(std::sync::atomic::Ordering::Relaxed) > 0 {
            return;
        }
        let pages = |c: &Connection| c.query_row("PRAGMA wal_checkpoint(NOOP)", [], |r| r.get::<_, i64>(1)).unwrap_or(0);
        // The link writes much at a time: half the folds, and the -wal of a big download gets no
        // longer by it (its last step, the stock of all products, is longer than this).
        let from = fold_pages() * if self.bills_first { 2 } else { 1 };
        if pages(&self.conn) >= self.fold_at.max(from) {
            // a failure loses nothing: the -wal stays
            let _ = self.new_generation();
            // Still long if someone reads (a backup by another process): not at every save.
            self.fold_at = from.max(pages(&self.conn) + from / 5);
        }
    }

    /// The step that confirms a bill or return: its number goes on the disk outside the
    /// database too. The bill is saved by now, so a failure is told, not returned: "not
    /// saved" would make the cashier bill it twice.
    fn number_issued(&mut self, series: &str, fy: &str, n: i64) {
        #[cfg(test)]
        part_over("bill");
        chaos_pause();
        if let Some(e) = self.last_bill.as_mut().map_or_else(|| self.no_last_bill.clone(), |l| l.add(series, fy, n).err().map(|e| e.to_string())) {
            self.problem = Some(last_bill_problem(&e));
        }
        #[cfg(test)]
        part_over("number");
        self.fold_in_when_long();
    }

    /// First run: the sample catalogue, customers and default settings, in one step.
    /// (Real products and customers come from the server's "what changed" sync later.)
    pub fn seed_if_empty(&mut self, now_unix: i64) -> Result<bool, StoreError> {
        let seeded: bool = self.conn.query_row("SELECT EXISTS(SELECT 1 FROM settings WHERE key='seeded')", [], |r| r.get(0)).map_err(db_err)?;
        if seeded {
            return Ok(false);
        }
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        {
            let mut ins = tx
                .prepare("INSERT INTO products (id, name, code, barcode, rate, tax_bp, stock_milli, cost, loose, unit) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)")
                .map_err(db_err)?;
            for p in sample::products() {
                ins.execute(params![p.id, p.name, p.code, p.barcode, p.rate, p.tax_bp, p.stock, p.cost, p.loose, p.unit.map_or("", |_| "KG")]).map_err(db_err)?;
            }
            let mut ins = tx.prepare("INSERT INTO customers (id, uid, name, phone_last4, gstin, owes) VALUES (?1,?2,?3,?4,?5,?6)").map_err(db_err)?;
            for c in sample::customers() {
                ins.execute(params![c.id, new_id(), c.name, c.phone_last4, c.gstin, c.owes]).map_err(db_err)?;
            }
            for (k, v) in [
                ("shop_name", "Demo Kirana Store".to_string()),
                ("till_no", "1".into()),
                ("plan_offline_days", "30".into()),
                ("install_unix", now_unix.to_string()),
                ("clock_high_water_unix", now_unix.to_string()),
                ("seeded", "sample".into()),
            ] {
                tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![k, v]).map_err(db_err)?;
            }
        }
        tx.commit().map_err(db_err)?;
        Ok(true)
    }

    /// Is this return one that this PC took?
    pub fn own_return(&self, return_id: &str) -> bool {
        self.conn.query_row("SELECT 1 FROM returns WHERE id = ?1", [return_id], |_| Ok(())).is_ok()
    }

    pub fn setting(&self, key: &str) -> Option<String> {
        self.conn.query_row("SELECT value FROM settings WHERE key = ?1", [key], |r| r.get(0)).optional().ok().flatten()
    }

    /// Are the server's lines of this bill, in its order, other ones than those this PC sent? None: not
    /// known. No lines: the server does not have the bill, or does not say; and a product without the server's id.
    pub fn other_lines(&self, bill_id: &str, server: &[ServerLine]) -> Option<bool> {
        let read = || -> rusqlite::Result<Vec<ServerLine>> {
            let mut st = self.conn.prepare_cached("SELECT COALESCE(l.product_sid, p.server_id), l.qty_milli, l.rate FROM bill_lines l LEFT JOIN products p ON p.id = l.product_id WHERE l.bill_id = ?1 ORDER BY l.line_no")?;
            let rows = st.query_map([bill_id], |r| Ok((r.get(0)?, r.get::<_, i64>(1)? * 1_000, r.get::<_, i64>(2)? * 10_000)))?;
            rows.collect()
        };
        let own = read().ok().filter(|own| !own.is_empty() && !server.is_empty())?;
        Some(own != server)
    }

    /// Has the server another total or discount (millionths of a rupee) for this bill than this PC? A return
    /// changes neither there. A bill that this PC does not have: not known.
    pub fn other_money(&self, bill_id: &str, total: i64, discount: i64) -> bool {
        let own = self.conn.query_row("SELECT total, discount FROM bills WHERE id = ?1", [bill_id], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)));
        own.is_ok_and(|(t, d)| (t * 10_000, d * 10_000) != (total, discount))
    }

    /// The name of a customer of this PC, by the id that the server knows them by.
    pub fn name_of(&self, uid: &str) -> Option<String> {
        self.conn.query_row("SELECT name FROM customers WHERE uid = ?1", [uid], |r| r.get(0)).ok()
    }

    /// The customer that the server has on this bill (None: nobody), against the one of this PC. The first is
    /// `Elsewhere::named`, the second `Elsewhere::other_customer`. A bill that this PC does not have: neither.
    pub fn customer_there(&self, bill_id: &str, there: Option<&str>) -> (bool, bool) {
        let own = self.conn.query_row("SELECT b.customer_id IS NULL, c.uid FROM bills b LEFT JOIN customers c ON c.id = b.customer_id WHERE b.id = ?1", [bill_id], |r| {
            Ok((r.get::<_, bool>(0)?, r.get::<_, Option<String>>(1)?))
        });
        match own {
            Ok((true, _)) => (there.is_some(), false),
            Ok((false, Some(uid))) => (false, !there.is_some_and(|t| t.eq_ignore_ascii_case(&uid))),
            _ => (false, false),
        }
    }

    pub fn set_setting(&mut self, key: &str, value: &str) -> Result<(), StoreError> {
        self.conn.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![key, value]).map_err(db_err)?;
        Ok(())
    }

    /// A contact: the server has just said what time it is, and this PC's clock said `pc`.
    /// The contact is kept in the server's time, never in this PC's.
    ///
    /// No bill was made after that, so a "latest bill time" from a clock that ran ahead ends
    /// here. It is only ever lowered, and never below the server's time: a clock that is behind
    /// that still stops new bills.
    pub fn server_time_is(&mut self, unix: i64, pc: i64) -> Result<(), StoreError> {
        let tx = self.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate).map_err(db_err)?;
        note_contact(&tx, unix, pc).map_err(db_err)?;
        tx.commit().map_err(db_err)
    }

    /// This PC's clock says `pc`, and the server cannot be reached. If the clock was ahead at the
    /// contact and is now behind that time, or behind the last bill, somebody has put it right,
    /// whatever was decided before. Later on nobody could tell. (Five minutes: a clock that sets
    /// itself a little is not put right.)
    pub fn clock_says(&mut self, pc: i64) -> Result<(), StoreError> {
        let offset = self.setting_i64("server_offset_secs").unwrap_or(0);
        let Some(contact) = self.setting_i64("last_sync_unix").filter(|_| offset < 0) else { return Ok(()) };
        let before = (contact - offset).max(self.setting_i64("clock_high_water_unix").unwrap_or(0));
        if pc < before - 300 && self.setting_i64("clock_put_right") != Some(1) {
            self.set_setting("clock_put_right", "1")?;
        }
        Ok(())
    }

    fn setting_i64(&self, key: &str) -> Option<i64> {
        self.setting(key).and_then(|v| v.parse().ok())
    }

    fn till_no(&self) -> i64 {
        self.setting_i64("till_no").unwrap_or(1)
    }

    fn product_from_row(r: &rusqlite::Row) -> rusqlite::Result<Product> {
        Ok(Product {
            id: r.get::<_, i64>(0)? as u32,
            name: r.get(1)?,
            code: r.get(2)?,
            barcode: r.get::<_, Option<String>>(3)?.unwrap_or_default(),
            rate: r.get(4)?,
            tax_bp: r.get::<_, i64>(5)? as u32,
            stock: r.get(6)?,
            cost: r.get(7)?,
            loose: r.get(8)?,
            unit: Unit::of(&r.get::<_, String>(9)?),
        })
    }

    const PRODUCT_COLS: &'static str = "p.id, p.name, p.code, p.barcode, p.rate, p.tax_bp, p.stock_milli, p.cost, p.loose, p.unit";

    /// `first`: what the rows are ordered by before anything else.
    fn search(&self, q: &str, limit: usize, first: &str) -> (Vec<Product>, usize) {
        let words: Vec<&str> = q.split_whitespace().collect();
        if words.is_empty() {
            return (vec![], 0);
        }
        let quote = |w: &str| format!("\"{}\"", w.replace('"', "\"\""));
        // 1. every word starts a word of the name or code (Indic-safe tokenizer)
        let prefix = words.iter().map(|w| format!("{}*", quote(w))).collect::<Vec<_>>().join(" ");
        let total: i64 = self.conn.query_row("SELECT COUNT(*) FROM products_fts JOIN products p ON p.id = products_fts.rowid WHERE products_fts MATCH ?1 AND p.deleted = 0", [&prefix], |r| r.get(0)).unwrap_or(0);
        if total > 0 {
            let rows = self.products_by(&format!("JOIN products_fts f ON f.rowid = p.id WHERE products_fts MATCH ?1 AND p.deleted = 0 ORDER BY {first}f.rank, p.id LIMIT ?2"), &[&prefix, &(limit as i64)]);
            return (rows, total as usize);
        }
        let needle = q.trim();
        // 2. anywhere in the name (trigram index, 3+ code points)
        if needle.chars().count() >= 3 {
            let total: i64 = self.conn.query_row("SELECT COUNT(*) FROM products_tri JOIN products p ON p.id = products_tri.rowid WHERE products_tri MATCH ?1 AND p.deleted = 0", [quote(needle)], |r| r.get(0)).unwrap_or(0);
            if total > 0 {
                let rows = self.products_by(&format!("JOIN products_tri t ON t.rowid = p.id WHERE products_tri MATCH ?1 AND p.deleted = 0 ORDER BY {first}p.id LIMIT ?2"), &[&quote(needle), &(limit as i64)]);
                return (rows, total as usize);
            }
        }
        // 3. short text: a scan of names, codes and the start of barcodes
        let esc = needle.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
        let any = format!("%{esc}%");
        let start = format!("{esc}%");
        let total: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM products WHERE deleted = 0 AND (name LIKE ?1 ESCAPE '\\' OR code LIKE ?1 ESCAPE '\\' OR barcode LIKE ?2 ESCAPE '\\')", params![any, start], |r| r.get(0))
            .unwrap_or(0);
        let rows = self.products_by(&format!("WHERE p.deleted = 0 AND (p.name LIKE ?1 ESCAPE '\\' OR p.code LIKE ?1 ESCAPE '\\' OR p.barcode LIKE ?2 ESCAPE '\\') ORDER BY {first}p.id LIMIT ?3"), &[&any, &start, &(limit as i64)]);
        (rows, total as usize)
    }

    fn products_by(&self, sql_tail: &str, args: &[&dyn rusqlite::ToSql]) -> Vec<Product> {
        let sql = format!("SELECT {} FROM products p {sql_tail}", Self::PRODUCT_COLS);
        let Ok(mut st) = self.conn.prepare_cached(&sql) else { return vec![] };
        st.query_map(args, Self::product_from_row).map(|it| it.filter_map(Result::ok).collect()).unwrap_or_default()
    }

    fn open_shift_id(&self) -> Option<String> {
        self.conn.query_row("SELECT id FROM shifts WHERE closed_unix IS NULL", [], |r| r.get(0)).optional().ok().flatten()
    }

    fn read_lines(&self, table: &str, key_col: &str, key: &dyn rusqlite::ToSql) -> Vec<Line> {
        let sql = format!("SELECT product_id, name, code, qty_milli, loose, rate, tax_bp, cost FROM {table} WHERE {key_col} = ?1 ORDER BY line_no");
        let Ok(mut st) = self.conn.prepare_cached(&sql) else { return vec![] };
        st.query_map([key], |r| {
            Ok(Line {
                product_id: r.get::<_, i64>(0)? as u32,
                name: r.get(1)?,
                code: r.get(2)?,
                qty: r.get(3)?,
                loose: r.get(4)?,
                rate: r.get(5)?,
                tax_bp: r.get::<_, i64>(6)? as u32,
                cost: r.get(7)?,
            })
        })
        .map(|it| it.filter_map(Result::ok).collect())
        .unwrap_or_default()
    }

    fn bills_where(&self, tail: &str, args: &[&dyn rusqlite::ToSql]) -> Vec<SavedBill> {
        let sql = format!(
            "SELECT b.id, b.number, b.at_unix, b.offset_min, b.customer_id, b.discount, b.change_given, b.status,
                    COALESCE((SELECT state FROM outbox o WHERE o.op_id = b.id), 'waiting'), b.tax_mode,
                    b.gross, b.total, b.taxable, b.tax
             FROM bills b {tail}"
        );
        let Ok(mut st) = self.conn.prepare_cached(&sql) else { return vec![] };
        type Head = (String, String, i64, i64, Option<i64>, i64, i64, String, String, String, [i64; 4]);
        let heads: Vec<Head> = st
            .query_map(args, |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?, r.get(9)?, [r.get(10)?, r.get(11)?, r.get(12)?, r.get(13)?]))
            })
            .map(|it| it.filter_map(Result::ok).collect())
            .unwrap_or_default();
        heads
            .into_iter()
            .map(|(id, number, at, off, cust, discount, change, status, state, mode, [gross, total, taxable, tax])| {
                let bill = Bill { lines: self.read_lines("bill_lines", "bill_id", &id), discount, customer_id: opt_u32(cust), mode: TaxMode::parse(&mode) };
                let payments = self.payments(&id);
                // The figures the bill was SAVED with (what was paid and sent), never
                // worked out again: a saved bill does not move if the maths ever does.
                let mut totals = bill.totals();
                totals.gross = gross;
                totals.total = total;
                totals.taxable = taxable;
                totals.tax = tax;
                totals.tax_halves = crate::money::halves(tax);
                SavedBill {
                    voided: status == "void",
                    send: SendState::parse(&state),
                    id,
                    number,
                    at: Stamp::from_unix(at, off),
                    totals,
                    bill,
                    payments,
                    change,
                }
            })
            .collect()
    }

    fn payments(&self, bill_id: &str) -> Vec<(Method, i64)> {
        let Ok(mut st) = self.conn.prepare_cached("SELECT method, amount FROM bill_payments WHERE bill_id = ?1 ORDER BY n") else { return vec![] };
        st.query_map([bill_id], |r| {
            let m: String = r.get(0)?;
            Ok((method_of(&m), r.get(1)?))
        })
        .map(|it| it.filter_map(Result::ok).collect())
        .unwrap_or_default()
    }

    fn insert_held(tx: &rusqlite::Transaction, kind: &str, at: &Stamp, bill: &Bill, units: &HashMap<u32, Option<Unit>>) -> rusqlite::Result<i64> {
        tx.execute(
            "INSERT INTO held (kind, held_unix, offset_min, customer_id, discount, line_count, tax_mode) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![kind, at.unix, offset_of(at), bill.customer_id, bill.discount, bill.lines.len() as i64, bill.mode.code()],
        )?;
        let id = tx.last_insert_rowid();
        let mut st = tx.prepare_cached("INSERT INTO held_lines (held_id, line_no, product_id, name, code, qty_milli, loose, rate, tax_bp, cost, unit) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)")?;
        for (i, l) in bill.lines.iter().enumerate() {
            chaos_pause();
            st.execute(params![id, i as i64, l.product_id, l.name, l.code, l.qty, l.loose, l.rate, l.tax_bp, l.cost, unit_word(units, l.product_id)])?;
        }
        Ok(id)
    }

    fn read_held(&self, kind: &str) -> Vec<HeldBill> {
        let Ok(mut st) = self.conn.prepare_cached("SELECT id, held_unix, offset_min, customer_id, discount, tax_mode FROM held WHERE kind = ?1 ORDER BY id") else { return vec![] };
        let heads: Vec<(i64, i64, i64, Option<i64>, i64, String)> =
            st.query_map([kind], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?))).map(|it| it.filter_map(Result::ok).collect()).unwrap_or_default();
        heads
            .into_iter()
            .map(|(id, at, off, cust, discount, mode)| HeldBill {
                id: id as u64,
                held_at: Stamp::from_unix(at, off),
                bill: Bill { lines: self.read_lines("held_lines", "held_id", &id), discount, customer_id: opt_u32(cust), mode: TaxMode::parse(&mode) },
            })
            .collect()
    }

    /// `on_bill`, as it was written with a held bill or the one in progress.
    fn held_units(&self, id: i64) -> HashMap<u32, Option<Unit>> {
        let Ok(mut st) = self.conn.prepare_cached("SELECT product_id, unit FROM held_lines WHERE held_id = ?1 AND unit <> ''") else { return HashMap::new() };
        st.query_map([id], |r| Ok((r.get::<_, i64>(0)? as u32, Unit::of(&r.get::<_, String>(1)?)))).map(|it| it.filter_map(Result::ok).collect()).unwrap_or_default()
    }

    fn returns_where(&self, tail: &str, args: &[&dyn rusqlite::ToSql]) -> Vec<SavedReturn> {
        let sql = format!("SELECT r.id, r.number, r.bill_id, b.number, r.at_unix, r.offset_min, r.amount, r.method FROM returns r JOIN bills b ON b.id = r.bill_id {tail}");
        let Ok(mut st) = self.conn.prepare_cached(&sql) else { return vec![] };
        st.query_map(args, |r| {
            let m: String = r.get(7)?;
            Ok(SavedReturn {
                id: r.get(0)?,
                number: r.get(1)?,
                bill_id: r.get(2)?,
                bill_number: r.get(3)?,
                at: Stamp::from_unix(r.get(4)?, r.get(5)?),
                amount: r.get(6)?,
                method: method_of(&m),
            })
        })
        .map(|it| it.filter_map(Result::ok).collect())
        .unwrap_or_default()
    }
}

/// The stamp's own UTC offset, recovered from its local fields and its instant.
fn offset_of(s: &Stamp) -> i64 {
    let local = Stamp::civil(s.year, s.month, s.day, s.hour, s.minute, 0).unix;
    // the instant may carry seconds that the local fields do not show
    (local - (s.unix - s.unix.rem_euclid(60))) / 60
}

/// Next number in a series for a financial year (inside the caller's transaction).
fn next_number(tx: &rusqlite::Transaction, series: &str, fy: &str) -> rusqlite::Result<i64> {
    tx.query_row(
        "INSERT INTO series (series, fy, last_n) VALUES (?1, ?2, 1)
         ON CONFLICT (series, fy) DO UPDATE SET last_n = last_n + 1
         RETURNING last_n",
        params![series, fy],
        |r| r.get(0),
    )
}

/// `SqlStore::server_time_is`, inside a write that is already open.
pub fn note_contact(tx: &rusqlite::Transaction, unix: i64, pc: i64) -> rusqlite::Result<()> {
    let mut put = tx.prepare_cached("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)")?;
    put.execute(["last_sync_unix", &unix.to_string()])?;
    put.execute(["server_offset_secs", &(unix - pc).to_string()])?;
    tx.prepare_cached("DELETE FROM settings WHERE key = 'clock_put_right'")?.execute([])?;
    tx.prepare_cached("UPDATE settings SET value = ?1 WHERE key = 'clock_high_water_unix' AND CAST(value AS INTEGER) > ?2")?.execute(params![unix.to_string(), unix])?;
    Ok(())
}

/// At the first bill after a contact: see [`looks_put_right`].
fn decide_put_right(tx: &rusqlite::Transaction, now: i64) -> rusqlite::Result<()> {
    let mut read = tx.prepare_cached("SELECT CAST(value AS INTEGER) FROM settings WHERE key = ?1")?;
    let mut get = |key: &str| read.query_row([key], |r| r.get::<_, i64>(0)).optional();
    if let (None, Some(contact)) = (get("clock_put_right")?, get("last_sync_unix")?) {
        let right = looks_put_right(contact, get("server_offset_secs")?.unwrap_or(0), now);
        tx.execute("INSERT INTO settings (key, value) VALUES ('clock_put_right', ?1)", [i64::from(right).to_string()])?;
    }
    Ok(())
}

fn raise_high_water(tx: &rusqlite::Transaction, unix: i64) -> rusqlite::Result<()> {
    decide_put_right(tx, unix)?;
    tx.execute(
        "INSERT INTO settings (key, value) VALUES ('clock_high_water_unix', ?1)
         ON CONFLICT (key) DO UPDATE SET value = CAST(MAX(CAST(value AS INTEGER), CAST(excluded.value AS INTEGER)) AS TEXT)",
        [unix.to_string()],
    )?;
    Ok(())
}

/// As a line keeps it. '?': the product is on the bill in two units, so nobody can tell this line's.
fn unit_word(units: &HashMap<u32, Option<Unit>>, product_id: u32) -> &'static str {
    units.get(&product_id).map_or("", |u| u.map_or("?", Unit::word))
}

impl TillStore for SqlStore {
    fn take_problem(&mut self) -> Option<String> {
        self.problem.take()
    }
    fn last_bill_remade(&self) -> Option<String> {
        self.setting(crate::secure::REMADE_SETTING)
    }
    fn confirm_last_bill(&mut self) -> Result<(), StoreError> {
        self.conn.execute("DELETE FROM settings WHERE key = ?1", [crate::secure::REMADE_SETTING]).map_err(db_err)?;
        Ok(())
    }
    fn shop_name(&self) -> String {
        self.setting("shop_name").unwrap_or_else(|| "Demo Kirana Store".into())
    }
    fn till_name(&self) -> String {
        format!("Counter {}", self.till_no())
    }
    fn till_code(&self) -> String {
        // The series the server handed this till (till_register), else the local default.
        self.setting("till_prefix").filter(|p| !p.is_empty()).unwrap_or_else(|| format!("C{}", self.till_no()))
    }
    fn cashiers(&self) -> Vec<Cashier> {
        if self.has_shop() {
            return self.people().iter().filter(|p| p.on && p.has_pin && p.may_bill()).map(cashier_of).collect();
        }
        self.cashiers.iter().map(|c| c.0.clone()).collect()
    }
    fn has_shop(&self) -> bool {
        self.setting("link_tenant").is_some_and(|t| !t.is_empty())
    }
    fn people(&self) -> Vec<Staff> {
        staff::people(self).unwrap_or_default()
    }
    fn check_person(&mut self, id: u32, pin: &str, at: Stamp) -> Result<Cashier, StaffFail> {
        if self.has_shop() {
            let who = staff::check(self, id, pin, at)?;
            // a right that was taken away since the PIN was given
            return if who.may_bill() { Ok(cashier_of(&who)) } else { Err(StaffFail::NotAllowed) };
        }
        self.cashiers.iter().find(|(c, p)| c.id == id && p == pin).map(|c| c.0.clone()).ok_or(StaffFail::WrongPin { left: 0 })
    }
    fn check_approval(&mut self, asker: u32, pin: &str, at: Stamp) -> Result<Cashier, StaffFail> {
        if self.has_shop() {
            return staff::approver(self, asker, pin, at).map(|who| cashier_of(&who));
        }
        self.supervisor_for_pin(pin).ok_or(StaffFail::WrongPin { left: 0 })
    }
    fn check_owner(&mut self, id: u32, pin: &str, at: Stamp) -> Result<(), StaffFail> {
        staff::check_owner(self, id, pin, at)
    }
    fn check_any_owner(&mut self, pin: &str, at: Stamp) -> Result<u32, StaffFail> {
        staff::check_any_owner(self, pin, at)
    }
    fn set_pin(&mut self, id: u32, pin: &str, by: By, at: Stamp) -> Result<(), StaffFail> {
        staff::set_pin(self, id, pin, by, at)
    }
    fn clear_pin(&mut self, id: u32, by: By, at: Stamp) -> Result<(), StaffFail> {
        staff::clear_pin(self, id, by, at)
    }
    fn pin_wait(&self) -> i64 {
        staff::wait(self)
    }
    fn set_biller(&mut self, id: Option<u32>) {
        self.biller = id;
    }

    fn product_count(&self) -> usize {
        self.conn.query_row("SELECT COUNT(*) FROM products WHERE deleted = 0", [], |r| r.get::<_, i64>(0)).unwrap_or(0) as usize
    }
    fn product(&self, id: u32) -> Option<Product> {
        self.products_by("WHERE p.id = ?1", &[&id]).pop()
    }
    fn priced(&self, ids: &[u32]) -> (TaxMode, Vec<Option<Product>>) {
        let _one_moment = self.conn.unchecked_transaction();
        (self.tax_mode(), ids.iter().map(|id| self.product(*id)).collect())
    }
    fn search_products(&self, q: &str, limit: usize) -> (Vec<Product>, usize) {
        self.search(q, limit, "")
    }
    fn search_weighed(&self, q: &str, limit: usize) -> (Vec<Product>, usize) {
        self.search(q, limit, "p.loose DESC, ")
    }
    fn search_near(&self, q: &str, limit: usize, loose_first: bool) -> (Vec<Product>, usize) {
        let Some((pieces, query)) = Pieces::of(q).and_then(|p| p.query().map(|q| (p, q))) else { return (vec![], 0) };
        let mut found: Vec<(bool, bool, usize, i64)> = vec![];
        let mut read = || -> rusqlite::Result<()> {
            let mut st = self.conn.prepare_cached("SELECT p.id, p.name, p.loose FROM products_fts JOIN products p ON p.id = products_fts.rowid WHERE products_fts MATCH ?1 AND p.deleted = 0")?;
            let mut rows = st.query([&query])?;
            while let Some(r) = rows.next()? {
                let name = r.get_ref(1)?.as_str()?;
                if let Some(whole_numbers) = pieces.fit(name) {
                    found.push((loose_first && !r.get::<_, bool>(2)?, !whole_numbers, name.chars().count(), r.get(0)?));
                }
            }
            Ok(())
        };
        if read().is_err() {
            return (vec![], 0);
        }
        // a number typed whole before one only begun, then the shortest name: it has the least that was not typed
        found.sort_unstable();
        (found.iter().take(limit).filter_map(|(.., id)| self.product(*id as u32)).collect(), found.len())
    }
    fn find_barcode(&self, barcode: &str) -> Option<Product> {
        self.products_by("WHERE p.barcode = ?1 AND p.deleted = 0 ORDER BY p.id LIMIT 1", &[&barcode]).pop()
    }

    fn customers(&self, q: &str) -> Vec<Customer> {
        let q = q.trim();
        let esc = q.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
        let like = format!("%{esc}%");
        let Ok(mut st) = self.conn.prepare_cached(
            "SELECT id, name, phone_last4, gstin, owes FROM customers
             WHERE deleted = 0 AND (?1 = '' OR name LIKE ?2 ESCAPE '\\' OR phone_last4 LIKE ?2 ESCAPE '\\' OR gstin LIKE ?2 ESCAPE '\\') ORDER BY id",
        ) else {
            return vec![];
        };
        st.query_map(params![q, like], |r| Ok(Customer { id: r.get::<_, i64>(0)? as u32, name: r.get(1)?, phone_last4: r.get(2)?, gstin: r.get(3)?, owes: r.get(4)? }))
            .map(|it| it.filter_map(Result::ok).collect())
            .unwrap_or_default()
    }
    fn customer(&self, id: u32) -> Option<Customer> {
        self.conn
            .query_row("SELECT id, name, phone_last4, gstin, owes FROM customers WHERE id = ?1", [id], |r| {
                Ok(Customer { id: r.get::<_, i64>(0)? as u32, name: r.get(1)?, phone_last4: r.get(2)?, gstin: r.get(3)?, owes: r.get(4)? })
            })
            .optional()
            .ok()
            .flatten()
    }
    fn add_customer(&mut self, name: &str, phone: &str, gstin: &str, at: Stamp) -> Result<Customer, StoreError> {
        let digits: String = phone.chars().filter(|c| c.is_ascii_digit()).collect();
        let last4 = digits[digits.len().saturating_sub(4)..].to_string();
        let name = name.trim().to_string();
        let gstin = gstin.trim().to_uppercase();
        let uid = new_id();
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        tx.execute("INSERT INTO customers (uid, name, phone_last4, gstin, owes) VALUES (?1, ?2, ?3, ?4, 0)", params![uid, name, last4, gstin]).map_err(db_err)?;
        let id = tx.last_insert_rowid() as u32;
        // Created with its own id and queued ahead of any bill that uses it. The full
        // phone number is sent (the server needs it) but never shown on the till.
        let payload = format!("{{\"id\":{},\"name\":{},\"phone\":{},\"gstin\":{}}}", js(&uid), js(&name), js(&digits), js(&gstin));
        tx.execute("INSERT INTO outbox (op_id, kind, ref_id, payload, created_unix) VALUES (?1, 'customer', ?1, ?2, ?3)", params![uid, payload, at.unix]).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        Ok(Customer { id, name, phone_last4: last4, gstin, owes: 0 })
    }

    fn last_close_cash(&self) -> Option<i64> {
        self.conn
            .query_row("SELECT counted_cash FROM shifts WHERE closed_unix IS NOT NULL ORDER BY closed_unix DESC, rowid DESC LIMIT 1", [], |r| r.get(0))
            .optional()
            .ok()
            .flatten()
            .or_else(|| self.setting_i64("last_close_cash"))
    }
    fn open_shift(&mut self, shift: Shift) -> Result<Shift, StoreError> {
        let id = new_id();
        let at = shift.opened_at;
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        tx.execute(
            "INSERT INTO shifts (id, cashier_id, opened_unix, offset_min, opening_cash, count_skipped) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![id, shift.cashier_id, at.unix, offset_of(&at), shift.opening_cash, shift.count_skipped],
        )
        .map_err(db_err)?;
        let payload = format!(
            "{{\"id\":{},\"till\":{},\"cashier_id\":{},\"opened_at\":{},\"opening_cash\":{},\"count_skipped\":{}}}",
            js(&id),
            js(&self_code(&tx)),
            shift.cashier_id,
            at.unix,
            shift.opening_cash,
            shift.count_skipped
        );
        tx.execute("INSERT INTO outbox (op_id, kind, ref_id, payload, created_unix) VALUES (?1, 'shift_open', ?2, ?3, ?4)", params![new_id(), id, payload, at.unix]).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        Ok(Shift { id, ..shift })
    }
    fn shift(&self) -> Option<Shift> {
        self.conn
            .query_row("SELECT id, cashier_id, opened_unix, offset_min, opening_cash, count_skipped FROM shifts WHERE closed_unix IS NULL", [], |r| {
                Ok(Shift {
                    id: r.get(0)?,
                    cashier_id: r.get::<_, i64>(1)? as u32,
                    opened_at: Stamp::from_unix(r.get(2)?, r.get(3)?),
                    opening_cash: r.get(4)?,
                    count_skipped: r.get(5)?,
                })
            })
            .optional()
            .ok()
            .flatten()
    }
    fn shift_bills(&self) -> Vec<SavedBill> {
        match self.open_shift_id() {
            Some(id) => self.bills_where("WHERE b.shift_id = ?1 ORDER BY b.n, b.at_unix", &[&id]),
            None => vec![],
        }
    }
    fn shift_returns(&self) -> Vec<SavedReturn> {
        match self.open_shift_id() {
            Some(id) => self.returns_where("WHERE r.shift_id = ?1 ORDER BY r.at_unix, r.n", &[&id]),
            None => vec![],
        }
    }
    fn shift_figures(&self) -> (i64, usize) {
        self.figures.get(&self.conn, |r| {
            r.one(
                "SELECT COALESCE(SUM(total), 0), COUNT(*) FROM bills WHERE shift_id = (SELECT id FROM shifts WHERE closed_unix IS NULL) AND status = 'saved'",
                &[],
                |r| Ok((r.get(0)?, r.get::<_, i64>(1)? as usize)),
            )
        })
    }
    fn shift_takings(&self) -> ShiftTakings {
        self.takings.get(&self.conn, |r| {
            const OPEN: &str = "(SELECT id FROM shifts WHERE closed_unix IS NULL)";
            let sums = format!("SELECT COUNT(*), COALESCE(SUM(total), 0), COALESCE(SUM(discount), 0) FROM bills WHERE shift_id = {OPEN} AND status = 'saved'");
            let (bills, sales, discounts) = r.one(&sums, &[], |r| Ok((r.get::<_, i64>(0)? as usize, r.get(1)?, r.get(2)?)));
            ShiftTakings {
                bills,
                sales,
                discounts,
                by_method: r.by_method(
                    &format!("SELECT p.method, SUM(p.amount) FROM bills b JOIN bill_payments p ON p.bill_id = b.id WHERE b.shift_id = {OPEN} AND b.status = 'saved' GROUP BY p.method"),
                    &[],
                ),
                returns: r.one(&format!("SELECT COUNT(*) FROM returns WHERE shift_id = {OPEN}"), &[], |r| r.get::<_, i64>(0)) as usize,
                refunds: r.by_method(&format!("SELECT method, SUM(amount) FROM returns WHERE shift_id = {OPEN} GROUP BY method"), &[]),
            }
        })
    }
    fn expected_cash(&self) -> i64 {
        let Some(id) = self.open_shift_id() else { return 0 };
        self.conn
            .query_row(
                "SELECT s.opening_cash
                   + COALESCE((SELECT SUM(p.amount) FROM bill_payments p JOIN bills b ON b.id = p.bill_id
                               WHERE b.shift_id = s.id AND b.status = 'saved' AND p.method = 'cash'), 0)
                   - COALESCE((SELECT SUM(r.amount) FROM returns r WHERE r.shift_id = s.id AND r.method = 'cash'), 0)
                 FROM shifts s WHERE s.id = ?1",
                [&id],
                |r| r.get(0),
            )
            .unwrap_or(0)
    }
    fn close_shift(&mut self, counted_cash: i64, note: &str, at: Stamp) -> Result<(), StoreError> {
        let expected = self.expected_cash();
        let id = self.open_shift_id().ok_or(StoreError::NoShift)?;
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        tx.execute(
            "UPDATE shifts SET closed_unix = ?2, counted_cash = ?3, expected_cash = ?4, note = ?5, closed_by = ?6 WHERE id = ?1 AND closed_unix IS NULL",
            params![id, at.unix, counted_cash, expected, note, self.biller],
        )
        .map_err(db_err)?;
        let payload = format!("{{\"id\":{},\"closed_at\":{},\"counted_cash\":{counted_cash},\"expected_cash\":{expected},\"note\":{}}}", js(&id), at.unix, js(note));
        tx.execute("INSERT INTO outbox (op_id, kind, ref_id, payload, created_unix) VALUES (?1, 'shift_close', ?2, ?3, ?4)", params![new_id(), id, payload, at.unix]).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        Ok(())
    }

    fn peek_bill_number(&self, at: &Stamp) -> String {
        let series = self.till_code();
        let fy = at.fy();
        let last: i64 = self.conn.query_row("SELECT last_n FROM series WHERE series = ?1 AND fy = ?2", params![series, fy], |r| r.get(0)).optional().ok().flatten().unwrap_or(0);
        format!("{series}/{fy}/{}", last + 1)
    }

    fn save_bill(&mut self, at: Stamp, bill: Bill, payments: Vec<(Method, i64)>, change: i64) -> Result<SavedBill, StoreError> {
        if bill.is_empty() {
            return Err(StoreError::Empty);
        }
        let totals = bill.totals();
        if payments.iter().map(|p| p.1).sum::<i64>() != totals.total || payments.iter().any(|p| p.1 < 0) || change < 0 {
            return Err(StoreError::Payments);
        }
        let shift_id = self.open_shift_id().ok_or(StoreError::NoShift)?;
        let shift_cashier: i64 = match self.biller {
            Some(id) => id.into(),
            None => self.conn.query_row("SELECT cashier_id FROM shifts WHERE id = ?1", [&shift_id], |r| r.get(0)).map_err(db_err)?,
        };
        let series = self.till_code();
        let fy = at.fy();
        let id = new_id();
        let shares = bill.discount_shares();
        let off = offset_of(&at);

        // ---- ONE transaction: number, bill, lines, stock, payments, outbox row.
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        // In here, so that the server link cannot change it in between.
        let mode: Option<String> = tx.query_row("SELECT value FROM settings WHERE key = 'tax_mode'", [], |r| r.get(0)).optional().map_err(db_err)?;
        if mode.map(|m| TaxMode::parse(&m)).unwrap_or_default() != bill.mode {
            return Err(StoreError::OtherGstWay);
        }
        let n = next_number(&tx, &series, &fy).map_err(db_err)?;
        let number = format!("{series}/{fy}/{n}");
        tx.execute(
            "INSERT INTO bills (id, number, series, fy, n, shift_id, cashier_id, customer_id, at_unix, offset_min, line_count, pay_count,
                                gross, discount, total, taxable, tax, change_given, tax_mode)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19)",
            params![
                id,
                number,
                series,
                fy,
                n,
                shift_id,
                shift_cashier,
                bill.customer_id,
                at.unix,
                off,
                bill.lines.len() as i64,
                payments.len() as i64,
                totals.gross,
                totals.discount,
                totals.total,
                totals.taxable,
                totals.tax,
                change,
                bill.mode.code()
            ],
        )
        .map_err(db_err)?;
        let mut lines_json = Vec::with_capacity(bill.lines.len());
        for (i, (l, share)) in bill.lines.iter().zip(&shares).enumerate() {
            chaos_pause();
            // This till's own stock figure goes down; it may go below zero (decision 3).
            let after: Option<i64> = tx
                .query_row("UPDATE products SET stock_milli = stock_milli - ?2 WHERE id = ?1 RETURNING stock_milli", params![l.product_id, l.qty], |r| r.get(0))
                .optional()
                .map_err(db_err)?;
            let sid: Option<String> = tx.query_row("SELECT server_id FROM products WHERE id = ?1", [l.product_id], |r| r.get(0)).optional().map_err(db_err)?.flatten();
            tx.execute(
                "INSERT INTO bill_lines (bill_id, line_no, product_id, name, code, qty_milli, loose, rate, tax_bp, cost, amount, disc_share, stock_after_milli, product_sid, unit)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)",
                params![id, i as i64, l.product_id, l.name, l.code, l.qty, l.loose, l.rate, l.tax_bp, l.cost, l.amount(), share, after, sid, unit_word(&self.on_bill, l.product_id)],
            )
            .map_err(db_err)?;
            lines_json.push(format!(
                "{{\"line_no\":{i},\"product_id\":{},\"name\":{},\"qty_milli\":{},\"rate\":{},\"tax_bp\":{},\"amount\":{},\"disc_share\":{share},\"below_zero\":{}}}",
                l.product_id,
                js(&l.name),
                l.qty,
                l.rate,
                l.tax_bp,
                l.amount(),
                after.map(|a| a < 0).unwrap_or(false)
            ));
        }
        let mut pays_json = Vec::new();
        for (i, (m, a)) in payments.iter().enumerate() {
            tx.execute("INSERT INTO bill_payments (bill_id, n, method, amount) VALUES (?1, ?2, ?3, ?4)", params![id, i as i64, m.code(), a]).map_err(db_err)?;
            pays_json.push(format!("{{\"method\":\"{}\",\"amount\":{a}}}", m.code()));
        }
        chaos_pause();
        let cust_uid: Option<String> = match bill.customer_id {
            Some(c) => tx.query_row("SELECT uid FROM customers WHERE id = ?1", [c], |r| r.get(0)).optional().map_err(db_err)?,
            None => None,
        };
        // The lines carry their own price: the server must use these, not its price list.
        let payload = format!(
            "{{\"id\":{},\"number\":{},\"till\":{},\"fy\":{},\"n\":{n},\"shift_id\":{},\"cashier_id\":{shift_cashier},\"customer\":{},\"at\":{},\"discount\":{},\"total\":{},\"change\":{change},\"lines\":[{}],\"payments\":[{}]}}",
            js(&id),
            js(&number),
            js(&series),
            js(&fy),
            js(&shift_id),
            cust_uid.as_deref().map(js).unwrap_or_else(|| "null".into()),
            at.unix,
            totals.discount,
            totals.total,
            lines_json.join(","),
            pays_json.join(",")
        );
        tx.execute("INSERT INTO outbox (op_id, kind, ref_id, payload, created_unix) VALUES (?1, 'sale', ?1, ?2, ?3)", params![id, payload, at.unix]).map_err(db_err)?;
        raise_high_water(&tx, at.unix).map_err(db_err)?;
        tx.execute("DELETE FROM held WHERE kind = 'cart'", []).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        self.number_issued(&series, &fy, n);

        Ok(SavedBill { id, number, at, totals, bill, payments, change, voided: false, send: SendState::Waiting })
    }

    fn hold(&mut self, at: Stamp, bill: Bill) -> Result<u64, StoreError> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        let id = Self::insert_held(&tx, "held", &at, &bill, &self.on_bill).map_err(db_err)?;
        tx.execute("DELETE FROM held WHERE kind = 'cart'", []).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        Ok(id as u64)
    }
    fn held(&self) -> Vec<HeldBill> {
        self.read_held("held")
    }
    fn take_held(&mut self, id: u64) -> Result<Option<HeldBill>, StoreError> {
        let Some(h) = self.read_held("held").into_iter().find(|h| h.id == id) else { return Ok(None) };
        let units = self.held_units(id as i64);
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        tx.execute("DELETE FROM held WHERE kind = 'cart'", []).map_err(db_err)?;
        Self::insert_held(&tx, "cart", &h.held_at, &h.bill, &units).map_err(db_err)?;
        tx.execute("DELETE FROM held WHERE id = ?1 AND kind = 'held'", [id as i64]).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        self.on_bill = units;
        Ok(Some(h))
    }
    fn delete_held(&mut self, id: u64) -> Result<bool, StoreError> {
        let n = self.conn.execute("DELETE FROM held WHERE id = ?1 AND kind = 'held'", [id as i64]).map_err(db_err)?;
        Ok(n > 0)
    }
    fn save_cart(&mut self, at: Stamp, bill: &Bill) -> Result<(), StoreError> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        tx.execute("DELETE FROM held WHERE kind = 'cart'", []).map_err(db_err)?;
        if !bill.is_empty() || bill.customer_id.is_some() {
            Self::insert_held(&tx, "cart", &at, bill, &self.on_bill).map_err(db_err)?;
        }
        tx.commit().map_err(db_err)?;
        Ok(())
    }
    fn load_cart(&mut self) -> Option<Bill> {
        let h = self.read_held("cart").pop()?;
        self.on_bill = self.held_units(h.id as i64);
        Some(h.bill)
    }
    fn note_unit(&mut self, product_id: u32, unit: Option<Unit>, first: bool) {
        if first {
            self.on_bill.remove(&product_id);
            if unit.is_some() {
                self.on_bill.insert(product_id, unit);
            }
        } else if let Some(u) = self.on_bill.get_mut(&product_id).filter(|u| **u != unit) {
            *u = None;
        }
    }
    fn unit_still(&self, product_id: u32, now: Option<Unit>) -> bool {
        self.on_bill.get(&product_id).is_none_or(|u| u.is_some() && *u == now)
    }
    fn sold_units(&self, bill_id: &str) -> Vec<Option<Unit>> {
        let Ok(mut st) = self.conn.prepare_cached("SELECT unit FROM bill_lines WHERE bill_id = ?1 ORDER BY line_no") else { return vec![] };
        st.query_map([bill_id], |r| Ok(Unit::of(&r.get::<_, String>(0)?))).map(|it| it.map(|u| u.unwrap_or(None)).collect()).unwrap_or_default()
    }

    fn waiting(&self) -> Waiting {
        let count = |r: &mut Reading, sql: &str| r.one(sql, &[], |r| r.get::<_, i64>(0)) as usize;
        self.waits.get(&self.conn, |r| Waiting {
            bills: count(r, "SELECT COUNT(*) FROM outbox WHERE kind IN ('sale','return','void') AND state IN ('waiting','unconfirmed')"),
            unconfirmed: count(r, "SELECT COUNT(*) FROM outbox WHERE state = 'unconfirmed'"),
            refused: count(r, "SELECT COUNT(*) FROM outbox WHERE state = 'refused'"),
            problem_number: r.one(
                "SELECT COALESCE(b.number, r.number, o.ref_id) FROM outbox o
                   LEFT JOIN bills b ON b.id = o.ref_id AND o.kind IN ('sale','void')
                   LEFT JOIN returns r ON r.id = o.op_id AND o.kind = 'return'
                  WHERE o.state IN ('refused','unconfirmed') ORDER BY o.state = 'refused' DESC, o.seq LIMIT 1",
                &[],
                |r| r.get(0),
            ),
            problem_code: r.one("SELECT COALESCE(code, '') FROM outbox WHERE state = 'refused' ORDER BY seq LIMIT 1", &[], |r| r.get(0)),
        })
    }
    fn tax_mode(&self) -> TaxMode {
        self.setting("tax_mode").map(|m| TaxMode::parse(&m)).unwrap_or_default()
    }
    fn gst_waits(&self) -> bool {
        self.setting(GST_WAITS).is_some_and(|v| v == "1")
    }
    fn outbox_mark(&self) -> i64 {
        self.conn.query_row("SELECT COALESCE(MAX(seq), 0) FROM outbox", [], |r| r.get(0)).unwrap_or(0)
    }
    fn refused(&self) -> Vec<RefusedItem> {
        let Ok(mut st) = self.conn.prepare_cached(
            "SELECT o.seq, o.kind, COALESCE(b.number, r.number, o.ref_id), COALESCE(o.code, ''), COALESCE(o.last_error, '')
               FROM outbox o
               LEFT JOIN bills b ON b.id = o.ref_id AND o.kind IN ('sale','void')
               LEFT JOIN returns r ON r.id = o.op_id AND o.kind = 'return'
              WHERE o.state = 'refused' ORDER BY o.seq",
        ) else {
            return vec![];
        };
        st.query_map([], |r| Ok(RefusedItem { seq: r.get(0)?, kind: r.get(1)?, number: r.get(2)?, code: r.get(3)?, message: r.get(4)? }))
            .map(|it| it.filter_map(Result::ok).collect())
            .unwrap_or_default()
    }
    fn send_figures(&self, midnight: i64) -> Result<SendFigures, StoreError> {
        sending::figures(&self.conn, midnight).map_err(db_err)
    }
    fn send_list(&self, tab: SendTab, midnight: i64, offset_min: i64, limit: usize) -> Result<Vec<SendRow>, StoreError> {
        sending::list(self, tab, midnight, offset_min, limit).map_err(db_err)
    }
    fn offline_clock(&self) -> OfflineClock {
        let install = self.setting_i64("install_unix").unwrap_or(0);
        OfflineClock {
            install_unix: install,
            last_sync_unix: self.setting_i64("last_sync_unix"),
            server_offset_secs: self.setting_i64("server_offset_secs").unwrap_or(0),
            put_right: self.setting_i64("clock_put_right").map(|v| v != 0),
            plan_days: self.setting_i64("plan_offline_days").unwrap_or(30),
            high_water_unix: self.setting_i64("clock_high_water_unix").unwrap_or(install),
        }
    }

    fn recent_bills(&self, limit: usize) -> Vec<SavedBill> {
        self.bills_where("ORDER BY b.at_unix DESC, b.rowid DESC LIMIT ?1", &[&(limit as i64)])
    }
    fn find_bills(&self, q: &str, limit: usize) -> Vec<SavedBill> {
        let q = q.trim();
        if q.is_empty() {
            return self.recent_bills(limit);
        }
        // compared as text, no pattern characters: what is typed is a number, not a pattern
        self.bills_where(
            "WHERE upper(b.number) = upper(?1) OR substr(b.number, length(b.number) - length(?1)) = '/' || ?1
             ORDER BY b.at_unix DESC, b.rowid DESC LIMIT ?2",
            &[&q, &(limit as i64)],
        )
    }
    fn returned_amount(&self, bill_id: &str) -> i64 {
        self.conn.query_row("SELECT COALESCE(SUM(amount), 0) FROM returns WHERE bill_id = ?1", [bill_id], |r| r.get(0)).unwrap_or(0)
    }
    fn returned_qty(&self, bill_id: &str) -> Vec<i64> {
        let lines: i64 = self.conn.query_row("SELECT line_count FROM bills WHERE id = ?1", [bill_id], |r| r.get(0)).unwrap_or(0);
        let mut v = vec![0i64; lines.max(0) as usize];
        if let Ok(mut st) = self.conn.prepare_cached("SELECT rl.line_no, SUM(rl.qty_milli) FROM return_lines rl JOIN returns r ON r.id = rl.return_id WHERE r.bill_id = ?1 GROUP BY rl.line_no") {
            if let Ok(rows) = st.query_map([bill_id], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))) {
                for (ln, q) in rows.flatten() {
                    if let Some(x) = v.get_mut(ln as usize) {
                        *x = q;
                    }
                }
            }
        }
        v
    }
    fn returned_with(&self, bill_id: &str, others: &[Back]) -> Vec<i64> {
        let mut v = self.returned_qty(bill_id);
        type Row = (i64, Option<String>, i64, i64, i64);
        let read = || -> rusqlite::Result<Vec<Row>> {
            let mut st = self.conn.prepare_cached("SELECT line_no, product_sid, qty_milli, rate, tax_bp FROM bill_lines WHERE bill_id = ?1 ORDER BY line_no")?;
            let rows = st.query_map([bill_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))?;
            rows.collect()
        };
        let Ok(lines) = read() else { return v };
        // the server's order (`sale_units_back`, `till_return_split`): it adds up the bill's lines of one price and
        // GST rate, in the place of the first of them, and takes the returned ones by price and GST rate
        let mut others: Vec<&Back> = others.iter().collect();
        others.sort_by_key(|b| (b.rate, b.tax_bp));
        // (0 = it fits, how far apart the prices are, first line of that price, line, returned line)
        let mut fits = Vec::new();
        for (i, (_, sid, _, rate, tax)) in lines.iter().enumerate() {
            let first = lines.iter().position(|(_, s, _, r, t)| (s, r, t) == (sid, rate, tax)).unwrap_or(i);
            for (j, b) in others.iter().enumerate().filter(|(_, b)| sid.as_deref() == Some(b.product.as_str())) {
                let off = (b.rate - rate * 10_000).abs();
                if off <= SAME_PRICE && b.tax_bp == *tax {
                    fits.push((0, off, first, i, j));
                }
                fits.push((1, 0, first, i, j));
            }
        }
        fits.sort_unstable();
        let mut rest: Vec<i64> = others.iter().map(|b| b.qty.max(0)).collect();
        for (_, _, _, i, j) in fits {
            if let Some(x) = v.get_mut(lines[i].0 as usize) {
                let here = rest[j].min((lines[i].2 - *x).max(0));
                *x += here;
                rest[j] -= here;
            }
        }
        v
    }
    fn file(&self) -> Option<&SqlStore> {
        Some(self)
    }
    fn void_bill(&mut self, bill_id: &str, by: &Cashier, reason: &str, at: Stamp) -> Result<(), StoreError> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        let head: Option<(String, String)> = tx.query_row("SELECT number, status FROM bills WHERE id = ?1", [bill_id], |r| Ok((r.get(0)?, r.get(1)?))).optional().map_err(db_err)?;
        let Some((number, status)) = head else { return Err(StoreError::NotFound) };
        if status == "void" {
            return Err(StoreError::AlreadyVoided);
        }
        let state: Option<String> = tx.query_row("SELECT state FROM outbox WHERE op_id = ?1", [bill_id], |r| r.get(0)).optional().map_err(db_err)?;
        if state.as_deref() != Some("waiting") {
            return Err(StoreError::NotWaiting);
        }
        let returns: i64 = tx.query_row("SELECT COUNT(*) FROM returns WHERE bill_id = ?1", [bill_id], |r| r.get(0)).map_err(db_err)?;
        if returns > 0 {
            return Err(StoreError::HasReturns);
        }
        tx.execute("UPDATE bills SET status = 'void', void_by = ?2, void_unix = ?3, void_reason = ?4 WHERE id = ?1", params![bill_id, by.id, at.unix, reason]).map_err(db_err)?;
        // Contract (section 7): a bill still waiting on the PC is voided here and sent
        // as the bill followed by the void, so the server's books show both and the
        // number is used (no gap). The sale row stays on the list; the void goes behind it.
        tx.execute("UPDATE products SET stock_milli = stock_milli + (SELECT SUM(l.qty_milli) FROM bill_lines l WHERE l.bill_id = ?1 AND l.product_id = products.id) WHERE id IN (SELECT product_id FROM bill_lines WHERE bill_id = ?1)", [bill_id])
            .map_err(db_err)?;
        let payload = format!("{{\"bill_id\":{},\"number\":{},\"voided_by\":{},\"at\":{},\"reason\":{}}}", js(bill_id), js(&number), by.id, at.unix, js(reason));
        tx.execute("INSERT INTO outbox (op_id, kind, ref_id, payload, created_unix) VALUES (?1, 'void', ?2, ?3, ?4)", params![new_id(), bill_id, payload, at.unix]).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        Ok(())
    }
    fn refund_of(&self, bill: &SavedBill, qty: &[i64], elsewhere: &Elsewhere) -> Vec<i64> {
        let before = self.returned_with(&bill.id, &elsewhere.goods);
        let all = bill.bill.lines.iter().enumerate().all(|(i, l)| before.get(i).copied().unwrap_or(0) + qty.get(i).copied().unwrap_or(0) >= l.qty);
        let closes = all && self.setting(SERVER_CLOSES).is_some_and(|v| v == "1");
        bill.bill.refund(qty, self.returned_amount(&bill.id) + elsewhere.given, closes)
    }
    fn save_return_with(&mut self, at: Stamp, bill_id: &str, qty: &[i64], method: Method, elsewhere: &Elsewhere) -> Result<SavedReturn, StoreError> {
        let shift_id = self.open_shift_id().ok_or(StoreError::NoShift)?;
        let bill = self.bills_where("WHERE b.id = ?1", &[&bill_id]).pop().ok_or(StoreError::NotFound)?;
        if bill.voided || elsewhere.voided {
            return Err(StoreError::AlreadyVoided);
        }
        if let Some(why) = refund_shut(method, bill.bill.customer_id.is_some()) {
            return Err(StoreError::RefundWay(why));
        }
        let before = self.returned_qty(bill_id);
        let sold: Vec<i64> = bill.bill.lines.iter().map(|l| l.qty).collect();
        if let Some((i, left)) = over_limit(&sold, &before, qty) {
            return Err(StoreError::TooMuch(i, left));
        }
        let refunds = self.refund_of(&bill, qty, elsewhere);
        let mut lines = Vec::new();
        for (i, l) in bill.bill.lines.iter().enumerate() {
            let want = qty.get(i).copied().unwrap_or(0);
            if want <= 0 {
                continue;
            }
            lines.push((i, l.product_id, want, refunds[i]));
        }
        if lines.is_empty() {
            return Err(StoreError::NothingToReturn);
        }
        let amount: i64 = lines.iter().map(|x| x.3).sum();
        let code = self.till_code();
        let series = format!("{code}R");
        let fy = at.fy();
        let id = new_id();
        let biller = self.biller;
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        let n = next_number(&tx, &series, &fy).map_err(db_err)?;
        let number = format!("{code}/{fy}/R{n}");
        tx.execute(
            "INSERT INTO returns (id, number, series, fy, n, bill_id, shift_id, at_unix, offset_min, line_count, amount, method, cashier_id) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)",
            params![id, number, series, fy, n, bill_id, shift_id, at.unix, offset_of(&at), lines.len() as i64, amount, method.code(), biller],
        )
        .map_err(db_err)?;
        let mut lj = Vec::new();
        for (ln, pid, q, a) in &lines {
            chaos_pause();
            tx.execute("INSERT INTO return_lines (return_id, line_no, qty_milli, amount) VALUES (?1, ?2, ?3, ?4)", params![id, *ln as i64, q, a]).map_err(db_err)?;
            tx.execute("UPDATE products SET stock_milli = stock_milli + ?2 WHERE id = ?1", params![pid, q]).map_err(db_err)?;
            lj.push(format!("{{\"line_no\":{ln},\"qty_milli\":{q},\"amount\":{a}}}"));
        }
        let payload = format!(
            "{{\"id\":{},\"number\":{},\"bill_id\":{},\"bill_number\":{},\"at\":{},\"amount\":{amount},\"method\":\"{}\",\"lines\":[{}]}}",
            js(&id),
            js(&number),
            js(bill_id),
            js(&bill.number),
            at.unix,
            method.code(),
            lj.join(",")
        );
        // Queued behind its bill (FIFO), so the server always has the bill first.
        tx.execute("INSERT INTO outbox (op_id, kind, ref_id, payload, created_unix) VALUES (?1, 'return', ?2, ?3, ?4)", params![id, bill_id, payload, at.unix]).map_err(db_err)?;
        raise_high_water(&tx, at.unix).map_err(db_err)?;
        tx.commit().map_err(db_err)?;
        self.number_issued(&series, &fy, n);
        Ok(SavedReturn { id, number, bill_id: bill_id.to_string(), bill_number: bill.number, at, amount, method })
    }

    fn shop(&self) -> Shop {
        self.shop_details()
    }
    fn bill_receipt(&self, bill_id: &str) -> Option<Receipt> {
        self.bill_receipt_inner(bill_id)
    }
    fn return_receipt(&self, return_id: &str) -> Option<Receipt> {
        self.return_receipt_inner(return_id)
    }
    fn print_settings(&self) -> crate::printer::Settings {
        crate::printer::Settings::from_rows(|k| self.setting(k))
    }
    fn local_setting(&self, key: &str) -> Option<String> {
        self.setting(key)
    }
    fn save_local_setting(&mut self, key: &str, value: &str) -> Result<(), StoreError> {
        self.set_setting(key, value)
    }
    fn save_print_settings(&mut self, s: &crate::printer::Settings) -> Result<(), StoreError> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(db_err)?;
        for (k, v) in s.to_rows() {
            tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![k, v]).map_err(db_err)?;
        }
        tx.commit().map_err(db_err)
    }
    fn record_no_sale(&mut self, at: Stamp, cashier_id: u32, supervisor_id: u32, reason: &str) -> Result<(), StoreError> {
        let shift = self.open_shift_id();
        self.conn
            .execute(
                "INSERT INTO drawer_opens (at_unix, offset_min, cashier_id, supervisor_id, reason, shift_id) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![at.unix, offset_of(&at), cashier_id, supervisor_id, reason, shift],
            )
            .map_err(db_err)?;
        Ok(())
    }
    fn no_sales(&self, limit: usize) -> Vec<NoSale> {
        let Ok(mut st) = self.conn.prepare_cached("SELECT at_unix, offset_min, cashier_id, supervisor_id, reason, shift_id FROM drawer_opens ORDER BY id DESC LIMIT ?1") else { return vec![] };
        st.query_map([limit as i64], |r| {
            Ok(NoSale { at: Stamp::from_unix(r.get(0)?, r.get(1)?), cashier_id: r.get::<_, i64>(2)? as u32, supervisor_id: r.get::<_, i64>(3)? as u32, reason: r.get(4)?, shift_id: r.get(5)? })
        })
        .map(|it| it.filter_map(Result::ok).collect())
        .unwrap_or_default()
    }
}

impl SqlStore {
    pub(crate) fn cashier_name(&self, id: i64) -> String {
        let sample = self.cashiers.iter().find(|c| c.0.id as i64 == id).map(|c| c.0.name.clone());
        sample.or_else(|| self.conn.query_row("SELECT name FROM staff WHERE id = ?1", [id], |r| r.get(0)).ok()).unwrap_or_default()
    }
    /// A sample cashier's PIN. Of no use once the till is linked to a shop.
    pub fn check_pin(&self, cashier_id: u32, pin: &str) -> bool {
        !self.has_shop() && self.cashiers.iter().any(|(c, p)| c.id == cashier_id && p == pin)
    }
    /// The sample owner, by PIN.
    pub fn supervisor_for_pin(&self, pin: &str) -> Option<Cashier> {
        self.cashiers.iter().find(|(c, p)| !self.has_shop() && c.role == Role::Owner && p == pin).map(|c| c.0.clone())
    }
    /// The customer as the slip names them. What they owe is what the server said last, and only if that was
    /// read after its answer to every bill, void and return of theirs from this till: a paper with a wrong
    /// balance is worse than one with none. One statement, for the link's thread writes in between.
    fn slip_customer(&self, id: Option<i64>) -> Option<SlipCustomer> {
        let known = "from_server AND NOT EXISTS (
              SELECT 1 FROM outbox o JOIN bills b ON b.id = CASE o.kind WHEN 'sale' THEN o.op_id ELSE o.ref_id END
               WHERE o.kind IN ('sale', 'void', 'return') AND b.customer_id = c.id AND o.state <> 'cancelled'
                 AND (o.state <> 'sent' OR COALESCE(o.sent_n, 0) > r.n))";
        self.conn
            .query_row(
                &format!(
                    "SELECT c.name, c.gstin, CASE WHEN r.n IS NOT NULL AND {known} THEN c.owes END
                       FROM customers c, (SELECT (SELECT CAST(NULLIF(value, '') AS INTEGER) FROM settings WHERE key = ?2) AS n) r WHERE c.id = ?1"
                ),
                params![id?, CUSTOMERS_READ],
                |r| Ok(SlipCustomer { name: r.get(0)?, gstin: r.get(1)?, owes: r.get(2)? }),
            )
            .optional()
            .ok()
            .flatten()
    }
}

/// What a part of one is called on the slip: 0.25 of a kilo is 250 g. '' = it has no smaller unit.
fn small_unit(unit: &str) -> &'static str {
    match Unit::of(unit) {
        Some(Unit::Kg) => "g",
        Some(Unit::Litre) => "ml",
        _ => "",
    }
}

pub(crate) fn method_of(code: &str) -> Method {
    match code {
        "upi" => Method::Upi,
        "card" => Method::Card,
        "credit" => Method::Credit,
        _ => Method::Cash,
    }
}

impl SqlStore {
    pub(crate) fn shop_details(&self) -> Shop {
        crate::slip_shop::shop(TillStore::shop_name(self), |k| self.setting(k))
    }

    pub(crate) fn bill_receipt_inner(&self, bill_id: &str) -> Option<Receipt> {
        type Head = (String, i64, i64, i64, Option<i64>, i64, i64, i64, i64, i64, String, String);
        let h: Head = self
            .conn
            .query_row(
                "SELECT number, at_unix, offset_min, cashier_id, customer_id, gross, discount, tax, total, change_given, status, tax_mode FROM bills WHERE id = ?1",
                [bill_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?, r.get(9)?, r.get(10)?, r.get(11)?)),
            )
            .optional()
            .ok()
            .flatten()?;
        let (number, at, off, cashier, cust, gross, discount, tax, total, change, status, mode) = h;
        // the stored line amount, as saved (never qty x rate again)
        let mut st = self.conn.prepare_cached("SELECT name, qty_milli, rate, amount, tax_bp, unit FROM bill_lines WHERE bill_id = ?1 ORDER BY line_no").ok()?;
        let lines: Vec<DocLine> = st
            .query_map([bill_id], |r| Ok(DocLine { name: r.get(0)?, qty: r.get(1)?, rate: r.get(2)?, amount: r.get(3)?, tax_bp: r.get(4)?, small: small_unit(&r.get::<_, String>(5)?) }))
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(Receipt {
            kind: DocKind::Sale,
            number,
            at: Stamp::from_unix(at, off),
            counter: TillStore::till_name(self),
            cashier: self.cashier_name(cashier),
            customer: self.slip_customer(cust),
            mode: TaxMode::parse(&mode),
            lines,
            gross,
            discount,
            tax,
            total,
            payments: self.payments(bill_id),
            change,
            voided: status == "void",
            again: false,
            shop: self.shop_details(),
        })
    }

    pub(crate) fn return_receipt_inner(&self, return_id: &str) -> Option<Receipt> {
        type Head = (String, String, i64, i64, i64, String, String, Option<i64>, String, i64);
        let h: Head = self
            .conn
            .query_row(
                "SELECT r.number, r.bill_id, r.at_unix, r.offset_min, r.amount, r.method, b.number, b.customer_id, b.tax_mode, COALESCE(r.cashier_id, s.cashier_id)
                 FROM returns r JOIN bills b ON b.id = r.bill_id JOIN shifts s ON s.id = r.shift_id WHERE r.id = ?1",
                [return_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?, r.get(9)?)),
            )
            .optional()
            .ok()
            .flatten()?;
        let (number, bill_id, at, off, amount, method, bill_number, cust, mode, cashier) = h;
        let mut st = self
            .conn
            .prepare_cached(
                "SELECT l.name, rl.qty_milli, l.rate, rl.amount, l.tax_bp, l.unit FROM return_lines rl JOIN bill_lines l ON l.bill_id = ?2 AND l.line_no = rl.line_no
                 WHERE rl.return_id = ?1 ORDER BY rl.line_no",
            )
            .ok()?;
        let lines: Vec<DocLine> = st
            .query_map(params![return_id, bill_id], |r| Ok(DocLine { name: r.get(0)?, qty: r.get(1)?, rate: r.get(2)?, amount: r.get(3)?, tax_bp: r.get(4)?, small: small_unit(&r.get::<_, String>(5)?) }))
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(Receipt {
            kind: DocKind::Return { bill_number, method: method_of(&method) },
            number,
            at: Stamp::from_unix(at, off),
            counter: TillStore::till_name(self),
            cashier: self.cashier_name(cashier),
            customer: self.slip_customer(cust),
            mode: TaxMode::parse(&mode),
            lines,
            gross: amount,
            discount: 0,
            tax: 0,
            total: amount,
            payments: vec![],
            change: 0,
            voided: false,
            again: false,
            shop: self.shop_details(),
        })
    }
}

fn self_code(tx: &rusqlite::Transaction) -> String {
    if let Ok(p) = tx.query_row("SELECT value FROM settings WHERE key = 'till_prefix'", [], |r| r.get::<_, String>(0)) {
        if !p.is_empty() {
            return p;
        }
    }
    let n: String = tx.query_row("SELECT value FROM settings WHERE key = 'till_no'", [], |r| r.get(0)).unwrap_or_else(|_| "1".into());
    format!("C{n}")
}

// ---------------------------------------------------------------------------- integrity

/// What the crash test checks after every kill. Returns a list of problems (empty = ok).
pub fn integrity_problems(c: &Connection) -> Vec<String> {
    let mut p = Vec::new();
    let q = |sql: &str| -> i64 { c.query_row(sql, [], |r| r.get(0)).unwrap_or(-1) };
    let ok: String = c.query_row("PRAGMA integrity_check", [], |r| r.get(0)).unwrap_or_else(|e| e.to_string());
    if ok != "ok" {
        p.push(format!("integrity_check: {ok}"));
    }
    let n = q("SELECT COUNT(*) FROM bills b WHERE b.line_count != (SELECT COUNT(*) FROM bill_lines l WHERE l.bill_id = b.id)");
    if n != 0 {
        p.push(format!("{n} bills with missing lines (half-saved)"));
    }
    let n = q("SELECT COUNT(*) FROM bills b WHERE b.pay_count != (SELECT COUNT(*) FROM bill_payments x WHERE x.bill_id = b.id)");
    if n != 0 {
        p.push(format!("{n} bills with missing payments"));
    }
    let n = q("SELECT COUNT(*) FROM bills b WHERE b.total != (SELECT COALESCE(SUM(amount),0) FROM bill_payments x WHERE x.bill_id = b.id)");
    if n != 0 {
        p.push(format!("{n} bills whose payments do not add up"));
    }
    let n = q("SELECT COUNT(*) FROM bills b WHERE (SELECT COUNT(*) FROM outbox o WHERE o.kind = 'sale' AND o.op_id = b.id) != 1");
    if n != 0 {
        p.push(format!("{n} bills without exactly one sale row on the waiting list"));
    }
    let n = q("SELECT COUNT(*) FROM outbox o WHERE o.kind = 'sale' AND NOT EXISTS (SELECT 1 FROM bills b WHERE b.id = o.op_id)");
    if n != 0 {
        p.push(format!("{n} waiting-list sale rows without a bill"));
    }
    let n = q("SELECT COUNT(*) FROM bill_lines l WHERE NOT EXISTS (SELECT 1 FROM bills b WHERE b.id = l.bill_id)");
    if n != 0 {
        p.push(format!("{n} orphan bill lines"));
    }
    // gap-free, unique numbers per series and year, and the series counter matches
    let n = q("SELECT COUNT(*) FROM (SELECT series, fy, COUNT(*) c, MIN(n) lo, MAX(n) hi, COUNT(DISTINCT n) d FROM bills GROUP BY series, fy) WHERE hi - lo + 1 != c OR d != c OR (lo != 1 AND NOT EXISTS (SELECT 1 FROM settings WHERE key = 'link_tenant'))");
    // (a linked till starts after the highest number the server already has)
    if n != 0 {
        p.push(format!("{n} bill series with a gap or a repeat"));
    }
    let n = q("SELECT COUNT(*) FROM series s WHERE s.series NOT LIKE '%R' AND (s.last_n < (SELECT COALESCE(MAX(n),0) FROM bills b WHERE b.series = s.series AND b.fy = s.fy)
                      OR (s.last_n != (SELECT COALESCE(MAX(n),0) FROM bills b WHERE b.series = s.series AND b.fy = s.fy) AND NOT EXISTS (SELECT 1 FROM settings WHERE key = 'link_tenant')))");
    if n != 0 {
        p.push(format!("{n} series counters out of step with the bills"));
    }
    let n = q("SELECT COUNT(*) FROM (SELECT series, fy, COUNT(*) c, MIN(n) lo, MAX(n) hi FROM returns GROUP BY series, fy) WHERE lo != 1 OR hi != c");
    if n != 0 {
        p.push(format!("{n} return series with a gap"));
    }
    // FIFO: within a series, the waiting list order follows the bill numbers
    let n = q("SELECT COUNT(*) FROM (SELECT b.series, b.fy, b.n, o.seq, LAG(o.seq) OVER (PARTITION BY b.series, b.fy ORDER BY b.n) prev FROM bills b JOIN outbox o ON o.op_id = b.id) WHERE prev IS NOT NULL AND prev > seq");
    if n != 0 {
        p.push(format!("{n} bills out of order on the waiting list"));
    }
    let n = q("SELECT COUNT(*) FROM held h WHERE h.line_count != (SELECT COUNT(*) FROM held_lines l WHERE l.held_id = h.id)");
    if n != 0 {
        p.push(format!("{n} held bills with missing lines"));
    }
    let n = q("SELECT COUNT(*) FROM held WHERE kind = 'cart'");
    if n > 1 {
        p.push(format!("{n} bills in progress (should be 0 or 1)"));
    }
    let n = q("SELECT COUNT(*) FROM returns r WHERE r.line_count != (SELECT COUNT(*) FROM return_lines l WHERE l.return_id = r.id)");
    if n != 0 {
        p.push(format!("{n} returns with missing lines"));
    }
    p
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bill::MILLI;

    fn at() -> Stamp {
        Stamp::civil(2026, 12, 12, 9, 2, 330)
    }

    fn line(s: &SqlStore, q: &str, qty: i64) -> Line {
        let p = s.search_products(q, 1).0.into_iter().next().unwrap_or_else(|| panic!("no product for {q}"));
        Line { product_id: p.id, name: p.name, code: p.code, qty, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost }
    }

    fn open(s: &mut SqlStore) {
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(), opening_cash: 100_000, count_skipped: false }).unwrap();
    }

    fn sell(s: &mut SqlStore, when: Stamp, q: &str) -> SavedBill {
        let b = Bill { lines: vec![line(s, q, MILLI)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let t = b.totals().total;
        s.save_bill(when, b, vec![(Method::Cash, t)], 0).unwrap()
    }

    #[test]
    fn sample_has_enough_products_and_indic_names() {
        let s = MemoryStore::sample();
        assert!(s.product_count() >= 200, "{}", s.product_count());
        assert!(s.search_products("വെളിച്ചെണ്ണ", 8).1 >= 1);
        assert!(s.search_products("बासमती", 8).1 >= 1);
        let (rows, total) = s.search_products("sun", 8);
        assert!(total >= 4);
        assert!(rows[0].name.to_lowercase().starts_with("sun"));
        // mid-word (trigram) and code search
        assert!(s.search_products("flower", 8).1 >= 2);
        assert_eq!(s.search_products("DAL-TR1", 8).0[0].code, "DAL-TR1");
        // hostile input cannot break the query
        for q in ["\"", "*", "(", "NEAR(", "%", "a\"b", "--"] {
            let _ = s.search_products(q, 8);
        }
    }

    #[test]
    fn barcodes_are_unique() {
        let s = MemoryStore::sample();
        let n: i64 = s.conn.query_row("SELECT COUNT(DISTINCT barcode) FROM products", [], |r| r.get(0)).unwrap();
        assert_eq!(n as usize, s.product_count());
    }

    #[test]
    fn bill_numbers_follow_the_financial_year() {
        let mut s = MemoryStore::sample();
        assert_eq!(s.peek_bill_number(&at()), "C1/26-27/1");
        let mar = Stamp::civil(2027, 3, 10, 9, 0, 330);
        assert_eq!(s.peek_bill_number(&mar), "C1/26-27/1");
        assert_eq!(s.save_bill(at(), Bill::default(), vec![], 0), Err(StoreError::Empty));
        let b = Bill { lines: vec![line(&s, "sugar 1", MILLI)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        assert_eq!(s.save_bill(at(), b.clone(), vec![(Method::Cash, 4_600)], 0), Err(StoreError::NoShift));
        open(&mut s);
        assert_eq!(s.save_bill(at(), b.clone(), vec![(Method::Cash, 1)], 0), Err(StoreError::Payments));
        assert_eq!(s.save_bill(at(), b, vec![(Method::Cash, 4_600)], 0).unwrap().number, "C1/26-27/1");
    }

    /// 31 March 23:58 is the old year; 00:01 on 1 April starts the new year at 1.
    #[test]
    fn numbering_across_the_year_end() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let late = Stamp::civil(2027, 3, 31, 23, 58, 330);
        let early = Stamp::civil(2027, 4, 1, 0, 1, 330);
        assert_eq!(sell(&mut s, late, "sugar 1").number, "C1/26-27/1");
        assert_eq!(sell(&mut s, late, "sugar 1").number, "C1/26-27/2");
        assert_eq!(s.peek_bill_number(&early), "C1/27-28/1");
        assert_eq!(sell(&mut s, early, "sugar 1").number, "C1/27-28/1");
        assert_eq!(sell(&mut s, early, "sugar 1").number, "C1/27-28/2");
        // a bill dated back in the old year (clock moved back) continues that series
        assert_eq!(s.peek_bill_number(&late), "C1/26-27/3");
        // the till number setting changes the series, numbering starts at 1
        s.set_setting("till_no", "2").unwrap();
        assert_eq!(sell(&mut s, early, "sugar 1").number, "C2/27-28/1");
        assert!(integrity_problems(&s.conn).is_empty(), "{:?}", integrity_problems(&s.conn));
    }

    #[test]
    fn save_writes_one_outbox_row_and_keeps_line_prices() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let mut l = line(&s, "sugar 1", 2 * MILLI);
        l.rate = 4_000; // price agreed at the counter
        let pid = l.product_id;
        let stock0 = s.product(pid).unwrap().stock;
        let b = Bill { lines: vec![l], discount: 0, customer_id: Some(1), mode: TaxMode::Inclusive };
        let saved = s.save_bill(at(), b, vec![(Method::Upi, 8_000)], 0).unwrap();
        assert_eq!(s.waiting().bills, 1);
        let (kind, state): (String, String) = s.conn.query_row("SELECT kind, state FROM outbox WHERE op_id = ?1", [&saved.id], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!((kind.as_str(), state.as_str()), ("sale", "waiting"));
        // the price list changes later: the saved bill keeps its own price
        s.conn.execute("UPDATE products SET rate = 9_999 WHERE id = ?1", [pid]).unwrap();
        let again = s.recent_bills(1).pop().unwrap();
        assert_eq!(again.bill.lines[0].rate, 4_000);
        assert_eq!(again.totals.total, 8_000);
        assert_eq!(s.product(pid).unwrap().stock, stock0 - 2 * MILLI);
        assert!(saved.id.len() == 36 && &saved.id[14..15] == "7", "uuid v7: {}", saved.id);
    }

    #[test]
    fn stock_may_go_below_zero_and_is_flagged() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let l = line(&s, "Sunrise cream biscuit", 3 * MILLI); // sample stock 0
        let b = Bill { lines: vec![l.clone()], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let t = b.totals().total;
        s.save_bill(at(), b, vec![(Method::Cash, t)], 0).unwrap();
        assert_eq!(s.product(l.product_id).unwrap().stock, -3 * MILLI);
        let after: i64 = s.conn.query_row("SELECT stock_after_milli FROM bill_lines", [], |r| r.get(0)).unwrap();
        assert_eq!(after, -3 * MILLI);
        let payload: String = s.conn.query_row("SELECT payload FROM outbox WHERE kind='sale'", [], |r| r.get(0)).unwrap();
        assert!(payload.contains("\"below_zero\":true"));
    }

    #[test]
    fn fractional_quantities_are_stored_in_thousandths() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let l = line(&s, "tomato loose", 500);
        assert!(l.loose);
        assert_eq!(l.amount(), 2_263); // 0.5 x ₹45.25 = 22.625 -> 22.63
        let b = Bill { lines: vec![l], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let saved = s.save_bill(at(), b, vec![(Method::Cash, 2_263)], 0).unwrap();
        let (q, a): (i64, i64) = s.conn.query_row("SELECT qty_milli, amount FROM bill_lines WHERE bill_id = ?1", [&saved.id], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!((q, a), (500, 2_263));
    }

    /// One product on two lines (two prices): both quantities go back into stock.
    #[test]
    fn a_void_puts_back_every_line_of_a_product() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let (one, mut two) = (line(&s, "sugar 1", MILLI), line(&s, "sugar 1", 3 * MILLI));
        two.rate += 100;
        let (id, had) = (one.product_id, s.product(one.product_id).unwrap().stock);
        let b = Bill { lines: vec![one, two], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let t = b.totals().total;
        let saved = s.save_bill(at(), b, vec![(Method::Cash, t)], 0).unwrap();
        assert_eq!(s.product(id).unwrap().stock, had - 4 * MILLI);
        let owner = s.supervisor_for_pin("9999").unwrap();
        s.void_bill(&saved.id, &owner, "wrong", at()).unwrap();
        assert_eq!(s.product(id).unwrap().stock, had);
    }

    #[test]
    fn void_only_while_waiting_and_keeps_the_number() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let a = sell(&mut s, at(), "sugar 1");
        let b = sell(&mut s, at(), "sugar 1");
        let owner = s.supervisor_for_pin("9999").unwrap();
        assert!(s.supervisor_for_pin("1111").is_none(), "a cashier is not a supervisor");
        s.void_bill(&a.id, &owner, "customer changed mind", at()).unwrap();
        assert_eq!(s.void_bill(&a.id, &owner, "again", at()), Err(StoreError::AlreadyVoided));
        // the number is not reused
        assert_eq!(sell(&mut s, at(), "sugar 1").number, "C1/26-27/3");
        // contract: the voided bill is still sent, followed by its void
        let st: String = s.conn.query_row("SELECT state FROM outbox WHERE op_id = ?1", [&a.id], |r| r.get(0)).unwrap();
        assert_eq!(st, "waiting");
        let order: Vec<String> = s.conn.prepare("SELECT kind FROM outbox WHERE ref_id = ?1 ORDER BY seq").unwrap().query_map([&a.id], |r| r.get(0)).unwrap().map(Result::unwrap).collect();
        assert_eq!(order, vec!["sale", "void"]);
        let voids: i64 = s.conn.query_row("SELECT COUNT(*) FROM outbox WHERE kind='void' AND ref_id = ?1 AND payload LIKE '%C1/26-27/1%'", [&a.id], |r| r.get(0)).unwrap();
        assert_eq!(voids, 1);
        // 3 bills, 1 voided: 3 sales + 1 void waiting
        assert_eq!(s.waiting().bills, 4);
        // a bill that has left the waiting list cannot be voided offline
        s.conn.execute("UPDATE outbox SET state = 'unconfirmed' WHERE op_id = ?1", [&b.id]).unwrap();
        assert_eq!(s.void_bill(&b.id, &owner, "x", at()), Err(StoreError::NotWaiting));
        // the voided bill's cash is not expected in the drawer
        assert_eq!(s.expected_cash(), 100_000 + 2 * 4_600);
        assert!(integrity_problems(&s.conn).is_empty(), "{:?}", integrity_problems(&s.conn));
    }

    #[test]
    fn returns_against_a_bill_on_this_pc() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let l1 = line(&s, "sugar 1", 3 * MILLI); // 3 x 46
        let l2 = line(&s, "tea powder 250", MILLI); // 145
        let b = Bill { lines: vec![l1, l2], discount: 1_000, customer_id: None, mode: TaxMode::Inclusive };
        let t = b.totals().total; // 283 - 10 = 273
        let saved = s.save_bill(at(), b, vec![(Method::Cash, t)], 0).unwrap();
        let r1 = s.save_return(at(), &saved.id, &[MILLI, 0], Method::Cash).unwrap();
        assert_eq!(r1.number, "C1/26-27/R1");
        assert_eq!(s.returned_qty(&saved.id), vec![MILLI, 0]);
        assert_eq!(s.save_return(at(), &saved.id, &[3 * MILLI, 0], Method::Cash), Err(StoreError::TooMuch(0, 2 * MILLI)));
        assert_eq!(s.save_return(at(), &saved.id, &[0, 0], Method::Cash), Err(StoreError::NothingToReturn));
        let r2 = s.save_return(at(), &saved.id, &[2 * MILLI, MILLI], Method::Cash).unwrap();
        // everything returned: the refunds add up to exactly what was paid
        assert_eq!(r1.amount + r2.amount, t);
        assert_eq!(s.expected_cash(), 100_000, "all of it went back out of the drawer");
        assert_eq!(s.shift_returns().len(), 2);
        // a bill with a return cannot be voided
        let owner = s.supervisor_for_pin("9999").unwrap();
        assert_eq!(s.void_bill(&saved.id, &owner, "x", at()), Err(StoreError::HasReturns));
        assert!(integrity_problems(&s.conn).is_empty(), "{:?}", integrity_problems(&s.conn));
        // the F9 list's figures: refunded so far, found by its typed number
        assert_eq!(s.returned_amount(&saved.id), t);
        assert_eq!(s.find_bills("1", 50).iter().map(|b| b.id.clone()).collect::<Vec<_>>(), vec![saved.id.clone()]);
        assert!(s.find_bills("11", 50).is_empty(), "the last part must match whole");
    }

    /// 2.00 paid for three: one at a time they would be 0.67 each, 2.01 in all.
    #[test]
    fn a_bill_in_parts_never_gives_back_more_than_was_paid() {
        let mut s = MemoryStore::sample();
        open(&mut s);
        let l = Line { rate: 100, ..line(&s, "sugar 1", 3 * MILLI) };
        let saved = s.save_bill(at(), Bill { lines: vec![l], discount: 100, customer_id: None, mode: TaxMode::Inclusive }, vec![(Method::Cash, 200)], 0).unwrap();
        let back: Vec<i64> = (0..3).map(|_| s.save_return(at(), &saved.id, &[MILLI], Method::Cash).unwrap().amount).collect();
        assert_eq!((back, s.returned_amount(&saved.id), s.expected_cash()), (vec![67, 67, 66], 200, 100_000));
        assert!(integrity_problems(&s.conn).is_empty(), "{:?}", integrity_problems(&s.conn));
    }

    /// One limit rule for the screen and the save: sold less returned before, per line.
    #[test]
    fn return_limit_rule() {
        let sold = [4 * MILLI, MILLI, 750];
        // nothing back yet: anything up to what was sold
        assert_eq!(left_to_return(&sold, &[]), vec![4 * MILLI, MILLI, 750]);
        assert_eq!(over_limit(&sold, &[], &[4 * MILLI, MILLI, 750]), None);
        // a second return on the same bill: 1 of 4 came back before, so 4 is over (3 left)
        let before = [MILLI, 0, 250];
        assert_eq!(over_limit(&sold, &before, &[4 * MILLI, 0, 0]), Some((0, 3 * MILLI)));
        assert_eq!(over_limit(&sold, &before, &[3 * MILLI, MILLI, 500]), None);
        // a loose line: 0.5 left of 0.75, 0.501 is over
        assert_eq!(over_limit(&sold, &before, &[0, 0, 501]), Some((2, 500)));
        // fully returned: nothing left on any line, even one unit is over
        assert_eq!(left_to_return(&sold, &sold), vec![0, 0, 0]);
        assert_eq!(over_limit(&sold, &sold, &[0, MILLI, 0]), Some((1, 0)));
        // blank lines are not returns
        assert_eq!(over_limit(&sold, &sold, &[0, 0, -5]), None);
        // the store refuses by the same rule (second return over the limit)
        let mut s = MemoryStore::sample();
        open(&mut s);
        let b = Bill { lines: vec![line(&s, "sugar 1", 4 * MILLI)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        let total = b.totals().total;
        let saved = s.save_bill(at(), b, vec![(Method::Cash, total)], 0).unwrap();
        s.save_return(at(), &saved.id, &[MILLI], Method::Cash).unwrap();
        assert_eq!(s.save_return(at(), &saved.id, &[4 * MILLI], Method::Cash), Err(StoreError::TooMuch(0, 3 * MILLI)));
        s.save_return(at(), &saved.id, &[3 * MILLI], Method::Cash).unwrap();
        assert_eq!(s.save_return(at(), &saved.id, &[MILLI], Method::Cash), Err(StoreError::TooMuch(0, 0)));
    }

    #[test]
    fn held_bills_and_the_cart_move_in_one_step() {
        let mut s = MemoryStore::sample();
        let b1 = Bill { lines: vec![line(&s, "sugar 1", MILLI)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        s.save_cart(at(), &b1).unwrap();
        assert_eq!(s.load_cart(), Some(b1.clone()));
        let id = s.hold(at(), b1.clone()).unwrap();
        assert_eq!(s.load_cart(), None, "holding empties the bill in progress");
        assert_eq!(s.held().len(), 1);
        let h = s.take_held(id).unwrap().unwrap();
        assert_eq!(h.bill, b1);
        assert!(s.held().is_empty());
        assert_eq!(s.load_cart(), Some(b1), "a recalled bill is the bill in progress");
        assert!(!s.delete_held(id).unwrap());
    }

    #[test]
    fn shifts_persist_and_close_with_expected_cash() {
        let mut s = MemoryStore::sample();
        assert_eq!(s.last_close_cash(), Some(584_000));
        open(&mut s);
        assert!(s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(), opening_cash: 0, count_skipped: true }).is_err(), "one open shift");
        sell(&mut s, at(), "sugar 1");
        assert_eq!(s.expected_cash(), 104_600);
        s.close_shift(104_000, "short 6", at()).unwrap();
        assert_eq!(s.shift(), None);
        assert_eq!(s.last_close_cash(), Some(104_000));
        let (exp, kinds): (i64, i64) = s.conn.query_row("SELECT expected_cash, (SELECT COUNT(*) FROM outbox WHERE kind IN ('shift_open','shift_close')) FROM shifts", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!((exp, kinds), (104_600, 2));
    }

    #[test]
    fn pins() {
        let s = MemoryStore::sample();
        assert!(s.check_pin(1, "1111"));
        assert!(!s.check_pin(1, "2222"));
    }

    #[test]
    fn money_columns_refuse_floats() {
        let s = MemoryStore::sample();
        assert!(s.conn.execute("INSERT INTO products (name, rate, tax_bp) VALUES ('x', 1.5, 0)", []).is_err());
    }

    #[test]
    fn json_strings_are_escaped() {
        assert_eq!(js("a\"b\\c\nd"), "\"a\\\"b\\\\c\\nd\"");
        assert_eq!(js("വെളിച്ചെണ്ണ"), "\"വെളിച്ചെണ്ണ\"");
    }

    #[test]
    fn offset_is_recovered_from_a_stamp() {
        assert_eq!(offset_of(&at()), 330);
        assert_eq!(offset_of(&Stamp::from_unix(1_797_046_345, 330)), 330);
        assert_eq!(offset_of(&Stamp::civil(2026, 1, 1, 0, 0, 240)), 240);
    }

    #[test]
    fn version_10_gives_the_bills_of_that_moment_the_shops_gst_way_and_reads_all_prices_again() {
        for (setting, mode) in [(Some("EXCLUSIVE"), TaxMode::Exclusive), (Some("NONE"), TaxMode::None), (None, TaxMode::Inclusive)] {
            let mut c = Connection::open_in_memory().unwrap();
            prepare_to(&mut c, 9).unwrap();
            if let Some(m) = setting {
                c.execute("INSERT INTO settings (key, value) VALUES ('tax_mode', ?1)", [m]).unwrap();
            }
            c.execute_batch(
                "INSERT INTO products (id, server_id, name, rate, tax_bp) VALUES (7, 'p7', 'Rice', 10000, 1800);
                 INSERT INTO held (kind, held_unix, offset_min, customer_id, discount, line_count) VALUES ('held', 100, 330, NULL, 500, 1), ('cart', 200, 330, NULL, 0, 1);
                 INSERT INTO held_lines (held_id, line_no, product_id, name, code, qty_milli, loose, rate, tax_bp, cost) SELECT id, 0, 7, 'Rice', '', 1000, 0, 10000, 1800, 0 FROM held;
                 INSERT INTO sync_marks (tbl, since) VALUES ('products', 'x'), ('clients', 'x')",
            )
            .unwrap();
            prepare(&mut c).unwrap();
            let mut s = SqlStore::from_connection(c);
            let want = |discount| Bill { lines: vec![Line { product_id: 7, name: "Rice".into(), code: String::new(), qty: MILLI, loose: false, rate: 10_000, tax_bp: 1_800, cost: 0 }], discount, customer_id: None, mode };
            assert_eq!(s.held().into_iter().map(|h| h.bill).collect::<Vec<_>>(), [want(500)], "{setting:?}");
            assert_eq!(s.load_cart(), Some(want(0)));
            let marks: Vec<String> = s.conn().prepare("SELECT tbl FROM sync_marks").unwrap().query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect();
            assert_eq!(marks, ["clients"]);
            // from now on a bill keeps its own, whatever the shop does
            let other = Bill { mode: TaxMode::None, ..want(1) };
            s.hold(at(), other.clone()).unwrap();
            s.save_cart(at(), &other).unwrap();
            s.set_setting("tax_mode", "INCLUSIVE").unwrap();
            assert_eq!((s.load_cart(), s.held().last().map(|h| h.bill.mode)), (Some(other), Some(TaxMode::None)));
        }
    }

    /// A till that has its products already reads them all once more, for their units. Until then it knows none.
    #[test]
    fn version_12_reads_all_products_again_for_their_units() {
        let mut c = Connection::open_in_memory().unwrap();
        prepare_to(&mut c, 11).unwrap();
        c.execute_batch(
            "INSERT INTO products (id, server_id, name, rate, tax_bp, loose) VALUES (7, 'p7', 'Rice', 10000, 0, 1), (8, NULL, 'Onion', 4000, 0, 1), (9, NULL, 'Soap', 4000, 0, 0);
             INSERT INTO sync_marks (tbl, since) VALUES ('products', 'x'), ('clients', 'x')",
        )
        .unwrap();
        prepare(&mut c).unwrap();
        let s = SqlStore::from_connection(c);
        assert_eq!([7, 8, 9].map(|id| s.product(id).map(|p| (p.loose, p.unit)).unwrap()), [(true, None), (true, Some(Unit::Kg)), (false, None)]);
        let marks: Vec<String> = s.conn().prepare("SELECT tbl FROM sync_marks").unwrap().query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect();
        assert_eq!(marks, ["clients"]);
    }

    /// The first version knew no other way than prices with GST in them, so that is what its bills are,
    /// not the way the shop has now. (It could not send: a file with such bills is not linked to a shop.)
    #[test]
    fn a_bill_of_data_version_1_has_the_only_way_there_was() {
        let mut c = Connection::open_in_memory().unwrap();
        prepare_to(&mut c, 1).unwrap();
        c.execute_batch(
            "INSERT INTO settings (key, value) VALUES ('tax_mode', 'NONE');
             INSERT INTO shifts (id, cashier_id, opened_unix, offset_min, opening_cash, count_skipped) VALUES ('s', 1, 100, 330, 0, 0);
             INSERT INTO bills (id, number, series, fy, n, shift_id, cashier_id, at_unix, offset_min, line_count, pay_count, gross, discount, total, taxable, tax, change_given)
               VALUES ('b', 'C1/26-27/1', 'C1', '26-27', 1, 's', 1, 100, 330, 1, 1, 11800, 0, 11800, 10000, 1800, 0)",
        )
        .unwrap();
        prepare(&mut c).unwrap();
        assert_eq!(c.query_row("SELECT tax_mode FROM bills", [], |r| r.get::<_, String>(0)).unwrap(), "INCLUSIVE");
    }

    /// A till that has a data version never runs its SQL again: a change to it would reach new tills
    /// only. So a version that is here stays as it is, and every change (a new column of the copy
    /// too) is a new version, with its own line here.
    #[test]
    fn a_data_version_is_never_changed() {
        use sha2::{Digest, Sha256};
        let now: Vec<String> = MIGRATIONS.iter().map(|(v, sql)| {
            let sql = sql.replace("\r\n", "\n"); // a checkout on Windows
            format!("{v} {}", Sha256::digest(sql).iter().take(8).map(|b| format!("{b:02x}")).collect::<String>())
        }).collect();
        assert_eq!(
            now,
            ["1 539d9d0aec83fbaf", "2 35c6f49e2a72218c", "3 74cb766db2ffc874", "4 908e8dce021b9a3e", "5 ea2138aec0f87e69", "6 4ae5b314a60ee4cb", "7 12fa1f895bf49ed8", "8 9bc466728835b0bf", "9 fab36cf5bc957d59", "10 fe17915488636771", "11 18001740a8593500", "12 5d73a063558f252d", "13 5038d908a4392de4", "14 887770fcac63dbf5"],
            "make a new data version instead"
        );
    }
}
