//! The till's behaviour: one state machine driven by key presses (and mouse clicks that
//! are turned into the same actions). It owns no UI types; `ui.rs` copies its state into
//! the Slint window after every event.
//!
//! Visible text is never built here. Messages are numeric codes (`Msg`) that the .slint
//! side turns into translated strings; Rust only supplies data (names, numbers, money).

use crate::autobackup::Plan;
use crate::backup::BackupFail;
use crate::backups::BackupView;
use crate::qty::{accepts_typing, grown, has_point, has_word, quantity, weight_prefix};
use crate::units::Unit;
use crate::bill::{format_qty, parse_qty, Bill, Line, MILLI, TaxMode};
use crate::clock::{Clock, Stamp};
use crate::money::{Currency, TaxConfig};
use crate::secure::OpenFail;
use crate::printer::{Mode, Pin, Settings as PrintSettings, Target};
use crate::receipt::Paper;
use crate::spool::{Spool, Status as PrintStatus};
use crate::store::{first_refund, left_to_return, over_limit, refund_shut, Cashier, Elsewhere, Method, Product, Role, SavedBill, SavedReturn, SendState, Shift, Shut, StoreError, TillStore};
use std::rc::Rc;

#[path = "people.rs"]
pub mod people;
#[path = "setup.rs"]
pub mod setup;
#[path = "takeout.rs"]
pub mod takeout;
#[path = "synccentre.rs"]
pub mod synccentre;
use people::StaffUi;

/// A key press, already decoded from the UI toolkit's representation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Key {
    Char(String),
    Enter,
    Esc,
    Tab,
    BackTab,
    Up,
    Down,
    Left,
    Right,
    Backspace,
    Delete,
    F(u8),
    Other,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Mods {
    pub alt: bool,
    pub ctrl: bool,
    pub shift: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Screen {
    SignIn = 0,
    OpenShift = 1,
    Billing = 2,
    CloseShift = 3,
    /// The data file cannot be opened: a blocking message, nothing else works.
    Blocked = 4,
    /// The shop's sign-in (email + password), once per PC, before the first link.
    ShopSignIn = 5,
    /// The daily backup (Ctrl+Shift+B, or the drive icon at the top).
    Backups = 6,
    /// Who has a PIN on this PC.
    People = 7,
    /// A step of the first start that has no screen of its own (`setup`).
    Setup = 8,
    /// This PC is taken out of the shop (`takeout`).
    TakeOut = 10,
    /// What waits for the server, what it refused (Ctrl+Shift+S, or the words at the top).
    SyncCentre = 9,
}

/// Why an inline quantity is not taken (shown under the cell; the edit stays open).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum QtyEditMsg {
    #[default]
    None = 0,
    /// A packet item: whole numbers only.
    WholeOnly = 1,
    /// Zero: press Del to remove the line instead.
    Zero = 2,
    /// Not a quantity (empty, or more than 3 decimals on a weighed item).
    Bad = 3,
    /// A weight that this item cannot have. The toast says why: the words are too long for the line.
    Weight = 4,
}

/// The inline quantity edit on the billing screen (Tab, or a click on a quantity).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct QtyEdit {
    pub line: usize,
    /// What is typed (starts as the current quantity).
    pub text: String,
    /// The text is selected: the next digit replaces it.
    pub fresh: bool,
    pub msg: QtyEditMsg,
}

/// The payment panel's result block (see [`Till::p_result`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PayResult {
    /// Nothing to hand back: exact, or not cash.
    NoChange,
    /// Cash above what is left: `change` to give back, the customer gave `gave`.
    Change { change: i64, gave: i64 },
    /// Less than what is left: Enter keeps `take` as a split, `after` is still to take.
    Part { take: i64, after: i64 },
    /// The discount is the whole bill: Enter saves it with no payment.
    Nothing,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dialog {
    None = 0,
    Qty = 1,
    /// Not a dialog on screen: the payment panel takes the bill rail's place and the bill
    /// is locked (no key or click edits it) until Esc goes back.
    Pay = 2,
    Held = 3,
    Customer = 4,
    Discount = 5,
    About = 6,
    /// Bills on this PC (F9): pick one to return items from, or to void.
    Bills = 7,
    Void = 8,
    /// Return mode (Enter on a bill in F9). Not a dialog on screen: the bill's lines take
    /// the item table's place and the rail becomes "Money back" (like Payment).
    Return = 9,
    /// Printer settings (top-bar printer icon, Ctrl+Shift+P).
    Printer = 10,
    /// "No sale": open the drawer with a supervisor's PIN and a reason (Ctrl+D).
    NoSale = 11,
    /// "Pay out ₹X cash?": the one question before a return is saved (over return mode).
    ReturnConfirm = 12,
    /// The return is saved: what to hand over, the slip; Ctrl P prints it. A mode too.
    ReturnDone = 13,
    /// Somebody else takes over (Ctrl L). The open bill stays.
    SwitchPerson = 14,
    /// Under the name in the top bar (Ctrl U, or a click).
    UserMenu = 15,
    ChangePin = 16,
    /// The bill on screen is priced in another GST way than the shop's: see `look_at_gst`.
    NewGst = 17,
    /// A saved bill's receipt on the screen (Space in F9). Only to look at.
    Receipt = 18,
}

/// Message codes. The .slint side owns the (translated) wording.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Msg {
    None = 0,
    WrongPin = 1,
    PinShort = 2,
    NoMatch = 3,
    OutOfStock = 4,
    BelowCost = 5,
    CreditNeedsCustomer = 6,
    MoreThanLeft = 7,
    QtyMin = 9,
    DiscountTooBig = 10,
    NothingToHold = 11,
    BillEmpty = 12,
    NameNeeded = 13,
    ShiftClosed = 14,
    BillHeld = 15,
    Recalled = 16,
    NoPrinter = 17,
    DrawerRetry = 18,
    HeldDeleted = 19,
    DelAgain = 20,
    NoHeld = 21,
    BadRate = 22,
    /// arg: SQLite's own reason
    SaveFailed = 23,
    DiskFull = 24,
    /// arg: item name
    WholeOnly = 25,
    /// arg: days
    OfflineTooLong = 26,
    ClockBehind = 27,
    VoidNeedsInternet = 28,
    AlreadyVoid = 29,
    NotSupervisor = 30,
    ReasonNeeded = 31,
    /// arg: bill number
    Voided = 32,
    /// arg: quantity still returnable
    TooMuchReturn = 34,
    NothingToReturn = 35,
    BillIsVoid = 36,
    DuesNeedInternet = 37,
    /// arg: SQLite's own reason
    WriteFailed = 38,
    /// arg: number of items
    CartRestored = 39,
    NoBills = 41,
    HasReturns = 42,
    CreditRefundNeedsCustomer = 44,
    RetryRefused = 45,
    /// arg: the reason
    ServerSetup = 46,
    PrinterSaved = 47,
    /// arg: bill number
    Reprinting = 48,
    NoSaleDone = 49,
    ShiftPrinting = 50,
    PickPrinter = 51,
    NeedAddress = 52,
    NeedFolder = 53,
    TestSent = 54,
    /// arg: bill number
    ReceiptUnreadable = 55,
    NoSaleReason = 56,
    /// Every unit on the bill has come back already.
    AllReturned = 57,
    /// arg: return number
    PrintingSlip = 58,
    /// The return was not saved. arg: SQLite's own reason ("" = the disk is full)
    ReturnNotSaved = 59,
    /// The first-setup marker could not be removed. arg: its name
    SetupFileStays = 60,
    /// Something beside the saved bill failed. arg: what
    BesideTheBill = 61,
    /// arg: tries left
    NotTheirPin = 70,
    /// arg: minutes
    PinWaits = 71,
    NoPin = 72,
    NotOnThisPc = 73,
    /// arg: the least number of digits
    PinDigits = 74,
    PinTooEasy = 75,
    PinTooOften = 76,
    PinsDiffer = 77,
    LastOwner = 78,
    /// arg: name
    PinSaved = 79,
    /// arg: name
    PinGone = 80,
    NotOfThisShop = 81,
    /// arg: tries left
    NotApprover = 82,
    /// arg: minutes
    ApprovalsWait = 83,
    TookTooLong = 84,
    NoApprover = 85,
    /// Setup: the owner needs a PIN before it goes on.
    OwnerPinFirst = 86,
    OnePinFirst = 87,
    /// Setup: no printer is chosen.
    ChooseOrLater = 88,
    DrawerTest = 89,
    /// Setup: the printer was not tried.
    TestFirst = 90,
    /// Setup: the test receipt is not printed yet.
    TestRuns = 93,
    /// More digits than a PIN may have: a barcode, or a slip.
    PinTooLong = 94,
    /// The digits of a PIN came as fast as a scanner sends them.
    PinScanned = 95,
    /// Only an owner puts another backup drive in the place of the one there is.
    OwnersDrive = 92,
    RefundFromTheWebApp = 97,
    RefundNotYet = 98,
    /// The discount is half a paisa more than the goods: see `open_pay`.
    BelowZero = 99,
    /// The shop's GST way has changed, and no bill is open.
    GstChanged = 100,
    CancelAgain = 101,
    /// The server has not said yet what came back elsewhere.
    AskingShop = 102,
    /// The bill was edited on the web: it is not the one of this PC there.
    BillEdited = 103,
    /// The bill was voided on the web or on another till.
    VoidedElsewhere = 104,
    /// A bill without a customer was given one on the web: cash here would be a second refund.
    NamedElsewhere = 105,
    /// A bill is on this PC without its lines. arg = its number.
    ItemsUnreadable = 106,
    /// The customer of a bill was changed or taken off on the web: the credit would go to another account.
    CustomerChanged = 107,
    /// Grams typed for what is sold by the litre.
    ByLitre = 108,
    /// Millilitres typed for what is sold by weight.
    ByKilo = 109,
    MinGram = 110,
    MinMl = 111,
    /// Grams or millilitres typed, and this till has no such unit for the item.
    NoWeightUnit = 112,
    /// Enter, and the list has near matches only: one of them has to be picked first.
    NearOnly = 113,
    /// A weight for a line that is on the bill in the unit that the item had before.
    UnitChanged = 114,
    /// What stands in a quantity box is no quantity: "2x5", "1 dozen".
    NotQty = 115,
    /// One refused entry goes to the server again.
    RetryOne = 91,
    /// The server has taken this PC out of the shop. arg = entries that it does not have.
    TakenOut = 96,
}

/// Why `text` is no quantity of an item, `loose` or whole. The same in every quantity box.
fn no_quantity(text: &str, loose: bool) -> QtyEditMsg {
    if text.contains('0') && text.chars().all(|c| c == '0' || c == '.') {
        QtyEditMsg::Zero
    } else if !loose && parse_qty(text, true).is_some() {
        QtyEditMsg::WholeOnly
    } else {
        QtyEditMsg::Bad
    }
}

/// `no_quantity` as a sentence, for a box that has no room beside it.
fn no_quantity_msg(text: &str, loose: bool) -> Msg {
    match no_quantity(text, loose) {
        QtyEditMsg::Zero => Msg::QtyMin,
        QtyEditMsg::WholeOnly => Msg::WholeOnly,
        _ => Msg::NotQty,
    }
}

/// What the line says while a quantity is being typed.
fn typing_note(text: &str, loose: bool) -> QtyEditMsg {
    if !accepts_typing(text) {
        QtyEditMsg::Bad
    } else if !loose && has_point(text) {
        QtyEditMsg::WholeOnly
    } else {
        QtyEditMsg::None
    }
}

/// Local setting keys for the Animations choice and auto mode's verdict.
pub const MOTION_KEY: &str = "ui_motion";
pub const MOTION_SLOW_KEY: &str = "ui_motion_slow_ms";

fn motion_from_str(v: &str) -> Option<u8> {
    match v {
        "auto" => Some(0),
        "on" => Some(1),
        "off" => Some(2),
        _ => None,
    }
}

fn motion_to_str(p: u8) -> &'static str {
    match p {
        1 => "on",
        2 => "off",
        _ => "auto",
    }
}

/// Printer settings dialog fields.
pub mod pf {
    pub const KIND: usize = 0;
    pub const NAME: usize = 1;
    pub const HOST: usize = 2;
    pub const PORT: usize = 3;
    pub const FOLDER: usize = 4;
    pub const PAPER: usize = 5;
    pub const MODE: usize = 6;
    pub const DRAWER: usize = 7;
    pub const PIN: usize = 8;
    /// Not the printer's: the till's Animations choice (0 auto, 1 on, 2 off).
    pub const MOTION: usize = 9;
}

/// The printer settings dialog as typed (saved only on Enter).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PrintForm {
    /// 0 none, 1 Windows printer, 2 network, 3 folder
    pub kind: usize,
    /// Printers Windows lists (empty off Windows).
    pub printers: Vec<String>,
    pub pick: usize,
    /// Why the list could not be read (the system's words).
    pub list_error: String,
    pub host: String,
    pub port: String,
    pub folder: String,
    /// 0 = 80 mm, 1 = 58 mm
    pub paper: usize,
    /// 0 = picture (raster), 1 = text
    pub mode: usize,
    pub drawer: bool,
    /// 0 = pin 2, 1 = pin 5
    pub pin: usize,
    pub field: usize,
    /// Animations: 0 auto, 1 on, 2 off (saved with the printer settings, on this PC only).
    pub motion: usize,
}

impl PrintForm {
    pub fn from_settings(s: &PrintSettings, printers: Vec<String>, list_error: String) -> PrintForm {
        let mut f = PrintForm {
            printers,
            list_error,
            port: "9100".into(),
            paper: usize::from(s.paper == Paper::Mm58),
            mode: usize::from(s.mode == Mode::Text),
            drawer: s.drawer_on_cash,
            pin: usize::from(s.pin == Pin::Five),
            ..Default::default()
        };
        match &s.target {
            Target::None => {}
            Target::Windows(n) => {
                f.kind = 1;
                match f.printers.iter().position(|p| p == n) {
                    Some(i) => f.pick = i,
                    None => {
                        // set before but not listed now: keep it (it may be off)
                        f.printers.insert(0, n.clone());
                        f.pick = 0;
                    }
                }
            }
            Target::Tcp { host, port } => {
                f.kind = 2;
                f.host = host.clone();
                f.port = port.to_string();
            }
            Target::Folder(d) => {
                f.kind = 3;
                f.folder = d.clone();
            }
        }
        f
    }

    /// Fields shown, in order.
    pub fn fields(&self) -> Vec<usize> {
        let mut v = vec![pf::KIND];
        match self.kind {
            1 => v.push(pf::NAME),
            2 => v.extend([pf::HOST, pf::PORT]),
            3 => v.push(pf::FOLDER),
            _ => {}
        }
        if self.kind != 0 {
            v.extend([pf::PAPER, pf::MODE, pf::DRAWER]);
            if self.drawer {
                v.push(pf::PIN);
            }
        }
        v.push(pf::MOTION);
        v
    }

    /// The settings, or why they are not complete.
    pub fn settings(&self) -> Result<PrintSettings, (Msg, usize)> {
        let target = match self.kind {
            1 => Target::Windows(self.printers.get(self.pick).cloned().ok_or((Msg::PickPrinter, pf::NAME))?),
            2 => {
                let port: u16 = self.port.trim().parse().ok().filter(|p| *p > 0).ok_or((Msg::NeedAddress, pf::PORT))?;
                if self.host.trim().is_empty() {
                    return Err((Msg::NeedAddress, pf::HOST));
                }
                Target::Tcp { host: self.host.trim().to_string(), port }
            }
            3 => {
                if self.folder.trim().is_empty() {
                    return Err((Msg::NeedFolder, pf::FOLDER));
                }
                Target::Folder(self.folder.trim().to_string())
            }
            _ => Target::None,
        };
        Ok(PrintSettings {
            target,
            paper: if self.paper == 1 { Paper::Mm58 } else { Paper::Mm80 },
            mode: if self.mode == 1 { Mode::Text } else { Mode::Raster },
            drawer_on_cash: self.drawer,
            pin: if self.pin == 1 { Pin::Five } else { Pin::Two },
        })
    }

    /// Left / Right on a choice field.
    fn step(&mut self, field: usize, fwd: bool) {
        let cyc = |v: usize, n: usize| if n == 0 { 0 } else if fwd { (v + 1) % n } else { (v + n - 1) % n };
        match field {
            pf::KIND => self.kind = cyc(self.kind, 4),
            pf::NAME => self.pick = cyc(self.pick, self.printers.len()),
            pf::PAPER => self.paper = 1 - self.paper,
            pf::MODE => self.mode = 1 - self.mode,
            pf::DRAWER => self.drawer = !self.drawer,
            pf::PIN => self.pin = 1 - self.pin,
            pf::MOTION => self.motion = cyc(self.motion, 3),
            _ => {}
        }
    }
}

/// The strip under the search box (offline limits, clock, waiting list).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Banner {
    None = 0,
    /// the server cannot be reached and bills are waiting (under 24 h)
    Offline = 1,
    Sending = 2,
    Checking = 3,
    Refused = 4,
    /// no contact with the server for 24 h or more
    Offline24 = 5,
    /// offline past the plan's limit: new bills stopped
    HardStop = 6,
    /// PC clock is behind the last bill time (less than 6 h): warning
    ClockWarn = 7,
    /// PC clock is more than 6 h behind: new bills stopped
    ClockStop = 8,
    /// The server ended this PC's sign-in: bills wait until the owner signs in again
    SignedOut = 9,
    /// The daily backup could not be made (`backups::alarm`). Billing carries on.
    Backup = 10,
    /// The server has taken this PC out of the shop although it made something: new bills stopped
    TakenOut = 11,
    /// The shop's GST way has changed and the prices for it are not read yet: billing goes on in the old one
    GstWaits = 12,
    /// This PC's clock was wrong at the last contact with the server ([`CLOCK_WRONG_SECS`]): warning
    ClockWrong = 13,
    /// Very many bills wait for the internet. Nothing is stopped: the limit in days does that
    ManyWaiting = 14,
}

/// Offline-limit and clock figures for the banner (decision 2, clock rule).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OfflineView {
    pub banner: Banner,
    /// Whole days since the till last reached the server (or since install).
    pub days: i64,
    pub plan_days: i64,
    /// When the till last reached the server (or was installed).
    pub since: Stamp,
    /// How far this PC's clock was ahead of the server's then (below zero: behind).
    pub ahead: i64,
}

impl OfflineView {
    /// Two thirds of the days without a contact are used (20 of 30): the days are said on the lines, too, that hide
    /// the one about them. Ten days are left then to find somebody who can bring the internet or the sign-in back.
    pub fn limit_is_near(&self) -> bool {
        self.days >= 1 && self.days * 3 >= self.plan_days * 2
    }
}

/// A clock more than this far behind the latest bill time stops new bills.
pub const CLOCK_STOP_SECS: i64 = 6 * 3600;
/// Behind by more than this (but under 6 h): a warning only.
pub const CLOCK_WARN_SECS: i64 = 5 * 60;
/// Off by more than this from the server's time, ahead or behind: a warning only. A bill's date and time come from
/// this clock, and the server keeps no time that is further ahead (`SALE_TIME_NOT_KEPT`).
pub const CLOCK_WRONG_SECS: i64 = 10 * 60;
pub const BANNER_AFTER_SECS: i64 = 24 * 3600;
/// So many bills waiting for the internet get their own warning (approved design, "How many bills waiting").
pub const MANY_WAITING: usize = 2_000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Toast {
    Saved { number: String, total: i64, change: i64 },
    Msg(Msg, String),
}

/// What has come back on a bill (the F9 list's Returns column).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ReturnMark {
    /// 0 nothing back, 1 part returned, 2 every unit back
    pub kind: u8,
    /// refunded so far (minor units)
    pub amount: i64,
}

/// What the sync thread last said (copied in by the UI twice a second).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NetView {
    pub phase: crate::sync::Phase,
    pub online: bool,
    /// (sent in this burst, owed when it started)
    pub sending: Option<(u32, u32)>,
    pub sign_in_error: String,
    pub sign_in_no: crate::sync::SignInNo,
    pub link_error: String,
    pub error: String,
    /// The sync thread has read the file; `linked` is known.
    pub ready: bool,
    pub linked: bool,
    /// How often the shop's people were read; something may have changed.
    pub people: u64,
    pub signed_in: Option<bookledger_store::staff::OnlineSignIn>,
    /// The server is asked whether a password is right.
    pub confirming: bool,
    /// How often the shop's products and customers were read in this run.
    pub pulls: u64,
    /// Why they, or the people, could not be read.
    pub read_problem: String,
    pub take_out: crate::sync::TakeOut,
    /// The sending stands still for a reason that trying again does not put right.
    pub stopped: String,
    /// When it tries again by itself. None: nothing failed.
    pub next_try: Option<std::time::Instant>,
    pub returned: Option<crate::returned::Returned>,
}

/// Pretend connection states, cycled with F11 (demo keys only: debug builds,
/// `--demo-keys` and `--shots`, and only on a till with no server configured) so the
/// banners can be reviewed. Nothing here sends anything.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SyncDemo {
    Synced = 0,
    Offline = 1,
    Sending = 2,
    Checking = 3,
    NeedsOwner = 4,
}

/// How long a question before a pay-out takes no Enter after it opened or changed its amount: longer than
/// two presses of an impatient hand or a bouncing key, shorter than reading an amount takes. An estimate, not
/// measured in a shop.
pub const READING: std::time::Duration = std::time::Duration::from_millis(600);

pub struct Till {
    pub store: Box<dyn TillStore>,
    pub clock: Rc<dyn Clock>,
    pub cur: Currency,
    pub tax: TaxConfig,

    pub screen: Screen,
    pub dialog: Dialog,
    /// Inline message on the current screen or dialog.
    pub msg: (Msg, String),
    pub toast: Option<Toast>,
    /// Bumped whenever a new toast is shown, so the UI can restart its 4 s timer.
    pub toast_seq: u64,
    /// Bumped when a scan lands on a cart line (added, or the same item again, or +):
    /// the UI washes that line once (decoration only; the line is final already).
    pub flash_seq: u64,
    pub flash_line: usize,
    /// Animations on this PC: 0 auto, 1 on, 2 off (local setting `ui_motion`).
    pub motion_pref: u8,
    /// Auto mode turned motion off on this PC: the measured ms per frame (0 = not).
    pub motion_slow_ms: u32,

    // sign in
    pub cashiers: Vec<Cashier>,
    pub cashier_sel: usize,
    pub pin_step: bool,
    pub pin: String,
    pub cashier: Option<Cashier>,
    pub staff: StaffUi,

    // open shift: one count per note, then the coins amount as typed
    pub counts: Vec<String>,
    pub count_sel: usize,
    pub count_fresh: bool,

    // billing
    pub bill: Bill,
    pub cart_cur: usize,
    pub search: String,
    /// Set when Rust changed `search`, so the UI text box is overwritten once.
    pub search_dirty: bool,
    pub drop: Vec<Product>,
    pub drop_total: usize,
    pub drop_cur: usize,
    /// The list has near matches only (`search_near`), and none was picked yet.
    drop_near: bool,
    /// Tab: the highlighted line's quantity edited in place (None = not editing).
    pub qty_edit: Option<QtyEdit>,

    // qty / rate dialog
    pub q_qty: String,
    pub q_rate: String,
    pub q_field: usize,
    pub q_fresh: bool,

    // payment dialog
    pub p_method: Method,
    pub p_input: String,
    pub p_fresh: bool,
    pub p_splits: Vec<(Method, i64)>,

    // held bills dialog
    pub h_cur: usize,
    pub h_confirm: bool,

    // customer dialog
    pub c_query: String,
    pub c_cur: usize,
    pub c_quick: bool,
    pub c_field: usize,
    pub qa: [String; 3],

    // discount dialog
    pub d_input: String,

    // close shift
    pub cs_counted: String,
    pub cs_note: String,
    pub cs_field: usize,

    // bills on this PC (F9), void, return
    pub b_rows: Vec<SavedBill>,
    pub b_cur: usize,
    /// bill number typed or scanned in F9 ("" = the newest bills)
    pub b_query: String,
    /// per row of `b_rows`: what has come back on it
    pub b_marks: Vec<ReturnMark>,
    pub v_pin: String,
    pub v_reason: String,
    pub v_field: usize,
    pub r_bill: Option<SavedBill>,
    /// already returned per line (thousandths)
    pub r_before: Vec<i64>,
    /// typed return quantity per line
    pub r_qty: Vec<String>,
    /// The unit each line was sold in: a weight is read in it, whatever the shop sells the item by now.
    r_units: Vec<Option<Unit>>,
    pub r_cur: usize,
    pub r_fresh: bool,
    pub r_method: Method,
    /// The saved return's slip as it prints (the done screen's preview), and a counter
    /// that changes with it.
    pub r_slip: Option<crate::raster::Bitmap>,
    pub r_slip_seq: u64,
    /// The receipt of the bill looked at from F9 (its picture shares the counter above),
    /// and how far Up and Down have moved it.
    pub b_slip: Option<crate::raster::Bitmap>,
    pub b_slip_step: i32,
    /// When the last key came at the list of bills or at a receipt (`key_time`).
    b_key: Option<std::time::Duration>,
    /// A space closed the receipt: what follows it at a scanner's speed is the rest of a code.
    b_rest: bool,
    /// The drawer was told to open when the return was saved.
    pub r_kicked: bool,
    /// What the bill's customer owed when the return was started (the server's last word on it).
    pub r_owed: i64,
    /// The bill to ask the server about, for the UI to hand on, and until when an answer is waited for.
    pub to_ask: Option<String>,
    r_ask: Option<std::time::Instant>,
    /// What came back on this bill elsewhere, by the server's product id.
    r_others: Elsewhere,
    /// The question before the pay-out as it was last drawn: its first amount, the amount now, and from when
    /// Enter counts.
    r_drawn: Option<(i64, i64, std::time::Instant)>,
    /// An Enter came before that and was not taken; the question says so.
    pub r_early: bool,
    /// The open question said that the bill is not checked with the server.
    pub r_warned: bool,
    ts: Option<crate::raster::Typesetter>,

    // device and connection demo states (F11 / Shift+F11, demo keys only)
    pub demo_keys: bool,
    pub sync_demo: SyncDemo,
    pub printer_bad: bool,
    pub drawer_bad: bool,

    // printing (spool.rs): the queue, what it last reported, the dialogs
    pub spool: Spool,
    pub print_status: PrintStatus,
    pub pform: PrintForm,
    pub ns_pin: String,
    pub ns_reason: String,
    pub ns_field: usize,

    pub last_saved: Option<SavedBill>,
    pub last_return: Option<SavedReturn>,
    /// The bill in progress as last written to the database.
    saved_cart: Bill,
    /// Items in a bill in progress found at start (toast once billing opens).
    restored: usize,
    /// Why the data could not be opened (Screen::Blocked).
    pub blocked: Option<OpenFail>,
    /// The last numbers in the data, to compare with the last printed bill (Screen::Blocked).
    pub last_bill_remade: Option<String>,
    /// The shop's GST way as it was the last time somebody looked.
    gst_way: TaxMode,
    /// The bill on screen with the shop's new prices, while `Dialog::NewGst` asks.
    pub new_gst: Option<Bill>,
    /// Del was pressed once in it.
    gst_cancel: bool,
    /// Why the answer to that could not be saved.
    pub last_bill_error: Option<String>,

    // server link (None: no server configured; the till works on its own)
    pub net: Option<NetView>,
    /// Something new is on the waiting list: the UI wakes the sender.
    pub wake: bool,
    outbox_mark: i64,
    /// Shop sign-in screen: typed email and password (password never stored).
    pub si_email: String,
    pub si_password: String,
    pub si_field: usize,
    /// Typed sign-in for the UI to hand to the sync thread (taken once).
    pub si_submit: Option<(String, String)>,
    /// As `si_submit`, to take this PC out of the shop.
    pub to_submit: Option<(String, String)>,
    /// From then until the server has said that this PC is still in the shop. No bill is made.
    pub taking_out: bool,
    /// Why it was not done is from the last time this page was open: not shown again.
    no_seen: bool,
    /// The program ends (taken once by the UI).
    pub quit: bool,
    /// The password is asked for a PIN only: the till is signed in and stays so.
    pub si_confirm: bool,
    /// The owner asked for refused items to be sent again (taken once by the UI).
    pub retry_refused: bool,
    /// Only this one (its place on the waiting list; taken once by the UI).
    pub retry_one: Option<i64>,
    /// The sync centre: where Esc goes back to, which list, which row.
    pub sy_back: Screen,
    pub sy_tab: bookledger_store::sending::SendTab,
    pub sy_seq: Option<i64>,
    /// The first start: at which step (None: it is behind us).
    pub setup: Option<setup::Step>,
    /// The end was seen, and one thing that was left is done now.
    setup_left: bool,
    /// Where the last test slip was sent, and its number.
    pub setup_tested: Option<(Target, u64)>,
    /// Tells the time between two keys, for a scanner on a PIN field. Only the real till has it.
    pub key_time: Option<Box<dyn Fn() -> std::time::Duration>>,
    /// When the last digit came, and how many came one right after the other.
    run: people::Run,
    /// Setup: the PINs were set in this run, after a sign-in with the password.
    setup_fresh: bool,
    /// The shop's lists are wanted now (taken once by the UI).
    pub read_now: bool,

    // the daily backup (None: not on a real till: screenshots, the blocked screen)
    pub backup: Option<BackupView>,
    /// Where Esc on the backup screen goes back to.
    pub bk_back: Screen,
    /// A drive is being chosen.
    pub bk_pick: bool,
    pub bk_cur: usize,
    /// The chosen drive is being made ready.
    pub bk_busy: bool,
    /// Esc while it was made ready: it is not kept when it is.
    bk_drop: bool,
    /// The owner's PIN is asked before another drive takes the place of the one there is.
    pub bk_pin: Option<String>,
    /// When it was right.
    bk_opened: Option<std::time::Instant>,
    /// Why the last drive could not be used.
    pub bk_error: Option<BackupFail>,
    /// What the UI hands to `Backups` (each taken once).
    pub bk_ask: Vec<BackupAsk>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BackupAsk {
    Now,
    Drives,
    Choose(std::path::PathBuf),
    Look,
}

const DROP_ROWS: usize = 8;

impl Till {
    pub fn new(store: Box<dyn TillStore>, clock: Rc<dyn Clock>, cur: Currency, tax: TaxConfig) -> Till {
        let motion_pref = store.local_setting(MOTION_KEY).and_then(|v| motion_from_str(&v)).unwrap_or(0);
        let motion_slow_ms = store.local_setting(MOTION_SLOW_KEY).and_then(|v| v.parse().ok()).unwrap_or(0);
        let notes = cur.notes.len();
        let gst_way = store.tax_mode();
        let spool = Spool::new(store.print_settings(), cur.clone(), tax.label);
        let mut t = Till {
            store,
            clock,
            cur,
            tax,
            screen: Screen::SignIn,
            dialog: Dialog::None,
            msg: (Msg::None, String::new()),
            toast: None,
            toast_seq: 0,
            flash_seq: 0,
            flash_line: 0,
            motion_pref,
            motion_slow_ms,
            cashiers: vec![],
            cashier_sel: 0,
            pin_step: false,
            pin: String::new(),
            cashier: None,
            staff: StaffUi::default(),
            counts: vec![String::new(); notes + 1],
            count_sel: 0,
            count_fresh: true,
            bill: Bill::default(),
            cart_cur: 0,
            search: String::new(),
            search_dirty: false,
            drop: vec![],
            drop_total: 0,
            drop_cur: 0,
            drop_near: false,
            qty_edit: None,
            q_qty: String::new(),
            q_rate: String::new(),
            q_field: 0,
            q_fresh: true,
            p_method: Method::Cash,
            p_input: String::new(),
            p_fresh: true,
            p_splits: vec![],
            h_cur: 0,
            h_confirm: false,
            c_query: String::new(),
            c_cur: 0,
            c_quick: false,
            c_field: 0,
            qa: Default::default(),
            d_input: String::new(),
            cs_counted: String::new(),
            cs_note: String::new(),
            cs_field: 0,
            b_rows: vec![],
            b_cur: 0,
            b_query: String::new(),
            b_marks: vec![],
            v_pin: String::new(),
            v_reason: String::new(),
            v_field: 0,
            r_bill: None,
            r_before: vec![],
            r_qty: vec![],
            r_units: vec![],
            r_cur: 0,
            r_fresh: true,
            r_method: Method::Cash,
            r_slip: None,
            r_slip_seq: 0,
            b_slip: None,
            b_slip_step: 0,
            b_key: None,
            b_rest: false,
            r_kicked: false,
            r_owed: 0,
            to_ask: None,
            r_ask: None,
            r_others: Elsewhere::default(),
            r_drawn: None,
            r_early: false,
            r_warned: false,
            ts: None,
            demo_keys: cfg!(debug_assertions),
            sync_demo: SyncDemo::Synced,
            printer_bad: false,
            drawer_bad: false,
            spool,
            print_status: PrintStatus::default(),
            pform: PrintForm::default(),
            ns_pin: String::new(),
            ns_reason: String::new(),
            ns_field: 0,
            last_saved: None,
            last_return: None,
            saved_cart: Bill::default(),
            restored: 0,
            blocked: None,
            last_bill_remade: None,
            gst_way,
            new_gst: None,
            gst_cancel: false,
            last_bill_error: None,
            net: None,
            wake: false,
            outbox_mark: 0,
            si_email: String::new(),
            si_password: String::new(),
            si_field: 0,
            si_submit: None,
            to_submit: None,
            taking_out: false,
            no_seen: false,
            quit: false,
            si_confirm: false,
            retry_refused: false,
            retry_one: None,
            sy_back: Screen::Billing,
            sy_tab: Default::default(),
            sy_seq: None,
            setup: None,
            setup_left: false,
            setup_tested: None,
            key_time: None,
            run: Default::default(),
            setup_fresh: false,
            read_now: false,
            backup: None,
            bk_back: Screen::SignIn,
            bk_pick: false,
            bk_cur: 0,
            bk_busy: false,
            bk_drop: false,
            bk_pin: None,
            bk_opened: None,
            bk_error: None,
            bk_ask: Vec::new(),
        };
        t.refresh_staff();
        t.restore_cart()
    }

    /// A till that cannot open its data: shows why and does nothing else.
    // ------------------------------------------------------------------ backups

    /// How the daily backup stands now.
    pub fn set_backup(&mut self, v: BackupView) {
        let ended = self.backup.as_ref().is_some_and(|was| was.ended != v.ended);
        self.backup = Some(v);
        // a copy was made, or a try ended: what is on the drive has changed
        if self.screen == Screen::Backups && ended {
            self.ask_look();
        }
        self.bk_cur = self.bk_cur.min(self.bk_drives().saturating_sub(1));
    }

    fn bk_drives(&self) -> usize {
        self.backup.as_ref().and_then(|b| b.drives.as_ref()).map_or(0, Vec::len)
    }

    /// Not while a copy is being written: the one or the other would have to wait.
    fn ask_look(&mut self) {
        if self.backup.as_ref().is_some_and(|b| b.chosen && !b.running) {
            self.bk_ask.push(BackupAsk::Look);
        }
    }

    fn open_backups(&mut self) {
        if self.backup.is_none() || self.dialog != Dialog::None || self.qty_edit.is_some() || !matches!(self.screen, Screen::SignIn | Screen::OpenShift | Screen::Billing | Screen::SyncCentre) {
            return;
        }
        self.bk_back = self.screen;
        self.screen = Screen::Backups;
        self.bk_pick = false;
        (self.bk_pin, self.bk_opened) = (None, None);
        self.bk_error = None;
        self.pin.clear();
        self.pin_step = false;
        self.clear_msg();
        self.ask_look();
    }

    /// The drive was made ready: keep it as the place (`plan`), or say why not. Returns the
    /// plan if it is kept.
    pub fn backup_chosen(&mut self, r: Result<Plan, BackupFail>) -> Option<Plan> {
        self.bk_busy = false;
        if std::mem::take(&mut self.bk_drop) {
            return None;
        }
        let saved = r.and_then(|plan| match plan.save(&mut *self.store) {
            Ok(()) => Ok(plan),
            Err(e) => {
                let (_, why) = err_msg(&e);
                Err(BackupFail::Io(if why.is_empty() { "the till's disk is full".into() } else { why }))
            }
        });
        match saved {
            Ok(plan) => {
                self.bk_error = None;
                self.bk_pick = false;
                if self.setup == Some(setup::Step::Backup) {
                    self.drive_done();
                }
                Some(plan)
            }
            Err(e) => {
                self.bk_error = Some(e);
                None
            }
        }
    }

    fn pick_drive(&mut self) {
        self.bk_pick = true;
        self.bk_cur = 0;
        self.bk_error = None;
        self.bk_ask.push(BackupAsk::Drives);
    }

    // F10 and F5, not Enter: a barcode scanner sends Enter
    fn key_backups(&mut self, k: Key, m: Mods) {
        if self.bk_pin.is_some() && !(self.setup.is_some() && k == Key::F(4)) {
            return self.key_drive_pin(k, m);
        }
        self.clear_msg();
        let chosen = self.backup.as_ref().is_some_and(|b| b.chosen);
        // the list stood there for some minutes: the PIN again
        if k == Key::F(10) && self.bk_pick && !self.bk_busy && !self.may_change_drive(chosen) {
            self.bk_pick = false;
            return;
        }
        let Some(v) = &self.backup else { return };
        let (running, broken) = (v.running, v.broken.is_some());
        match k {
            Key::F(4) if self.setup.is_some() => self.drive_done(),
            Key::Esc if self.setup.is_some() => {}
            Key::Esc if self.bk_pick => {
                self.bk_pick = false;
                self.bk_error = None;
                self.bk_drop = self.bk_busy;
            }
            Key::Esc => {
                self.bk_opened = None;
                self.screen = self.bk_back;
            }
            Key::F(3) if !self.bk_pick && !broken => {
                if self.may_change_drive(chosen) {
                    self.pick_drive();
                }
            }
            _ if broken || self.bk_busy => {}
            Key::Up if self.bk_pick => self.bk_cur = self.bk_cur.saturating_sub(1),
            Key::Down if self.bk_pick => self.bk_cur = (self.bk_cur + 1).min(self.bk_drives().saturating_sub(1)),
            Key::F(5) if self.bk_pick => {
                self.bk_error = None;
                self.bk_ask.push(BackupAsk::Drives);
            }
            Key::F(10) if self.bk_pick => {
                if let Some(d) = v.drives.as_ref().and_then(|d| d.get(self.bk_cur)) {
                    self.bk_ask.push(BackupAsk::Choose(d.root.clone()));
                    self.bk_busy = true;
                    self.bk_error = None;
                }
            }
            Key::F(5) if chosen && !running => self.bk_ask.push(BackupAsk::Now),
            _ => {}
        }
    }

    pub fn blocked(fail: OpenFail, store: Box<dyn TillStore>, clock: Rc<dyn Clock>, cur: Currency, tax: TaxConfig) -> Till {
        let mut t = Till::new(store, clock, cur, tax);
        t.bill = Bill::default();
        t.restored = 0;
        t.screen = Screen::Blocked;
        t.blocked = Some(fail);
        t
    }

    /// A power cut must not lose a half-scanned cart: it is kept after every change
    /// and put back on screen at start.
    fn restore_cart(mut self) -> Till {
        if let Some(b) = self.store.load_cart() {
            self.restored = b.lines.len();
            self.saved_cart = b.clone();
            self.bill = b;
            self.cart_cur = self.bill.lines.len().saturating_sub(1);
        }
        self
    }

    /// Writes the bill in progress if it changed since the last write.
    fn persist_cart(&mut self) {
        if self.screen == Screen::Blocked || self.bill == self.saved_cart {
            return;
        }
        let now = self.clock.now();
        match self.store.save_cart(now, &self.bill) {
            Ok(()) => self.saved_cart = self.bill.clone(),
            Err(e) => {
                let (m, a) = err_msg(&e);
                self.show_toast(Toast::Msg(if m == Msg::DiskFull { m } else { Msg::WriteFailed }, a));
            }
        }
    }

    /// Offline days, clock check and the banner to show (real state; F11 demo overrides).
    pub fn offline_view(&self) -> OfflineView {
        let oc = self.store.offline_clock();
        let now = self.clock.now().unix;
        let behind = oc.high_water_unix - now;
        let since_unix = oc.last_sync_unix.unwrap_or(oc.install_unix);
        let secs = oc.secs_without_contact(now);
        let days = secs / 86_400;
        let ahead = oc.secs_ahead(now);
        let w = self.store.waiting();
        let net = self.net.as_ref();
        let signed_out = net.is_some_and(|n| n.linked && n.phase.needs_sign_in());
        let sending = net.and_then(|n| n.sending).is_some();
        let offline = net.map(|n| !n.online).unwrap_or(false);
        let banner = if self.taken_out().is_some() {
            Banner::TakenOut
        } else if behind > CLOCK_STOP_SECS {
            Banner::ClockStop
        } else if days >= oc.plan_days {
            Banner::HardStop
        } else if behind > CLOCK_WARN_SECS {
            Banner::ClockWarn
        } else if signed_out {
            Banner::SignedOut
        } else if self.store.gst_waits() {
            Banner::GstWaits // before the refusals: it is why there may be some
        } else if ahead.abs() > CLOCK_WRONG_SECS && secs < BANNER_AFTER_SECS {
            // Below what is told nowhere else and stays without a contact (signed out, a day without one: the days
            // run to a stop). Above the refusals, which it may be the reason of, and a missing backup: the top bar
            // shows both in red all the time, but not the clock.
            Banner::ClockWrong
        } else if w.refused > 0 {
            Banner::Refused
        } else if sending && w.bills > 0 {
            Banner::Sending
        } else if w.unconfirmed > 0 && !offline {
            Banner::Checking
        } else if w.bills >= MANY_WAITING && (offline || secs >= BANNER_AFTER_SECS) {
            Banner::ManyWaiting
        } else if offline && w.bills > 0 && secs < BANNER_AFTER_SECS {
            Banner::Offline
        } else if secs >= BANNER_AFTER_SECS {
            Banner::Offline24
        } else if self.backup.as_ref().is_some_and(|b| b.alarm) {
            Banner::Backup
        } else {
            Banner::None
        };
        OfflineView { banner, days, plan_days: oc.plan_days, since: Stamp::from_unix(since_unix, self.clock.offset_minutes()), ahead }
    }

    /// Why a new bill cannot be saved right now, if it cannot (offline too long, clock).
    pub fn bill_stop(&self) -> Option<(Msg, String)> {
        let v = self.offline_view();
        match v.banner {
            Banner::TakenOut => Some((Msg::TakenOut, self.taken_out().unwrap_or(0).to_string())),
            Banner::ClockStop => Some((Msg::ClockBehind, String::new())),
            Banner::HardStop => Some((Msg::OfflineTooLong, v.days.to_string())),
            _ => None,
        }
    }

    fn set_msg(&mut self, m: Msg, arg: impl Into<String>) {
        self.msg = (m, arg.into());
    }
    fn clear_msg(&mut self) {
        self.msg = (Msg::None, String::new());
    }
    fn show_toast(&mut self, t: Toast) {
        self.toast = Some(t);
        self.toast_seq += 1;
    }
    pub fn hide_toast(&mut self) {
        self.toast = None;
    }

    /// Something is typed in the search box: Delete, Esc and the arrows are its own, not the cart's.
    pub fn searching(&self) -> bool {
        !self.search.trim().is_empty()
    }

    /// True when the search box should own keyboard focus (typing goes to it).
    pub fn search_focused(&self) -> bool {
        self.screen == Screen::Billing && self.dialog == Dialog::None && self.qty_edit.is_none()
    }

    // ------------------------------------------------------------------ keys

    /// Handles one key press. Returns true if the till used it; false lets the focused
    /// search box type it (only ever false on the billing screen with no dialog open).
    pub fn key(&mut self, k: Key, m: Mods) -> bool {
        self.note_speed(&k);
        // the key was meant for what was on screen before the question
        let used = self.look_at_gst() || self.key_inner(k, m);
        self.look_at_gst();
        self.leave_if_gone();
        self.persist_cart();
        self.note_outbox();
        self.note_store_problem();
        used
    }

    /// The first-setup marker would not go away (`secure::setup_problem`): said at every start.
    pub fn note_setup_file(&mut self, why: &str) {
        log::warn!("{why}");
        self.show_toast(Toast::Msg(Msg::SetupFileStays, crate::secure::SETUP_FILE.into()));
    }

    /// Shows the question about a `last-bill` that was made again, until it is answered.
    pub fn ask_last_bill(&mut self) {
        self.last_bill_remade = self.store.last_bill_remade();
        if self.last_bill_remade.is_some() {
            self.screen = Screen::Blocked;
        }
    }

    /// What the store has to say beside a save that worked (`TillStore::take_problem`).
    pub fn note_store_problem(&mut self) {
        if let Some(why) = self.store.take_problem() {
            log::warn!("{why}");
            self.show_toast(Toast::Msg(Msg::BesideTheBill, why));
        }
    }

    /// Sets `wake` when a save put something new on the waiting list.
    pub fn note_outbox(&mut self) {
        if self.net.is_none() || self.screen == Screen::Blocked {
            return;
        }
        let mark = self.store.outbox_mark();
        if mark != self.outbox_mark {
            self.outbox_mark = mark;
            self.wake = true;
        }
    }

    /// The sync thread's latest state. Moves to the shop sign-in screen when this PC
    /// has no sign-in and is not linked yet (nothing may be billed before the link).
    pub fn set_net(&mut self, v: NetView) {
        use crate::sync::Phase;
        // Not linked yet: nothing may be billed before the link (the sample shop's bills
        // would block it), so the shop sign-in screen stays until linked.
        // The network thread that cannot start does not know either way; the till's own data does.
        // Without a link its bills would be the sample shop's: never sent, and then in the way of
        // the link. A till that is linked goes on billing.
        let failed = v.phase == Phase::Failed;
        let first_link = !v.linked && if failed { !self.store.has_shop() } else { v.ready };
        if first_link && matches!(self.screen, Screen::SignIn | Screen::OpenShift | Screen::Backups) {
            self.screen = Screen::ShopSignIn;
            self.pin_step = false;
            self.pin.clear();
        }
        if first_link && self.screen == Screen::ShopSignIn {
            self.begin_setup();
        }
        if self.screen == Screen::ShopSignIn && !self.si_confirm && v.linked && !v.phase.needs_sign_in() {
            self.leave_shop_sign_in();
        }
        if self.net.as_ref().is_none_or(|n| n.people != v.people || n.linked != v.linked) {
            self.refresh_staff();
            self.leave_if_gone();
        }
        let was_failed = self.net.as_ref().map(|n| n.phase == Phase::Failed).unwrap_or(false);
        if v.phase == Phase::Failed && !was_failed && self.screen != Screen::TakeOut && !(self.setup.is_some() && self.screen == Screen::ShopSignIn) {
            // the network thread could not start: say why (bills still save on this PC). In the
            // setup the page for the password says it itself
            self.show_toast(Toast::Msg(Msg::ServerSetup, v.error.clone()));
        }
        let seen = v.signed_in.clone();
        self.net = Some(v);
        if self.follow_take_out() {
            return;
        }
        self.follow_sign_in(seen);
        self.follow_setup();
        self.look_at_gst();
        self.look_at_returned();
    }

    /// The setup asks for a password that nobody can check: the network thread did not start.
    pub fn sign_in_dead(&self) -> bool {
        self.setup.is_some() && self.screen == Screen::ShopSignIn && self.net.as_ref().is_some_and(|n| n.phase == crate::sync::Phase::Failed)
    }

    /// The first page, and nobody there to sign in with: the network thread did not start.
    pub fn never_linked_and_dead(&self) -> bool {
        self.setup == Some(setup::Step::Link) && self.net.as_ref().is_some_and(|n| n.phase == crate::sync::Phase::Failed)
    }

    fn key_shop_sign_in(&mut self, k: Key, m: Mods) {
        use crate::sync::Phase;
        let busy = self.net.as_ref().map(|n| n.phase == Phase::SigningIn || n.confirming).unwrap_or(false);
        if busy || self.sign_in_dead() {
            return;
        }
        match k {
            // Linked before: back to billing (bills keep waiting).
            Key::Esc if self.setup.is_some() => {}
            Key::Esc if self.si_confirm || self.net.as_ref().is_some_and(|n| n.linked && n.phase.needs_sign_in()) => {
                self.leave_shop_sign_in();
            }
            k => {
                if let Some(who) = self.type_sign_in(k, m) {
                    self.si_submit = Some(who);
                }
            }
        }
    }

    /// A key in the boxes for an email and a password. Both, when they are sent: once, and the
    /// password is not kept here.
    fn type_sign_in(&mut self, k: Key, m: Mods) -> Option<(String, String)> {
        match k {
            Key::Tab | Key::BackTab | Key::Up | Key::Down => self.si_field = 1 - self.si_field.min(1),
            Key::Backspace => {
                if self.si_field == 0 {
                    self.si_email.pop();
                } else {
                    self.si_password.pop();
                }
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if self.si_field == 0 {
                    if self.si_email.chars().count() < 120 && !c.chars().any(char::is_whitespace) {
                        self.si_email.push_str(c);
                    }
                } else if self.si_password.chars().count() < 200 {
                    self.si_password.push_str(c);
                }
            }
            Key::Enter => {
                if self.si_field == 0 {
                    self.si_field = 1;
                } else if !self.si_email.trim().is_empty() && !self.si_password.is_empty() {
                    self.clear_msg();
                    return Some((self.si_email.trim().to_string(), std::mem::take(&mut self.si_password)));
                }
            }
            _ => {}
        }
        None
    }

    fn key_inner(&mut self, k: Key, m: Mods) -> bool {
        if self.screen == Screen::Blocked {
            // F10, not Enter: a barcode scanner sends Enter
            if self.last_bill_remade.is_some() && k == Key::F(10) {
                match self.store.confirm_last_bill() {
                    Ok(()) => {
                        self.last_bill_remade = None;
                        self.last_bill_error = None;
                        self.screen = Screen::SignIn;
                    }
                    Err(e) => {
                        log::warn!("{e:?}");
                        self.last_bill_error = Some(not_saved_reason(&e));
                    }
                }
            }
            return true;
        }
        // A toast goes away on the next key (it also times out after 4 s).
        let had_toast = self.toast.is_some();
        self.hide_toast();
        // only to look at: before every other key, so that none prints, saves or sends
        if matches!(self.dialog, Dialog::Bills | Dialog::Receipt) && self.screen == Screen::Billing {
            let burst = self.same_burst();
            if self.dialog == Dialog::Receipt {
                self.key_receipt(k, burst);
                return true;
            }
            self.b_rest &= burst;
            if self.b_rest {
                return true;
            }
        }
        // Demo keys (debug builds, --demo-keys, --shots only), anywhere.
        if k == Key::F(11) && self.demo_keys {
            if m.shift {
                // printer + drawer faults on/off
                let bad = !(self.printer_bad || self.drawer_bad);
                self.printer_bad = bad;
                self.drawer_bad = bad;
            } else {
                self.sync_demo = match self.sync_demo {
                    SyncDemo::Synced => SyncDemo::Offline,
                    SyncDemo::Offline => SyncDemo::Sending,
                    SyncDemo::Sending => SyncDemo::Checking,
                    SyncDemo::Checking => SyncDemo::NeedsOwner,
                    SyncDemo::NeedsOwner => SyncDemo::Synced,
                };
            }
            return true;
        }
        if m.ctrl && m.shift && is_char(&k, "r") {
            // the owner has the refused items sent again (contract: only when asked)
            if self.may_send_again() && self.can_send_again() && self.store.waiting().refused > 0 {
                self.retry_refused = true;
                self.show_toast(Toast::Msg(Msg::RetryRefused, String::new()));
            }
            return true;
        }
        if m.ctrl && m.shift && is_char(&k, "p") && self.screen == Screen::Billing && self.dialog == Dialog::None && self.qty_edit.is_none() {
            self.open_printer();
            return true;
        }
        if m.ctrl && m.shift && is_char(&k, "b") {
            self.open_backups();
            return true;
        }
        if m.ctrl && m.shift && is_char(&k, "s") {
            self.open_centre();
            return true;
        }
        if m.ctrl && m.shift && is_char(&k, "a") {
            // only when nothing else is open: it would take that away
            self.dialog = match self.dialog {
                Dialog::About => Dialog::None,
                Dialog::None => Dialog::About,
                open => open,
            };
            return true;
        }
        let _ = had_toast;
        if m.ctrl && !m.shift && self.screen == Screen::Billing && self.dialog == Dialog::None && self.qty_edit.is_none() {
            if is_char(&k, "l") {
                self.open_switch();
                return true;
            }
            if is_char(&k, "u") {
                self.open_menu();
                return true;
            }
        }
        // it lies over every screen, so no screen gets a key under it
        if self.dialog == Dialog::About {
            if matches!(k, Key::Esc | Key::Enter) {
                self.dialog = Dialog::None;
            }
            return true;
        }
        match self.screen {
            Screen::SignIn => {
                // F8: the shop sign-in, when the server asks for it or for a PIN
                if k == Key::F(8) {
                    self.open_shop_sign_in();
                } else {
                    self.key_sign_in(k, m);
                }
                true
            }
            Screen::ShopSignIn => {
                self.key_shop_sign_in(k, m);
                true
            }
            Screen::OpenShift => {
                self.key_open_shift(k, m);
                true
            }
            Screen::CloseShift => {
                self.key_close_shift(k, m);
                true
            }
            Screen::People => {
                self.key_people(k, m);
                true
            }
            Screen::Backups => {
                self.key_backups(k, m);
                true
            }
            Screen::Setup => {
                self.key_setup(k, m);
                true
            }
            Screen::TakeOut => {
                self.key_take_out(k, m);
                true
            }
            Screen::SyncCentre => {
                self.key_centre(k);
                true
            }
            Screen::Blocked => true,
            Screen::Billing => match self.dialog {
                Dialog::SwitchPerson => {
                    self.key_switch(k, m);
                    true
                }
                Dialog::UserMenu => {
                    self.key_menu(k);
                    true
                }
                Dialog::ChangePin => {
                    self.key_change_pin(k, m);
                    true
                }
                Dialog::None if self.qty_edit.is_some() => {
                    self.key_qty_edit(k, m);
                    true
                }
                Dialog::None => self.key_billing(k, m),
                Dialog::Qty => {
                    self.key_qty(k, m);
                    true
                }
                Dialog::Pay => {
                    self.key_pay(k, m);
                    true
                }
                Dialog::Held => {
                    self.key_held(k, m);
                    true
                }
                Dialog::Customer => {
                    self.key_customer(k, m);
                    true
                }
                Dialog::Discount => {
                    self.key_discount(k, m);
                    true
                }
                Dialog::About => true, // has had its keys above
                Dialog::Receipt => true, // has had its keys above
                Dialog::Bills => {
                    self.key_bills(k, m);
                    true
                }
                Dialog::Void => {
                    self.key_void(k, m);
                    true
                }
                Dialog::Return => {
                    self.key_return(k, m);
                    true
                }
                Dialog::ReturnConfirm => {
                    self.key_return_confirm(k, m);
                    true
                }
                Dialog::ReturnDone => {
                    self.key_return_done(k, m);
                    true
                }
                Dialog::NewGst => {
                    self.key_new_gst(k);
                    true
                }
                Dialog::Printer => {
                    self.key_printer(k, m);
                    true
                }
                Dialog::NoSale => {
                    self.key_no_sale(k, m);
                    true
                }
            },
        }
    }

    // ------------------------------------------------------------------ sign in

    fn key_sign_in(&mut self, k: Key, m: Mods) {
        let n = self.cashiers.len();
        match k {
            Key::Up => self.choose(-(self.columns() as isize)),
            Key::Down => self.choose(self.columns() as isize),
            Key::Left => self.choose(-1),
            Key::Right => self.choose(1),
            Key::Char(ref c) if !m.ctrl && digit(c).is_some() => {
                let d = digit(c).unwrap();
                if !self.pin_step || m.alt {
                    // the number on the row; the list may be on its second page
                    let i = self.cashier_sel / people::SIGN_IN_PAGE * people::SIGN_IN_PAGE + d as usize;
                    if (1..=people::SIGN_IN_PAGE as u32).contains(&d) && i <= n {
                        self.cashier_sel = i - 1;
                        self.pin_step = true;
                        self.pin.clear();
                        self.clear_msg();
                    }
                } else if self.pin.len() < self.pin_room() {
                    self.pin.push_str(c);
                    self.clear_msg();
                }
            }
            Key::Backspace => {
                self.pin.pop();
            }
            Key::Esc => {
                if self.pin.is_empty() {
                    self.pin_step = false;
                }
                self.pin.clear();
                self.clear_msg();
            }
            Key::Enter => {
                if !self.pin_step {
                    self.pin_step = n > 0;
                } else {
                    self.try_sign_in();
                }
            }
            _ => {}
        }
    }

    pub fn pick_cashier(&mut self, i: usize) {
        if i < self.cashiers.len() {
            self.cashier_sel = i;
            self.pin_step = true;
            self.pin.clear();
            self.clear_msg();
        }
    }

    // ------------------------------------------------------------------ open shift

    /// Value of each count row in minor units (notes: count x note; last row: coins amount).
    pub fn count_values(&self) -> Vec<i64> {
        let notes = self.cur.notes;
        self.counts
            .iter()
            .enumerate()
            .map(|(i, s)| {
                if i < notes.len() {
                    s.parse::<i64>().unwrap_or(0) * notes[i]
                } else {
                    self.cur.parse(s).unwrap_or(0)
                }
            })
            .collect()
    }

    pub fn opening_total(&self) -> i64 {
        self.count_values().iter().sum()
    }

    fn key_open_shift(&mut self, k: Key, m: Mods) {
        let rows = self.counts.len();
        let coins = self.count_sel == rows - 1;
        match k {
            Key::Tab | Key::Down => {
                self.count_sel = (self.count_sel + 1).min(rows - 1);
                self.count_fresh = true;
            }
            Key::BackTab | Key::Up => {
                self.count_sel = self.count_sel.saturating_sub(1);
                self.count_fresh = true;
            }
            Key::Enter => self.start_shift(false),
            Key::Esc => self.start_shift(true),
            Key::Backspace => {
                self.counts[self.count_sel].pop();
                self.count_fresh = false;
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                let mut next = if self.count_fresh { String::new() } else { self.counts[self.count_sel].clone() };
                next.push_str(c);
                let ok = if coins { self.cur.accepts_typing(&next) } else { next.len() <= 5 && next.chars().all(|c| c.is_ascii_digit()) };
                if ok {
                    self.counts[self.count_sel] = next;
                    self.count_fresh = false;
                }
            }
            _ => {}
        }
    }

    fn start_shift(&mut self, skipped: bool) {
        if self.stopped_taken_out() {
            return;
        }
        let opening = if skipped { 0 } else { self.opening_total() };
        let cashier_id = self.cashier.as_ref().map(|c| c.id).unwrap_or(0);
        let now = self.clock.now();
        match self.store.open_shift(Shift { id: String::new(), cashier_id, opened_at: now, opening_cash: opening, count_skipped: skipped }) {
            Ok(_) => self.go_billing(),
            Err(e) => {
                let (m, a) = err_msg(&e);
                self.set_msg(if m == Msg::DiskFull { m } else { Msg::WriteFailed }, a);
            }
        }
    }

    fn go_billing(&mut self) {
        self.screen = Screen::Billing;
        self.dialog = Dialog::None;
        self.clear_msg();
        if self.restored > 0 {
            self.show_toast(Toast::Msg(Msg::CartRestored, self.restored.to_string()));
            self.restored = 0;
        }
    }

    // ------------------------------------------------------------------ billing

    pub fn search_edited(&mut self, text: &str) {
        self.search = text.to_string();
        self.refresh_drop();
    }

    fn refresh_drop(&mut self) {
        let (weight, (_, q)) = (weight_prefix(&self.search), split_qty_prefix(&self.search));
        let q = q.trim();
        self.drop_near = false;
        // A pure number is probably a barcode being scanned: no list.
        if q.is_empty() || (q.len() >= 8 && q.chars().all(|c| c.is_ascii_digit())) {
            self.drop.clear();
            self.drop_total = 0;
        } else {
            let (mut rows, mut total) = if weight.is_some() { self.store.search_weighed(q, DROP_ROWS) } else { self.store.search_products(q, DROP_ROWS) };
            if total == 0 {
                (rows, total) = self.store.search_near(q, DROP_ROWS, weight.is_some());
                self.drop_near = total > 0;
            }
            self.drop = rows;
            self.drop_total = total;
        }
        self.drop_cur = 0;
    }

    pub fn drop_open(&self) -> bool {
        let (_, q) = split_qty_prefix(&self.search);
        let q = q.trim();
        // No list while a barcode is being scanned (a run of 8+ digits).
        self.search_focused() && !q.is_empty() && !(q.len() >= 8 && q.chars().all(|c| c.is_ascii_digit()))
    }

    /// The highlighted row of the list: what Enter adds.
    pub fn drop_row(&self) -> Option<usize> {
        (!self.drop_near && self.drop_cur < self.drop.len()).then_some(self.drop_cur)
    }

    fn set_search(&mut self, s: &str) {
        self.search = s.to_string();
        self.search_dirty = true;
        self.refresh_drop();
    }

    fn key_billing(&mut self, k: Key, m: Mods) -> bool {
        // Alt+digit never types into the search box at the till.
        if m.alt {
            return matches!(k, Key::Char(_));
        }
        if m.ctrl {
            if is_char(&k, "p") {
                self.reprint_last();
            } else if is_char(&k, "d") {
                self.drawer_key();
            }
            // Other Ctrl keys (copy/paste/select-all) go to the search box.
            return is_char(&k, "p") || is_char(&k, "d");
        }
        let searching = self.searching();
        match k {
            Key::F(1) | Key::F(2) => {
                self.clear_msg();
                true
            }
            Key::F(3) => {
                self.open_customer();
                true
            }
            Key::F(4) => {
                self.open_qty();
                true
            }
            Key::F(6) => {
                if self.bill.is_empty() {
                    self.show_toast(Toast::Msg(Msg::BillEmpty, String::new()));
                } else {
                    self.d_input = if self.bill.discount > 0 { self.cur.plain(self.bill.discount) } else { String::new() };
                    self.dialog = Dialog::Discount;
                    self.clear_msg();
                }
                true
            }
            Key::F(7) => {
                self.open_held();
                true
            }
            Key::F(8) => {
                self.hold_current(true);
                true
            }
            Key::F(9) => {
                self.open_bills();
                true
            }
            Key::F(10) => {
                self.open_pay();
                true
            }
            Key::F(12) => {
                self.open_close_shift();
                true
            }
            Key::F(_) => true,
            Key::Esc => {
                if searching {
                    self.set_search("");
                }
                true
            }
            Key::Enter => {
                if searching {
                    self.add_from_search();
                }
                true
            }
            Key::Up => {
                if self.drop_open() {
                    self.drop_cur = self.drop_cur.saturating_sub(1);
                } else {
                    self.cart_cur = self.cart_cur.saturating_sub(1);
                }
                true
            }
            Key::Down => {
                if self.drop_open() {
                    if self.drop_near {
                        self.drop_near = false;
                    } else if self.drop_cur + 1 < self.drop.len() {
                        self.drop_cur += 1;
                    }
                } else if self.cart_cur + 1 < self.bill.lines.len() {
                    self.cart_cur += 1;
                }
                true
            }
            Key::Delete if !searching => {
                if !self.bill.lines.is_empty() {
                    self.remove_line(self.cart_cur);
                }
                true
            }
            // Tab: edit the highlighted line's quantity in place. With the result list
            // showing, Tab keeps its old meaning (goes to the search box); an empty
            // cart: nothing happens.
            Key::Tab if !m.shift => {
                if self.drop_open() && !self.drop.is_empty() {
                    return false;
                }
                if !self.bill.lines.is_empty() {
                    self.start_qty_edit(self.cart_cur);
                }
                true
            }
            Key::Char(ref c) if !searching && (c == "+" || c == "-") && !self.bill.lines.is_empty() => {
                let l = &mut self.bill.lines[self.cart_cur];
                if c == "+" {
                    l.qty += MILLI;
                    self.flash_seq += 1;
                    self.flash_line = self.cart_cur;
                } else if l.qty > MILLI {
                    l.qty -= MILLI;
                }
                true
            }
            _ => false,
        }
    }

    fn add_from_search(&mut self) {
        let (qty, q) = split_qty_prefix(&self.search);
        let weight = weight_prefix(&self.search).map(|(w, _)| w);
        let q = q.trim().to_string();
        let product = if q.chars().all(|c| c.is_ascii_digit()) && q.len() >= 8 {
            match self.store.find_barcode(&q) {
                Some(p) => Some(p),
                None => {
                    self.show_toast(Toast::Msg(Msg::NoMatch, q.clone()));
                    None
                }
            }
        } else if let Some(i) = self.drop_row() {
            Some(self.drop[i].clone())
        } else if self.drop_near {
            // a scanner sends Enter by itself: what only comes near goes on no bill unseen
            self.show_toast(Toast::Msg(Msg::NearOnly, String::new()));
            None
        } else {
            self.show_toast(Toast::Msg(Msg::NoMatch, q.clone()));
            None
        };
        if let Some(p) = product {
            // The item as it is now: a quantity in a unit it had before is another weight.
            let (p, qty) = match weight {
                None => (p, qty),
                Some(w) => {
                    let p = self.store.product(p.id).unwrap_or(p);
                    match w.of(p.loose, p.unit) {
                        Ok(qty) => (p, qty),
                        Err(why) => {
                            self.show_toast(Toast::Msg(why, p.name));
                            return;
                        }
                    }
                }
            };
            if !p.loose && qty % MILLI != 0 {
                self.show_toast(Toast::Msg(Msg::WholeOnly, p.name.clone()));
                return;
            }
            // A part of a unit for a line that is in the unit of before would be another weight.
            let old = self.bill.lines.iter().find(|l| l.product_id == p.id);
            if old.is_some_and(|l| (weight.is_some() && !self.store.unit_still(p.id, p.unit)) || (l.loose != p.loose && qty % MILLI != 0)) {
                self.show_toast(Toast::Msg(Msg::UnitChanged, p.name));
                return;
            }
            // Never blocked: the goods are in the customer's hand (decision 3).
            if p.stock - self.qty_in_bill(p.id) < qty {
                self.show_toast(Toast::Msg(Msg::OutOfStock, p.name.clone()));
            }
            self.add_product(&p, qty);
            self.set_search("");
        }
    }

    /// Quantity of a product already on the bill (thousandths).
    pub fn qty_in_bill(&self, product_id: u32) -> i64 {
        self.bill.lines.iter().filter(|l| l.product_id == product_id).map(|l| l.qty).sum()
    }

    /// True if this line takes this till's stock figure below zero.
    pub fn line_below_zero(&self, i: usize) -> bool {
        let Some(l) = self.bill.lines.get(i) else { return false };
        match self.store.product(l.product_id) {
            Some(p) => p.stock - self.qty_in_bill(l.product_id) < 0,
            None => false,
        }
    }

    /// `qty` in thousandths. The price is copied onto the line here and never re-read.
    pub fn add_product(&mut self, p: &Product, qty: i64) {
        // The way and the price of one moment: `p` can be from a list that was read before a change.
        let (mode, now) = self.store.priced(&[p.id]);
        if self.bill.lines.is_empty() {
            // A bill keeps the shop's tax mode from its first line on.
            self.bill.mode = mode;
        }
        let p = now.first().and_then(Option::as_ref).unwrap_or(p);
        self.store.note_unit(p.id, p.unit, self.bill.lines.iter().all(|l| l.product_id != p.id));
        let i = self.bill.add(Line {
            product_id: p.id,
            name: p.name.clone(),
            code: p.code.clone(),
            qty,
            loose: p.loose,
            rate: p.rate,
            tax_bp: p.tax_bp,
            cost: p.cost,
        });
        self.cart_cur = i;
        self.flash_seq += 1;
        self.flash_line = i;
    }

    /// Saves the Animations choice (0 auto, 1 on, 2 off). Choosing again re-measures:
    /// a PC that auto turned off is tried again.
    pub fn save_motion_pref(&mut self, pref: u8) -> Result<(), StoreError> {
        let pref = pref.min(2);
        self.store.save_local_setting(MOTION_KEY, motion_to_str(pref))?;
        if pref != self.motion_pref {
            self.store.save_local_setting(MOTION_SLOW_KEY, "0")?;
            self.motion_slow_ms = 0;
        }
        self.motion_pref = pref;
        Ok(())
    }

    /// Auto mode measured slow drawing: motion stays off on this PC (kept across restarts).
    pub fn note_motion_slow(&mut self, ms: u32) {
        self.motion_slow_ms = ms.max(1);
        // best effort: if it cannot be kept it is simply measured again next start
        let _ = self.store.save_local_setting(MOTION_SLOW_KEY, &self.motion_slow_ms.to_string());
    }

    /// Mouse: click a dropdown row.
    pub fn pick_drop(&mut self, i: usize) {
        if i < self.drop.len() {
            (self.drop_cur, self.drop_near) = (i, false);
            self.add_from_search();
        }
    }

    fn remove_line(&mut self, i: usize) {
        if i < self.bill.lines.len() {
            self.bill.lines.remove(i);
            if self.cart_cur >= self.bill.lines.len() {
                self.cart_cur = self.bill.lines.len().saturating_sub(1);
            }
        }
    }

    fn hold_current(&mut self, toast: bool) -> bool {
        if self.bill.is_empty() {
            if toast {
                self.show_toast(Toast::Msg(Msg::NothingToHold, String::new()));
            }
            return false;
        }
        let at = self.clock.now();
        if let Err(e) = self.store.hold(at, self.bill.clone()) {
            let (m, a) = err_msg(&e);
            self.show_toast(Toast::Msg(if m == Msg::DiskFull { m } else { Msg::WriteFailed }, a));
            return false;
        }
        self.bill = Bill::default();
        self.saved_cart = Bill::default();
        self.cart_cur = 0;
        self.set_search("");
        if toast {
            self.show_toast(Toast::Msg(Msg::BillHeld, String::new()));
        }
        true
    }

    // ------------------------------------------------------------------ inline qty

    /// Starts the inline quantity edit on line `i`, the quantity selected.
    pub fn start_qty_edit(&mut self, i: usize) {
        if self.screen != Screen::Billing || self.dialog != Dialog::None {
            return;
        }
        if let Some(l) = self.bill.lines.get(i) {
            self.cart_cur = i;
            self.qty_edit = Some(QtyEdit { line: i, text: format_qty(l.qty), fresh: true, msg: QtyEditMsg::None });
        }
    }

    /// Takes the typed quantity onto the line. False (and the reason shown) if it is
    /// not a quantity this item can have; the edit then stays open.
    fn commit_qty_edit(&mut self) -> bool {
        let typed = self.qty_edit.as_ref().map_or(Err(None), |e| self.typed_qty(&e.text, e.line));
        let Some(e) = self.qty_edit.as_mut() else { return true };
        let Some(l) = self.bill.lines.get_mut(e.line) else {
            self.qty_edit = None;
            return true;
        };
        if let Err(Some(why)) = typed {
            (e.msg, e.fresh) = (QtyEditMsg::Weight, false);
            let name = l.name.clone();
            self.show_toast(Toast::Msg(why, name));
            return false;
        }
        match typed {
            Ok(q) => {
                l.qty = q;
                e.msg = QtyEditMsg::None;
                true
            }
            Err(_) => {
                (e.msg, e.fresh) = (no_quantity(&e.text, l.loose), false);
                false
            }
        }
    }

    /// `text` as the quantity of line `line`. Err(None): it is no quantity.
    fn typed_qty(&self, text: &str, line: usize) -> Result<i64, Option<Msg>> {
        let l = self.bill.lines.get(line).ok_or(None)?;
        // the line keeps what the item was when it was added, as for a typed decimal
        let unit = if l.loose && has_word(text) { self.store.product(l.product_id).and_then(|p| p.unit) } else { None };
        if l.loose && has_word(text) && !self.store.unit_still(l.product_id, unit) {
            return Err(Some(Msg::UnitChanged));
        }
        quantity(text, l.loose, unit)
    }

    fn key_qty_edit(&mut self, k: Key, m: Mods) {
        let n = self.bill.lines.len();
        let Some(line) = self.qty_edit.as_ref().map(|e| e.line) else { return };
        if line >= n {
            self.qty_edit = None;
            return;
        }
        match k {
            // the old value stays: nothing was changed on the line yet
            Key::Esc => self.qty_edit = None,
            Key::Enter | Key::Tab | Key::BackTab => {
                if self.commit_qty_edit() {
                    self.qty_edit = None;
                }
            }
            Key::Up | Key::Down => {
                if self.commit_qty_edit() {
                    let next = if k == Key::Up { line.saturating_sub(1) } else { (line + 1).min(n - 1) };
                    self.start_qty_edit(next);
                }
            }
            Key::Delete => {
                self.qty_edit = None;
                self.remove_line(line);
            }
            Key::Backspace => {
                let loose = self.bill.lines[line].loose;
                if let Some(e) = self.qty_edit.as_mut() {
                    if e.fresh {
                        e.text.clear();
                    } else {
                        e.text.pop();
                    }
                    e.fresh = false;
                    e.msg = typing_note(&e.text, loose);
                }
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                let loose = self.bill.lines[line].loose;
                if let Some(e) = self.qty_edit.as_mut() {
                    let base = if e.fresh { String::new() } else { e.text.clone() };
                    // A packet item's decimal point is typed and SHOWN refused (never a
                    // silently dropped key: "2.5" must not become 25); Enter keeps the edit.
                    if let Some(next) = grown(&base, c) {
                        e.msg = typing_note(&next, loose);
                        e.text = next;
                        e.fresh = false;
                    }
                }
            }
            // everything else (F keys, Alt+digit ...) waits until the edit is done
            _ => {}
        }
    }

    // ------------------------------------------------------------------ qty / rate

    fn open_qty(&mut self) {
        if self.bill.lines.is_empty() {
            self.show_toast(Toast::Msg(Msg::BillEmpty, String::new()));
            return;
        }
        let l = &self.bill.lines[self.cart_cur];
        self.q_qty = format_qty(l.qty);
        self.q_rate = self.cur.plain(l.rate);
        self.q_field = 0;
        self.q_fresh = true;
        self.dialog = Dialog::Qty;
        self.clear_msg();
    }

    /// Quantity (thousandths, 0 if not valid) and rate as currently typed.
    pub fn q_values(&self) -> (i64, i64) {
        let l = &self.bill.lines[self.cart_cur];
        (self.typed_qty(&self.q_qty, self.cart_cur).unwrap_or(0), self.cur.parse(&self.q_rate).unwrap_or(l.rate))
    }

    fn key_qty(&mut self, k: Key, m: Mods) {
        match k {
            Key::Esc => self.dialog = Dialog::None,
            Key::Tab | Key::BackTab => {
                self.q_field = 1 - self.q_field;
                self.q_fresh = true;
            }
            Key::Delete => {
                self.remove_line(self.cart_cur);
                self.dialog = Dialog::None;
            }
            Key::Backspace => {
                let f = if self.q_field == 0 { &mut self.q_qty } else { &mut self.q_rate };
                if self.q_fresh {
                    f.clear();
                } else {
                    f.pop();
                }
                self.q_fresh = false;
            }
            Key::Enter => {
                let (qty, rate) = self.q_values();
                if let Err(why) = self.typed_qty(&self.q_qty, self.cart_cur) {
                    let l = &self.bill.lines[self.cart_cur];
                    let (why, name) = (why.unwrap_or(no_quantity_msg(&self.q_qty, l.loose)), l.name.clone());
                    self.set_msg(why, &name);
                    return;
                }
                if self.cur.parse(&self.q_rate).is_none() || rate <= 0 {
                    self.set_msg(Msg::BadRate, "");
                    return;
                }
                let owner = self.cashier.as_ref().map(|c| c.role == Role::Owner).unwrap_or(false);
                let l = &self.bill.lines[self.cart_cur];
                if rate < l.cost && rate != l.rate && !owner {
                    self.set_msg(Msg::BelowCost, "");
                    return;
                }
                let l = &mut self.bill.lines[self.cart_cur];
                l.qty = qty;
                l.rate = rate;
                self.dialog = Dialog::None;
                self.clear_msg();
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                let base = if self.q_fresh { String::new() } else if self.q_field == 0 { self.q_qty.clone() } else { self.q_rate.clone() };
                let next = if self.q_field == 0 { grown(&base, c) } else { Some(format!("{base}{c}")).filter(|n| self.cur.accepts_typing(n)) };
                if let Some(next) = next {
                    if self.q_field == 0 {
                        self.q_qty = next
                    } else {
                        self.q_rate = next
                    }
                    self.q_fresh = false;
                    self.clear_msg();
                }
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------------ discount

    fn key_discount(&mut self, k: Key, m: Mods) {
        match k {
            Key::Esc => self.dialog = Dialog::None,
            Key::Backspace => {
                self.d_input.pop();
            }
            Key::Enter => {
                let d = if self.d_input.is_empty() { 0 } else { self.cur.parse(&self.d_input).unwrap_or(-1) };
                let gross = self.bill.totals().gross;
                if d < 0 || d > gross {
                    self.set_msg(Msg::DiscountTooBig, "");
                    return;
                }
                self.bill.discount = d;
                self.dialog = Dialog::None;
                self.clear_msg();
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                let next = format!("{}{c}", self.d_input);
                if self.cur.accepts_typing(&next) {
                    self.d_input = next;
                    self.clear_msg();
                }
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------------ another GST way

    /// This bill with today's rate, GST and cost of its products, in the shop's GST way. The quantities,
    /// the customer and the discount stay as they were typed. None: it has that way already.
    fn in_the_shops_way(&self) -> Option<Bill> {
        if self.bill.is_empty() || self.store.tax_mode() == self.bill.mode {
            return None;
        }
        let ids: Vec<u32> = self.bill.lines.iter().map(|l| l.product_id).collect();
        let (mode, now) = self.store.priced(&ids);
        let mut b = Bill { mode, ..self.bill.clone() };
        for (l, p) in b.lines.iter_mut().zip(now) {
            if let Some(p) = p {
                (l.rate, l.tax_bp, l.cost) = (p.rate, p.tax_bp, p.cost);
            }
        }
        Some(b)
    }

    /// The server books every bill in the shop's GST way of that moment, so a bill of another way would
    /// take one total from the customer and book another. As soon as the till knows of the new way, the
    /// open bill (also one that was just recalled, or was there at the start) stops here, with both
    /// totals. True: it was put on screen now.
    fn look_at_gst(&mut self) -> bool {
        let way = self.store.tax_mode();
        if matches!(self.screen, Screen::ShopSignIn | Screen::Setup) {
            self.gst_way = way; // the first link: nobody has known another
        }
        if self.screen != Screen::Billing {
            return false;
        }
        if way != self.gst_way {
            self.gst_way = way;
            self.refresh_drop();
            if self.bill.is_empty() {
                self.show_toast(Toast::Msg(Msg::GstChanged, String::new()));
            }
        }
        // what is being typed in another dialog comes first; none of them takes money for this bill
        if !matches!(self.dialog, Dialog::None | Dialog::Pay | Dialog::NewGst) || self.qty_edit.is_some() {
            return false;
        }
        let Some(b) = self.in_the_shops_way() else {
            if self.dialog == Dialog::NewGst {
                self.leave_new_gst();
            }
            return false;
        };
        if self.dialog == Dialog::NewGst && self.new_gst.as_ref() == Some(&b) {
            return false;
        }
        self.new_gst = Some(b);
        self.gst_cancel = false;
        self.p_splits.clear();
        self.p_input.clear();
        self.dialog = Dialog::NewGst;
        self.hide_toast();
        self.clear_msg();
        true
    }

    fn leave_new_gst(&mut self) {
        self.new_gst = None;
        self.gst_cancel = false;
        self.dialog = Dialog::None;
        self.clear_msg();
    }

    /// F5 and Del, not Enter: a barcode scanner sends Enter. What F5 takes is what is on screen:
    /// `look_at_gst` came before this key, and has shown any newer figure instead.
    fn key_new_gst(&mut self, k: Key) {
        match k {
            Key::F(5) => {
                if let Some(b) = self.new_gst.take() {
                    self.bill = b;
                }
                self.leave_new_gst();
            }
            Key::Delete if self.gst_cancel => {
                self.bill = Bill::default();
                self.cart_cur = 0;
                self.leave_new_gst();
            }
            Key::Delete => {
                self.gst_cancel = true;
                self.set_msg(Msg::CancelAgain, "");
            }
            _ => {
                self.gst_cancel = false;
                self.clear_msg();
            }
        }
    }

    // ------------------------------------------------------------------ payment

    fn open_pay(&mut self) {
        if self.bill.is_empty() {
            self.show_toast(Toast::Msg(Msg::BillEmpty, String::new()));
            return;
        }
        if let Some((m, a)) = self.bill_stop() {
            self.show_toast(Toast::Msg(m, a));
            return;
        }
        // A total below zero (0.3 x 10.05 with 3.02 off) is refused by the server, with the goods gone.
        if self.bill.totals().total < 0 {
            self.show_toast(Toast::Msg(Msg::BelowZero, String::new()));
            return;
        }
        self.p_method = Method::Cash;
        self.p_input.clear();
        self.p_fresh = true;
        self.p_splits.clear();
        self.dialog = Dialog::Pay;
        self.clear_msg();
    }

    /// A free bill: the goods go, no money comes. The panel only asks for Enter.
    pub fn p_nothing(&self) -> bool {
        self.bill.totals().total == 0
    }

    /// Amount still owed before the row being typed.
    pub fn p_left_before(&self) -> i64 {
        self.bill.totals().total - self.p_splits.iter().map(|s| s.1).sum::<i64>()
    }

    /// (amount taken by the current row, change to give, left after it)
    pub fn p_current(&self) -> (i64, i64, i64) {
        let left = self.p_left_before();
        let typed = self.cur.parse(&self.p_input);
        match (self.p_method, typed) {
            (_, None) => (left, 0, 0),
            (Method::Cash, Some(t)) => {
                let take = t.min(left);
                (take, (t - left).max(0), left - take)
            }
            (_, Some(t)) => (t, 0, left - t),
        }
    }

    /// What the payment panel's result block shows, read from [`Self::p_current`] (no
    /// figures of its own): change to give (cash handed over above what is left), a part
    /// payment (Enter keeps it as a split and asks for the rest), or nothing due.
    pub fn p_result(&self) -> PayResult {
        let (take, change, after) = self.p_current();
        if self.p_nothing() {
            PayResult::Nothing
        } else if self.p_method == Method::Cash && change > 0 {
            PayResult::Change { change, gave: take + change }
        } else if take > 0 && after > 0 {
            PayResult::Part { take, after }
        } else {
            PayResult::NoChange
        }
    }

    /// Round amounts a customer is likely to hand over: next ₹100, ₹500 and ₹2,000
    /// (scaled to the currency's minor unit). Distinct and above `left`.
    pub fn p_chips(&self) -> Vec<i64> {
        let left = self.p_left_before();
        let u = self.cur.unit();
        let mut v: Vec<i64> = vec![];
        for step in [100 * u, 500 * u, 2000 * u] {
            let c = (left + step - 1) / step * step;
            if c > left && !v.contains(&c) {
                v.push(c);
            }
        }
        v.truncate(2);
        v
    }

    fn select_method(&mut self, m: Method) {
        if self.p_nothing() {
            return;
        }
        if m == Method::Credit && self.bill.customer_id.is_none() {
            self.set_msg(Msg::CreditNeedsCustomer, "");
            return;
        }
        self.p_method = m;
        self.p_fresh = true;
        self.clear_msg();
    }

    fn commit_split(&mut self) -> bool {
        let (take, _, after) = self.p_current();
        if take <= 0 || after <= 0 {
            return false;
        }
        self.p_splits.push((self.p_method, take));
        self.p_input.clear();
        self.p_fresh = true;
        if self.p_method != Method::Cash {
            self.p_method = Method::Cash;
        }
        true
    }

    fn key_pay(&mut self, k: Key, m: Mods) {
        if self.p_nothing() && !matches!(k, Key::Esc | Key::Enter) {
            return;
        }
        if m.alt {
            if let Key::Char(ref c) = k {
                if let Some(d @ 1..=4) = digit(c) {
                    self.select_method(Method::from_index(d as i32 - 1));
                }
            }
            return;
        }
        match k {
            Key::Esc => {
                self.dialog = Dialog::None;
                self.clear_msg();
            }
            Key::Backspace => {
                self.p_input.pop();
                self.p_fresh = false;
            }
            Key::Char(ref c) if c == "+" => {
                self.commit_split();
            }
            Key::Char(ref c) if !m.ctrl => {
                let base = if self.p_fresh { String::new() } else { self.p_input.clone() };
                let next = format!("{base}{c}");
                if self.cur.accepts_typing(&next) {
                    self.p_input = next;
                    self.p_fresh = false;
                    self.clear_msg();
                }
            }
            Key::Enter => self.pay_enter(),
            _ => {}
        }
    }

    pub fn pay_chip(&mut self, amount: i64) {
        if self.p_nothing() {
            return;
        }
        self.p_input = self.cur.plain(amount);
        self.p_fresh = true;
        self.clear_msg();
    }

    pub fn pay_method_click(&mut self, i: usize) {
        self.select_method(Method::from_index(i as i32));
    }

    fn pay_enter(&mut self) {
        let (take, change, after) = self.p_current();
        if after < 0 {
            self.set_msg(Msg::MoreThanLeft, self.cur.format(self.p_left_before()));
            return;
        }
        let nothing = self.p_nothing();
        if take <= 0 && !nothing {
            return;
        }
        if after > 0 {
            // Part payment: keep it as a split and ask for the rest.
            self.commit_split();
            return;
        }
        if let Some((m, a)) = self.bill_stop() {
            self.set_msg(m, a);
            return;
        }
        let mut payments = self.p_splits.clone();
        if !nothing {
            payments.push((self.p_method, take));
        }
        let at = self.clock.now();
        // Save first: nothing is shown as saved (and nothing will print) until the bill,
        // its number and its waiting-list row are on this PC's disk.
        match self.store.save_bill(at, self.bill.clone(), payments, change) {
            Ok(saved) => {
                self.show_toast(Toast::Saved { number: saved.number.clone(), total: saved.totals.total, change });
                // Saved: now (and only now) the drawer and the receipt, off this thread.
                let cash = saved.payments.iter().any(|p| p.0 == Method::Cash && p.1 > 0);
                self.print_after_save(&saved.id, &saved.number, cash);
                self.last_saved = Some(saved);
                self.bill = Bill::default();
                self.saved_cart = Bill::default();
                self.dialog = Dialog::None;
                self.cart_cur = 0;
                self.set_search("");
                self.clear_msg();
            }
            Err(e) => {
                // The bill stays on screen and in the payment panel, with the real reason.
                let (m, a) = err_msg(&e);
                self.set_msg(m, a);
            }
        }
    }

    // ------------------------------------------------------------------ held bills

    fn open_held(&mut self) {
        if self.store.held().is_empty() {
            self.show_toast(Toast::Msg(Msg::NoHeld, String::new()));
            return;
        }
        self.h_cur = 0;
        self.h_confirm = false;
        self.dialog = Dialog::Held;
        self.clear_msg();
    }

    fn key_held(&mut self, k: Key, m: Mods) {
        let held = self.store.held();
        let n = held.len();
        if k != Key::Delete {
            self.h_confirm = false;
            if self.msg.0 == Msg::DelAgain {
                self.clear_msg();
            }
        }
        match k {
            Key::Esc => self.dialog = Dialog::None,
            Key::Up => self.h_cur = self.h_cur.saturating_sub(1),
            Key::Down if self.h_cur + 1 < n => self.h_cur += 1,
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if let Some(d @ 1..=9) = digit(c) {
                    if (d as usize) <= n {
                        self.h_cur = d as usize - 1;
                    }
                }
            }
            Key::Enter => self.recall(self.h_cur),
            Key::Delete => {
                if self.h_confirm {
                    if let Err(e) = self.store.delete_held(held[self.h_cur].id) {
                        let (_, a) = err_msg(&e);
                        self.set_msg(Msg::WriteFailed, a);
                        return;
                    }
                    self.h_confirm = false;
                    self.clear_msg();
                    if self.store.held().is_empty() {
                        self.dialog = Dialog::None;
                        self.show_toast(Toast::Msg(Msg::HeldDeleted, String::new()));
                    } else {
                        self.h_cur = self.h_cur.min(self.store.held().len() - 1);
                    }
                } else {
                    self.h_confirm = true;
                    self.set_msg(Msg::DelAgain, "");
                }
            }
            _ => {}
        }
    }

    pub fn recall(&mut self, i: usize) {
        let held = self.store.held();
        let Some(h) = held.get(i) else { return };
        let id = h.id;
        // Recalling while a bill is open holds that one first, so nothing is lost.
        if !self.bill.is_empty() && !self.hold_current(false) {
            return;
        }
        match self.store.take_held(id) {
            Ok(Some(h)) => {
                self.bill = h.bill;
                self.saved_cart = self.bill.clone();
                self.cart_cur = self.bill.lines.len().saturating_sub(1);
                self.dialog = Dialog::None;
                self.show_toast(Toast::Msg(Msg::Recalled, String::new()));
            }
            Ok(None) => {}
            Err(e) => {
                let (_, a) = err_msg(&e);
                self.set_msg(Msg::WriteFailed, a);
            }
        }
    }

    // ------------------------------------------------------------------ customer

    fn open_customer(&mut self) {
        self.c_query.clear();
        self.c_cur = 0;
        self.c_quick = false;
        self.c_field = 0;
        self.qa = Default::default();
        self.dialog = Dialog::Customer;
        self.clear_msg();
    }

    pub fn use_customer(&mut self, id: Option<u32>) {
        self.bill.customer_id = id;
        self.dialog = Dialog::None;
        self.clear_msg();
    }

    fn key_customer(&mut self, k: Key, m: Mods) {
        if m.ctrl && is_char(&k, "w") {
            self.use_customer(None);
            return;
        }
        if m.ctrl && is_char(&k, "r") {
            // Old dues are spread over open bills by the server: online only (decision 8).
            self.set_msg(Msg::DuesNeedInternet, "");
            return;
        }
        if m.ctrl && is_char(&k, "n") {
            self.c_quick = true;
            self.c_field = 0;
            if !self.c_query.trim().is_empty() && self.qa[0].is_empty() {
                self.qa[0] = self.c_query.trim().to_string();
            }
            return;
        }
        if self.c_quick {
            match k {
                Key::Esc => self.c_quick = false,
                Key::Tab => self.c_field = (self.c_field + 1) % 3,
                Key::BackTab => self.c_field = (self.c_field + 2) % 3,
                Key::Backspace => {
                    self.qa[self.c_field].pop();
                }
                Key::Enter => {
                    if self.qa[0].trim().is_empty() {
                        self.set_msg(Msg::NameNeeded, "");
                        return;
                    }
                    if self.stopped_taken_out() {
                        return;
                    }
                    let now = self.clock.now();
                    match self.store.add_customer(&self.qa[0], &self.qa[1], &self.qa[2], now) {
                        Ok(c) => self.use_customer(Some(c.id)),
                        Err(e) => {
                            let (_, a) = err_msg(&e);
                            self.set_msg(Msg::WriteFailed, a);
                        }
                    }
                }
                Key::Char(ref c) if !m.ctrl && !m.alt => {
                    let f = &mut self.qa[self.c_field];
                    if f.chars().count() < 40 {
                        f.push_str(c);
                    }
                    self.clear_msg();
                }
                _ => {}
            }
            return;
        }
        let rows = self.store.customers(&self.c_query);
        match k {
            Key::Esc => self.dialog = Dialog::None,
            Key::Up => self.c_cur = self.c_cur.saturating_sub(1),
            Key::Down if self.c_cur + 1 < rows.len() => self.c_cur += 1,
            Key::Backspace => {
                self.c_query.pop();
                self.c_cur = 0;
            }
            Key::Enter => {
                if let Some(c) = rows.get(self.c_cur) {
                    self.use_customer(Some(c.id));
                }
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if self.c_query.chars().count() < 40 {
                    self.c_query.push_str(c);
                    self.c_cur = 0;
                }
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------------ close shift

    fn open_close_shift(&mut self) {
        self.cs_counted.clear();
        self.cs_note.clear();
        self.cs_field = 0;
        self.screen = Screen::CloseShift;
        self.dialog = Dialog::None;
        self.clear_msg();
    }

    /// Per-method takings this shift (voided bills left out): [cash, upi, card, credit].
    pub fn by_method(&self) -> [i64; 4] {
        self.store.shift_takings().by_method
    }

    /// (sales total, bill count) for the open shift, voided bills left out.
    pub fn shift_figures(&self) -> (i64, usize) {
        self.store.shift_figures()
    }

    /// Opening cash + cash kept on this shift's bills - cash refunds (from saved bills).
    pub fn expected_cash(&self) -> i64 {
        self.store.expected_cash()
    }

    /// The open shift's figures for the close shift screen AND its printed summary (one
    /// place, so the slip always says what the screen says). None with no open shift.
    pub fn shift_summary(&self) -> Option<crate::receipt::ShiftSummary> {
        let shift = self.store.shift()?;
        let took = self.store.shift_takings();
        let (by, refunds) = (took.by_method, took.refunds);
        Some(crate::receipt::ShiftSummary {
            shop: self.store.shop(),
            counter: self.store.till_name(),
            cashier: self.cashier.as_ref().map(|c| c.name.clone()).unwrap_or_default(),
            opened_at: shift.opened_at,
            printed_at: self.clock.now(),
            bills: took.bills,
            returns: took.returns,
            expected: [self.expected_cash(), by[1] - refunds[1], by[2] - refunds[2], by[3] - refunds[3]],
            opening_cash: shift.opening_cash,
            cash_sales: by[0],
            cash_refunds: refunds[0],
            counted: self.cur.parse(&self.cs_counted),
            note: self.cs_note.clone(),
            sales: took.sales,
            refunds: refunds.iter().sum(),
            discounts: took.discounts,
            waiting: self.store.waiting().bills,
            held: self.store.held().len(),
        })
    }

    /// Ctrl+P on close shift: the summary slip, with what is on screen now.
    fn print_shift_summary(&mut self) {
        if !self.printer_set() {
            self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            return;
        }
        let Some(sum) = self.shift_summary() else { return };
        let rows = crate::receipt::shift_rows(&sum, &self.spool.words(), &self.cur);
        self.spool.slip("shift-summary", rows);
        self.show_toast(Toast::Msg(Msg::ShiftPrinting, String::new()));
    }

    fn key_close_shift(&mut self, k: Key, m: Mods) {
        match k {
            Key::Esc => self.go_billing(),
            Key::Tab | Key::BackTab => self.cs_field = 1 - self.cs_field,
            Key::F(10) => {
                let counted = self.cur.parse(&self.cs_counted).unwrap_or(self.expected_cash());
                let note = self.cs_note.clone();
                let now = self.clock.now();
                if let Err(e) = self.store.close_shift(counted, &note, now) {
                    let (_, a) = err_msg(&e);
                    self.show_toast(Toast::Msg(Msg::WriteFailed, a));
                    return;
                }
                self.cashier = None;
                self.bill = Bill::default();
                self.screen = Screen::SignIn;
                self.pin_step = false;
                self.show_toast(Toast::Msg(Msg::ShiftClosed, String::new()));
            }
            Key::F(1) => self.go_billing(),
            Key::Char(ref c) if m.ctrl && c.eq_ignore_ascii_case("p") => self.print_shift_summary(),
            Key::Backspace => {
                if self.cs_field == 0 {
                    self.cs_counted.pop();
                } else {
                    self.cs_note.pop();
                }
            }
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if self.cs_field == 0 {
                    let next = format!("{}{c}", self.cs_counted);
                    if self.cur.accepts_typing(&next) {
                        self.cs_counted = next;
                    }
                } else if self.cs_note.chars().count() < 120 {
                    self.cs_note.push_str(c);
                }
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------------ mouse

    /// Mouse clicks on things that are not keys (rows, chips, tiles).
    pub fn pick(&mut self, what: &str, i: usize) {
        // a receipt is only looked at: nothing under it is picked
        if self.dialog == Dialog::Receipt {
            return;
        }
        if self.screen == Screen::Blocked {
            return;
        }
        if !self.look_at_gst() {
            self.pick_inner(what, i);
            self.look_at_gst();
        }
        self.leave_if_gone();
        self.persist_cart();
    }

    fn pick_inner(&mut self, what: &str, i: usize) {
        self.hide_toast();
        match what {
            "cashier" => self.pick_cashier(i),
            "user" | "menu" | "switch" | "pin-field" | "person" | "person-set" | "person-del" => self.pick_person(what, i),
            "sync" | "sync-row" | "sync-again" => self.pick_centre(what, i),
            "si-field" if matches!(self.screen, Screen::ShopSignIn | Screen::TakeOut) => self.si_field = i.min(1),
            "count" => {
                if i < self.counts.len() {
                    self.count_sel = i;
                    self.count_fresh = true;
                }
            }
            // only while the list is on screen (never while paying: the bill is locked)
            "drop" if self.drop_open() => self.pick_drop(i),
            // (not while paying: the bill is locked, a click on a row does nothing)
            "line" => {
                if i < self.bill.lines.len() && self.dialog == Dialog::None {
                    if self.qty_edit.is_some() && !self.commit_qty_edit() {
                        return;
                    }
                    self.qty_edit = None;
                    self.cart_cur = i;
                }
            }
            // a click on a line's quantity: the same inline edit as Tab
            "line-qty" => {
                if i < self.bill.lines.len() && self.dialog == Dialog::None {
                    if self.qty_edit.is_some() && !self.commit_qty_edit() {
                        return;
                    }
                    self.start_qty_edit(i);
                }
            }
            "qty-field" => {
                self.q_field = i.min(1);
                self.q_fresh = true;
            }
            "method" => self.pay_method_click(i),
            "chip" => {
                if i == 0 {
                    let left = self.p_left_before();
                    self.pay_chip(left);
                } else if let Some(a) = self.p_chips().get(i - 1).copied() {
                    self.pay_chip(a);
                }
            }
            "split" => {
                self.commit_split();
            }
            "held" => self.recall(i),
            "customer" => {
                let rows = self.store.customers(&self.c_query);
                if let Some(c) = rows.get(i) {
                    self.use_customer(Some(c.id));
                }
            }
            "qa-field" => {
                self.c_quick = true;
                self.c_field = i.min(2);
            }
            "cs-field" => self.cs_field = i.min(1),
            "bill" if self.dialog == Dialog::Bills => {
                if i < self.b_rows.len() {
                    self.b_cur = i;
                    self.clear_msg();
                    self.open_return();
                }
            }
            "ret-line" | "ret-method" if self.dialog == Dialog::Return && self.r_stopped().is_some() => {}
            "ret-line" if self.dialog == Dialog::Return => {
                if self.r_left().get(i).copied().unwrap_or(0) > 0 {
                    self.r_cur = i;
                    self.r_fresh = true;
                }
            }
            "ret-method" if self.dialog == Dialog::Return => self.select_refund_method(Method::from_index(i as i32)),
            "void-field" if self.void_pin_stands() => self.v_field = i.min(1),
            "ns-field" if self.no_sale_pin_stands() => self.ns_field = i.min(1),
            // top bar: 0 printer icon (settings), 1 drawer icon (as Ctrl+D), 2 drive icon (backups)
            "device" if i == 2 => self.open_backups(),
            "bk-drive" if self.bk_pick && !self.bk_busy => self.bk_cur = i.min(self.bk_drives().saturating_sub(1)),
            "device" if self.screen == Screen::Billing && self.dialog == Dialog::None => {
                if i == 0 {
                    self.open_printer();
                } else {
                    self.drawer_key();
                }
            }
            "pf-field" if self.dialog == Dialog::Printer || self.screen == Screen::Setup => {
                if self.pform.fields().contains(&i) {
                    self.pform.field = i;
                }
            }
            // a click on a choice: field * 16 + option
            "pf-choice" if self.dialog == Dialog::Printer || self.screen == Screen::Setup => {
                let (field, opt) = (i / 16, i % 16);
                self.pform.field = field;
                match field {
                    pf::KIND => self.pform.kind = opt.min(3),
                    pf::NAME if opt < self.pform.printers.len() => self.pform.pick = opt,
                    pf::PAPER => self.pform.paper = opt.min(1),
                    pf::MODE => self.pform.mode = opt.min(1),
                    pf::DRAWER => self.pform.drawer = opt == 1,
                    pf::PIN => self.pform.pin = opt.min(1),
                    pf::MOTION => self.pform.motion = opt.min(2),
                    _ => {}
                }
                self.clear_msg();
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------------ bills on this PC (F9)

    fn open_bills(&mut self) {
        self.b_query.clear();
        self.load_bills();
        if self.b_rows.is_empty() {
            self.show_toast(Toast::Msg(Msg::NoBills, String::new()));
            return;
        }
        self.b_cur = self.b_cur.min(self.b_rows.len() - 1);
        self.dialog = Dialog::Bills;
        self.clear_msg();
        self.note_bill_cur();
    }

    /// The bills matching what is typed (the newest when nothing is), with their marks.
    fn load_bills(&mut self) {
        self.b_rows = self.store.find_bills(&self.b_query, 50);
        self.b_marks = self.b_rows.iter().map(|b| self.return_mark(b)).collect();
        self.b_cur = self.b_cur.min(self.b_rows.len().saturating_sub(1));
    }

    /// What has come back on a bill: nothing, part, or every unit (and the refunds).
    pub fn return_mark(&self, b: &SavedBill) -> ReturnMark {
        let before = self.store.returned_qty(&b.id);
        if before.iter().all(|q| *q <= 0) {
            return ReturnMark::default();
        }
        let sold: Vec<i64> = b.bill.lines.iter().map(|l| l.qty).collect();
        let all = left_to_return(&sold, &before).iter().all(|l| *l == 0);
        ReturnMark { kind: if all { 2 } else { 1 }, amount: self.store.returned_amount(&b.id) }
    }

    /// The cursor is on a voided bill: it is known on this PC, so say so at once.
    fn note_bill_cur(&mut self) {
        if self.msg.0 == Msg::None && self.b_rows.get(self.b_cur).map(|b| b.voided).unwrap_or(false) {
            self.set_msg(Msg::BillIsVoid, "");
        }
    }

    fn key_bills(&mut self, k: Key, m: Mods) {
        let n = self.b_rows.len();
        if !matches!(k, Key::Enter | Key::Delete) {
            self.clear_msg();
        }
        match k {
            // a typed number is cleared first, then the list closes
            Key::Esc if !self.b_query.is_empty() => {
                self.b_query.clear();
                self.b_cur = 0;
                self.load_bills();
            }
            Key::Esc => self.dialog = Dialog::None,
            Key::Up => self.b_cur = self.b_cur.saturating_sub(1),
            Key::Down if self.b_cur + 1 < n => self.b_cur += 1,
            Key::Enter => self.open_return(),
            Key::Delete => self.open_void(),
            Key::Char(ref c) if c == " " && !m.ctrl && !m.alt => self.open_receipt(),
            Key::Backspace => {
                if self.b_query.pop().is_some() {
                    self.b_cur = 0;
                    self.load_bills();
                }
            }
            Key::Char(ref c) if m.ctrl && c.eq_ignore_ascii_case("p") => {
                if let Some(b) = self.b_rows.get(self.b_cur).map(|b| b.id.clone()) {
                    self.reprint(&b);
                }
            }
            // the bill number, typed or scanned from the receipt
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if c.chars().all(|ch| ch.is_ascii_alphanumeric() || ch == '/' || ch == '-') && self.b_query.len() + c.len() <= 24 {
                    self.b_query.push_str(c);
                    self.b_cur = 0;
                    self.load_bills();
                }
            }
            _ => {}
        }
        if self.dialog == Dialog::Bills {
            self.note_bill_cur();
        }
    }

    /// Space: the bill's receipt as a picture, from what this PC saved. Nothing is printed.
    fn open_receipt(&mut self) {
        let Some((id, number)) = self.b_rows.get(self.b_cur).map(|b| (b.id.clone(), b.number.clone())) else { return };
        let Some(mut r) = self.store.bill_receipt(&id) else {
            self.show_toast(Toast::Msg(Msg::ReceiptUnreadable, number));
            return;
        };
        if items_missing(&r) {
            self.show_toast(Toast::Msg(Msg::ItemsUnreadable, number));
            return;
        }
        r.again = true;
        self.b_slip = Some(self.picture(&r));
        self.r_slip_seq = next_picture();
        self.b_slip_step = 0;
        self.dialog = Dialog::Receipt;
        self.clear_msg();
    }

    /// Did this key follow the one before it as fast as a scanner sends them? Only the real till knows.
    fn same_burst(&mut self) -> bool {
        let now = self.key_time.as_ref().map(|t| t());
        let before = std::mem::replace(&mut self.b_key, now);
        now.zip(before).is_some_and(|(n, b)| n.saturating_sub(b) < people::RUN)
    }

    /// `burst`: the key is part of a scanned code, and a space in it closes nothing.
    fn key_receipt(&mut self, k: Key, burst: bool) {
        match k {
            Key::Up => self.b_slip_step -= 1,
            Key::Down => self.b_slip_step += 1,
            Key::Esc => self.close_receipt(),
            Key::Char(ref c) if c == " " && !burst => {
                self.close_receipt();
                self.b_rest = true;
            }
            _ => {}
        }
    }

    fn close_receipt(&mut self) {
        self.b_slip = None;
        self.back_to_bills();
        self.clear_msg();
        self.note_bill_cur();
    }

    fn open_void(&mut self) {
        let Some(b) = self.b_rows.get(self.b_cur) else { return };
        if b.voided {
            self.set_msg(Msg::AlreadyVoid, "");
            return;
        }
        if self.taken_out().is_some() {
            self.stopped_taken_out();
            return;
        }
        if b.send != SendState::Waiting {
            self.set_msg(Msg::VoidNeedsInternet, "");
            return;
        }
        if !self.store.returned_qty(&b.id).iter().all(|q| *q == 0) {
            self.set_msg(Msg::HasReturns, "");
            return;
        }
        self.v_pin.clear();
        self.v_reason.clear();
        self.v_field = 0;
        self.forget_keys();
        self.dialog = Dialog::Void;
        self.clear_msg();
    }

    fn back_to_bills(&mut self) {
        self.load_bills();
        self.dialog = Dialog::Bills;
    }

    fn key_void(&mut self, k: Key, m: Mods) {
        if matches!(k, Key::Tab | Key::BackTab | Key::Enter) && !self.void_pin_stands() {
            return;
        }
        match k {
            Key::Esc => {
                self.back_to_bills();
                self.clear_msg();
            }
            Key::Tab | Key::BackTab => self.v_field = 1 - self.v_field,
            Key::Backspace => {
                if self.v_field == 0 {
                    self.v_pin.pop();
                } else {
                    self.v_reason.pop();
                }
            }
            Key::Enter => self.do_void(),
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if self.v_field == 0 {
                    if digit(c).is_some() && self.v_pin.len() < self.pin_room() {
                        self.v_pin.push_str(c);
                        if !self.staff.real && self.v_pin.len() == 4 {
                            self.v_field = 1;
                        }
                    }
                } else if self.v_reason.chars().count() < 80 {
                    self.v_reason.push_str(c);
                }
                self.clear_msg();
            }
            _ => {}
        }
    }

    fn do_void(&mut self) {
        let Some(b) = self.b_rows.get(self.b_cur).cloned() else { return };
        // the page was open already
        if self.stopped_taken_out() {
            return;
        }
        let pin = self.v_pin.clone();
        let Some(sup) = self.approval(&pin) else {
            self.v_pin.clear();
            self.v_field = 0;
            return;
        };
        if self.v_reason.trim().is_empty() {
            self.v_field = 1;
            self.set_msg(Msg::ReasonNeeded, "");
            return;
        }
        let now = self.clock.now();
        let reason = self.v_reason.trim().to_string();
        match self.store.void_bill(&b.id, &sup, &reason, now) {
            Ok(()) => {
                self.v_pin.clear();
                self.dialog = Dialog::None;
                self.clear_msg();
                self.show_toast(Toast::Msg(Msg::Voided, b.number));
            }
            Err(e) => {
                let (m, a) = err_msg(&e);
                self.set_msg(m, a);
            }
        }
    }

    // ------------------------------------------------------------------ return mode

    /// Why nothing is paid for this bill, as far as this PC's copy of the shop's bills knows.
    fn changed_in_copy(&self, bill_id: &str) -> Option<Msg> {
        changed(&crate::returned::in_copy(self.store.file()?, bill_id))
    }

    /// Enter on a bill in F9: return mode (the bill's lines with what is left on each).
    fn open_return(&mut self) {
        let Some(b) = self.b_rows.get(self.b_cur).cloned() else { return };
        if self.stopped_taken_out() {
            return;
        }
        if b.voided {
            self.set_msg(Msg::BillIsVoid, "");
            return;
        }
        if let Some(why) = self.changed_in_copy(&b.id) {
            self.set_msg(why, "");
            return;
        }
        let n = b.bill.lines.len();
        let mut before = self.store.returned_qty(&b.id);
        before.resize(n, 0);
        let sold: Vec<i64> = b.bill.lines.iter().map(|l| l.qty).collect();
        let left = left_to_return(&sold, &before);
        if left.iter().all(|l| *l == 0) {
            self.set_msg(Msg::AllReturned, "");
            return;
        }
        self.r_before = before;
        self.r_qty = vec![String::new(); n];
        self.r_units = self.store.sold_units(&b.id);
        self.r_cur = left.iter().position(|l| *l > 0).unwrap_or(0);
        self.r_fresh = true;
        self.r_method = first_refund(b.bill.customer_id.is_some());
        self.r_owed = b.bill.customer_id.and_then(|id| self.store.customer(id)).map_or(0, |c| c.owes.max(0));
        self.r_others = Elsewhere::default();
        self.r_ask = None;
        if self.net.as_ref().is_some_and(|n| n.online && n.linked && n.phase == crate::sync::Phase::Linked) {
            self.to_ask = Some(b.id.clone());
            self.r_ask = Some(std::time::Instant::now() + crate::returned::WAIT);
            self.net.iter_mut().for_each(|n| n.returned = None);
        }
        self.r_bill = Some(b);
        self.dialog = Dialog::Return;
        self.clear_msg();
    }

    /// The server has said what came back elsewhere on the bill that is being returned.
    fn look_at_returned(&mut self) {
        // not handed on yet: what is there answers an earlier question
        if self.r_ask.is_none() || self.to_ask.is_some() || !matches!(self.dialog, Dialog::Return | Dialog::ReturnConfirm) {
            return;
        }
        let Some(a) = self.net.as_ref().and_then(|n| n.returned.clone()) else { return };
        let Some(b) = self.r_bill.clone().filter(|b| b.id == a.bill_id) else { return };
        let others = a.others.unwrap_or_default();
        if a.ended {
            self.r_ask = None;
            if self.msg.0 == Msg::AskingShop {
                self.clear_msg();
            }
        } else if others == self.r_others {
            return;
        }
        self.r_others = others;
        self.read_returned(&b);
        if let Some((i, _)) = self.r_over() {
            // asked for already, or typed: the red line says it, and nothing has been paid yet
            (self.r_cur, self.r_fresh) = (i, true);
            self.dialog = Dialog::Return;
        }
        if let Some(why) = self.r_stopped() {
            self.stop_return(why);
        } else if self.r_left().iter().all(|l| *l == 0) {
            self.set_msg(Msg::AllReturned, "");
        }
    }

    /// As if the server had not answered to the end yet (pictures and tests).
    pub(crate) fn ask_again(&mut self) {
        self.r_ask = Some(std::time::Instant::now());
        self.to_ask = None;
    }

    /// The server was not heard, or not to the end, about the bill that is being returned: it may have been
    /// changed or cancelled there. A bill that the server does not have yet cannot be.
    pub fn r_not_checked(&self) -> bool {
        let there = self.r_bill.as_ref().is_some_and(|b| matches!(b.send, SendState::Sent | SendState::Unconfirmed));
        // the network part may not run at all: the till's own data knows of the shop
        let linked = self.net.as_ref().is_some_and(|n| n.linked) || self.store.has_shop();
        there && !self.r_others.checked && linked
    }

    /// The open question said "not checked", and since then the server has said all it was asked.
    pub fn r_checked(&self) -> bool {
        self.r_warned && self.r_others.checked
    }

    /// The till waits for Enter on the page of a return, or on the question before the pay-out.
    pub fn r_open(&self) -> bool {
        matches!(self.dialog, Dialog::Return | Dialog::ReturnConfirm)
    }

    /// What the question before the pay-out asks now. None: it is not there.
    pub fn r_question(&self) -> Option<i64> {
        (self.dialog == Dialog::ReturnConfirm).then(|| self.r_total())
    }

    /// Before each drawing: a question that opens or asks for another amount takes no Enter for a moment
    /// ([`READING`]), since the key was pressed for what stood there before.
    pub fn r_note_question(&mut self) {
        let now = self.r_question();
        self.r_warned = now.is_some() && (self.r_warned || self.r_not_checked());
        if now == self.r_drawn.map(|(_, amount, _)| amount) {
            return;
        }
        self.r_early = false;
        let first = self.r_drawn.map(|(first, _, _)| first);
        self.r_drawn = now.map(|amount| (first.unwrap_or(amount), amount, std::time::Instant::now() + READING));
    }

    /// How long the question still takes no Enter.
    pub fn r_reading(&self) -> std::time::Duration {
        self.r_drawn.map_or(std::time::Duration::ZERO, |(_, _, from)| from.saturating_duration_since(std::time::Instant::now()))
    }

    /// The amount that the open question asked first, when it asks for another one now.
    pub fn r_was(&self) -> Option<i64> {
        self.r_drawn.and_then(|(first, now, _)| (first != now).then_some(first))
    }

    /// What is back already: this PC's returns and those it was told of.
    fn read_returned(&mut self, b: &SavedBill) {
        self.r_before = self.store.returned_with(&b.id, &self.r_others.goods);
        self.r_before.resize(b.bill.lines.len(), 0);
    }

    /// Typed return quantity per line (thousandths; 0 where blank or not valid).
    pub fn r_values(&self) -> Vec<i64> {
        let Some(b) = &self.r_bill else { return vec![] };
        (0..b.bill.lines.len()).map(|i| self.r_typed(b, i).unwrap_or(0)).collect()
    }

    /// What is typed on a line, as its quantity. Err(None): it is no quantity.
    fn r_typed(&self, b: &SavedBill, i: usize) -> Result<i64, Option<Msg>> {
        quantity(self.r_qty.get(i).map_or("", String::as_str), b.bill.lines[i].loose, self.r_units.get(i).copied().flatten())
    }

    fn r_sold(&self) -> Vec<i64> {
        self.r_bill.as_ref().map(|b| b.bill.lines.iter().map(|l| l.qty).collect()).unwrap_or_default()
    }

    /// Still to come back per line (sold less returned before).
    pub fn r_left(&self) -> Vec<i64> {
        left_to_return(&self.r_sold(), &self.r_before)
    }

    /// The first line asking for more than is left on it (the red line), with what is left.
    /// The same rule the store refuses a save by.
    pub fn r_over(&self) -> Option<(usize, i64)> {
        over_limit(&self.r_sold(), &self.r_before, &self.r_values())
    }

    /// Refund per line for what is typed, worked out like the store does (0 on a line
    /// asking for more than is left: nothing is paid for it).
    pub fn r_refunds(&self) -> Vec<i64> {
        let Some(b) = &self.r_bill else { return vec![] };
        let want: Vec<i64> = self.r_values().iter().zip(self.r_left()).map(|(want, left)| if *want > left { 0 } else { *want }).collect();
        self.store.refund_of(b, &want, &self.r_others)
    }

    pub fn r_total(&self) -> i64 {
        self.r_refunds().iter().sum()
    }

    /// The refund on the customer's account: (off what they owe, kept as credit).
    pub fn r_account(&self) -> (i64, i64) {
        let given = match (&self.dialog, &self.last_return) {
            (Dialog::ReturnDone, Some(r)) => r.amount,
            _ => self.r_total(),
        };
        let off = given.min(self.r_owed);
        (off, given - off)
    }

    /// Why this bill takes no return here: it is another one on the server.
    pub fn r_stopped(&self) -> Option<Msg> {
        changed(&self.r_others)
    }

    /// Who the server has on the bill when that is not as here (outer None: it is): nobody, or their name, which is
    /// empty when it is not on this PC.
    pub fn r_holder(&self) -> Option<Option<&str>> {
        (self.r_others.named || self.r_others.other_customer).then_some(self.r_others.holder.as_deref())
    }

    /// Back to the bill's lines with the red line; what was typed is not returned, so it goes.
    fn stop_return(&mut self, why: Msg) {
        self.r_qty.iter_mut().for_each(String::clear);
        self.dialog = Dialog::Return;
        self.set_msg(why, "");
    }

    /// Pay out is allowed: something typed, every line within what is left.
    pub fn r_can_pay(&self) -> bool {
        self.r_stopped().is_none() && self.r_over().is_none() && self.r_values().iter().any(|q| *q > 0)
    }

    /// The drawer opens when this return is saved (cash out, a printer with the drawer).
    pub fn r_will_kick(&self) -> bool {
        let s = self.spool.settings();
        self.r_method == Method::Cash && s.is_set() && s.drawer_on_cash
    }

    /// Why the bill's money cannot go back that way.
    pub fn r_shut(&self, m: Method) -> Option<Shut> {
        refund_shut(m, self.r_bill.as_ref().and_then(|b| b.bill.customer_id).is_some())
    }

    fn select_refund_method(&mut self, m: Method) {
        if let Some(why) = self.r_shut(m) {
            self.set_msg(shut_msg(why), "");
            return;
        }
        self.r_method = m;
        self.clear_msg();
    }

    /// Moves the cursor to the next line (dir 1) or the one before (-1) with something
    /// left to return; lines that have all come back are passed over.
    fn r_move(&mut self, dir: i64) {
        let left = self.r_left();
        let mut i = self.r_cur as i64 + dir;
        while i >= 0 && (i as usize) < left.len() {
            if left[i as usize] > 0 {
                self.r_cur = i as usize;
                break;
            }
            i += dir;
        }
        self.r_fresh = true;
    }

    /// + / −: one unit more or less on the line, from 0 up to what is left.
    fn r_step(&mut self, dir: i64) {
        let Some(b) = &self.r_bill else { return };
        let i = self.r_cur;
        if i >= b.bill.lines.len() {
            return;
        }
        let left = self.r_left()[i];
        if left <= 0 {
            return;
        }
        let now = self.r_typed(b, i).unwrap_or(0);
        let next = (now + dir * MILLI).clamp(0, left);
        self.r_qty[i] = if next > 0 { format_qty(next) } else { String::new() };
        self.r_fresh = true;
        self.clear_msg();
    }

    fn key_return(&mut self, k: Key, m: Mods) {
        let Some(b) = self.r_bill.clone() else {
            self.dialog = Dialog::None;
            return;
        };
        // the page only says why, and Esc leaves it
        if self.r_stopped().is_some() && k != Key::Esc {
            return;
        }
        let n = b.bill.lines.len();
        if m.alt {
            if let Key::Char(ref c) = k {
                if let Some(d @ 1..=4) = digit(c) {
                    self.select_refund_method(Method::from_index(d as i32 - 1));
                }
            }
            return;
        }
        if m.ctrl && is_char(&k, "a") {
            // everything that is left on every line
            let left = self.r_left();
            for (i, l) in left.iter().enumerate().take(n) {
                self.r_qty[i] = if *l > 0 { format_qty(*l) } else { String::new() };
            }
            self.r_fresh = true;
            self.clear_msg();
            return;
        }
        match k {
            Key::Esc => {
                self.back_to_bills();
                self.clear_msg();
            }
            Key::Up | Key::BackTab => self.r_move(-1),
            Key::Down | Key::Tab => self.r_move(1),
            Key::Backspace => {
                if self.r_fresh {
                    self.r_qty[self.r_cur].clear();
                } else {
                    self.r_qty[self.r_cur].pop();
                }
                self.r_fresh = false;
                self.clear_msg();
            }
            Key::Enter => self.ask_pay_out(),
            Key::Char(ref c) if !m.ctrl && c == "+" => self.r_step(1),
            Key::Char(ref c) if !m.ctrl && (c == "-" || c == "\u{2212}") => self.r_step(-1),
            Key::Char(ref c) if !m.ctrl => {
                // a line that has all come back takes nothing
                if self.r_left().get(self.r_cur).copied().unwrap_or(0) <= 0 {
                    return;
                }
                let base = if self.r_fresh { String::new() } else { self.r_qty[self.r_cur].clone() };
                if let Some(next) = grown(&base, c) {
                    self.r_qty[self.r_cur] = next;
                    self.r_fresh = false;
                    self.clear_msg();
                }
            }
            _ => {}
        }
    }

    /// Enter in return mode: the confirm, unless a line is red or nothing is typed.
    fn ask_pay_out(&mut self) {
        let Some(b) = self.r_bill.clone() else { return };
        for (i, l) in b.bill.lines.iter().enumerate().filter(|(i, _)| !self.r_qty[*i].is_empty()) {
            if let Err(why) = self.r_typed(&b, i) {
                self.r_cur = i;
                self.set_msg(why.unwrap_or(no_quantity_msg(&self.r_qty[i], l.loose)), &l.name);
                return;
            }
        }
        if let Some((i, _)) = self.r_over() {
            // the red line already says why; nothing is paid out until it is fixed
            self.r_cur = i;
            self.r_fresh = true;
            return;
        }
        if !self.r_can_pay() {
            self.set_msg(Msg::NothingToReturn, "");
            return;
        }
        if self.r_ask.is_some_and(|until| std::time::Instant::now() < until) {
            self.set_msg(Msg::AskingShop, "");
            return;
        }
        self.clear_msg();
        self.dialog = Dialog::ReturnConfirm;
    }

    fn key_return_confirm(&mut self, k: Key, _m: Mods) {
        match k {
            // back with the quantities kept
            Key::Esc => {
                self.dialog = Dialog::Return;
                self.clear_msg();
            }
            Key::Enter => self.do_return(),
            _ => {}
        }
    }

    fn do_return(&mut self) {
        let Some(b) = self.r_bill.clone() else { return };
        // the page was open already: no money goes out
        if self.stopped_taken_out() {
            return;
        }
        // the copy may have heard of it since the page was opened
        if self.r_stopped().is_none() {
            if let Some(copy) = self.store.file().map(|s| crate::returned::in_copy(s, &b.id)).filter(Elsewhere::other_bill) {
                // what the server said came back elsewhere stays
                let Elsewhere { goods, given, checked, .. } = std::mem::take(&mut self.r_others);
                self.r_others = Elsewhere { goods, given, checked, ..copy };
            }
        }
        if let Some(why) = self.r_stopped() {
            self.stop_return(why);
            return;
        }
        let now = self.clock.now();
        let qty = self.r_values();
        match self.store.save_return_with(now, &b.id, &qty, self.r_method, &self.r_others) {
            Ok(r) => {
                // the drawer opens on the pay-out key, like a cash sale; the slip prints
                // only when asked (Ctrl P)
                self.r_kicked = r.method == Method::Cash && r.amount > 0 && self.r_will_kick();
                if self.r_kicked {
                    self.spool.kick();
                }
                self.r_slip = self.slip_picture(&r.id);
                self.r_slip_seq = next_picture();
                self.last_return = Some(r);
                self.dialog = Dialog::ReturnDone;
                self.clear_msg();
            }
            Err(StoreError::TooMuch(i, _)) => {
                // this PC's records moved under the screen: read them again, show the red line
                self.read_returned(&b);
                self.r_cur = i;
                self.r_fresh = true;
                self.dialog = Dialog::Return;
                self.clear_msg();
            }
            Err(e) => {
                // nothing was written (one transaction) and nothing paid out (the drawer
                // opens only after a save): the real reason, logged, the quantities kept
                log::warn!("return against bill {} not saved: {e:?}", b.number);
                self.set_msg(Msg::ReturnNotSaved, not_saved_reason(&e));
            }
        }
    }

    /// The saved return's slip, drawn as the printer gets it (the done screen's preview).
    fn slip_picture(&mut self, return_id: &str) -> Option<crate::raster::Bitmap> {
        let r = self.store.return_receipt(return_id)?;
        Some(self.picture(&r))
    }

    /// A receipt drawn with the printer's paper and words. Goes nowhere but the screen.
    fn picture(&mut self, r: &crate::receipt::Receipt) -> crate::raster::Bitmap {
        let words = self.spool.words();
        let paper = self.spool.settings().paper;
        let look = crate::printer::Look { words: &words, currency: &self.cur, tax_label: self.tax.label };
        let ts = self.ts.get_or_insert_with(crate::raster::Typesetter::new);
        crate::printer::receipt_picture(r, &look, paper, ts)
    }

    fn key_return_done(&mut self, k: Key, m: Mods) {
        match k {
            Key::Enter | Key::Esc => self.finish_return(),
            Key::F(9) => {
                self.finish_return();
                self.open_bills();
            }
            Key::Char(ref c) if m.ctrl && c.eq_ignore_ascii_case("p") => self.print_return_slip(),
            _ => {}
        }
    }

    fn finish_return(&mut self) {
        self.r_bill = None;
        self.r_slip = None;
        self.dialog = Dialog::None;
        self.clear_msg();
    }

    /// Ctrl P on the done screen: the return slip, once per press.
    fn print_return_slip(&mut self) {
        if !self.printer_set() {
            self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            return;
        }
        let Some(r) = self.last_return.clone() else { return };
        match self.store.return_receipt(&r.id) {
            Some(rc) => {
                self.spool.print(rc);
                self.show_toast(Toast::Msg(Msg::PrintingSlip, r.number));
            }
            None => self.show_toast(Toast::Msg(Msg::ReceiptUnreadable, r.number)),
        }
    }
}

/// Why something was not saved, in the store's own words.
pub(crate) fn not_saved_reason(e: &StoreError) -> String {
    match e {
        StoreError::DiskFull => "the disk is full".into(),
        StoreError::Db(why) => why.clone(),
        StoreError::NoShift => "no open shift".into(),
        StoreError::NotFound => "that bill is not on this PC".into(),
        StoreError::AlreadyVoided => "the bill is void".into(),
        StoreError::NothingToReturn => "nothing to return".into(),
        StoreError::RefundWay(_) => "the money cannot go back this way".into(),
        other => format!("{other:?}"),
    }
}

// ---------------------------------------------------------------------- printing

impl Till {
    /// The queue's latest state, copied in by the UI's timer. True if it changed.
    pub fn poll_print(&mut self) -> bool {
        let st = self.spool.status();
        if st.seq == self.print_status.seq {
            return false;
        }
        self.printer_bad = st.printer.is_some();
        self.drawer_bad = st.drawer.is_some();
        self.print_status = st;
        true
    }

    pub fn printer_set(&self) -> bool {
        self.spool.settings().is_set()
    }

    /// After a bill is saved: drawer (cash, if set) then the receipt. (A return opens the
    /// drawer in `do_return` and prints its slip only on Ctrl P.)
    fn print_after_save(&mut self, id: &str, number: &str, cash: bool) {
        let s = self.spool.settings();
        if !s.is_set() {
            return;
        }
        if cash && s.drawer_on_cash {
            self.spool.kick();
        }
        match self.store.bill_receipt(id) {
            Some(r) => {
                self.spool.print(r);
            }
            None => self.show_toast(Toast::Msg(Msg::ReceiptUnreadable, number.to_string())),
        }
    }

    /// Ctrl+P: the receipt that did not print, else the last bill again.
    fn reprint_last(&mut self) {
        if !self.printer_set() {
            self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            return;
        }
        if let Some(n) = self.spool.retry_failed() {
            self.show_toast(Toast::Msg(Msg::Reprinting, n));
            return;
        }
        let id = self.last_saved.as_ref().map(|b| b.id.clone()).or_else(|| self.store.recent_bills(1).first().map(|b| b.id.clone()));
        match id {
            Some(id) => self.reprint(&id),
            None => self.show_toast(Toast::Msg(Msg::NoBills, String::new())),
        }
    }

    /// Prints a saved bill again (a voided one shows VOIDED).
    fn reprint(&mut self, bill_id: &str) {
        if !self.printer_set() {
            self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            return;
        }
        match self.store.bill_receipt(bill_id) {
            Some(r) if items_missing(&r) => self.show_toast(Toast::Msg(Msg::ItemsUnreadable, r.number)),
            Some(mut r) => {
                r.again = true;
                let n = r.number.clone();
                self.spool.print(r);
                self.show_toast(Toast::Msg(Msg::Reprinting, n));
            }
            None => self.show_toast(Toast::Msg(Msg::ReceiptUnreadable, String::new())),
        }
    }

    /// Ctrl+D / the drawer icon: try the failed kick again, else "no sale".
    fn drawer_key(&mut self) {
        if !self.printer_set() {
            self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            return;
        }
        if self.print_status.drawer.is_some() {
            self.spool.kick();
            self.show_toast(Toast::Msg(Msg::DrawerRetry, String::new()));
            return;
        }
        self.ns_pin.clear();
        self.ns_reason.clear();
        self.ns_field = 0;
        self.forget_keys();
        self.dialog = Dialog::NoSale;
        self.clear_msg();
    }

    fn key_no_sale(&mut self, k: Key, m: Mods) {
        if matches!(k, Key::Tab | Key::BackTab | Key::Enter) && !self.no_sale_pin_stands() {
            return;
        }
        match k {
            Key::Esc => {
                self.ns_pin.clear();
                self.dialog = Dialog::None;
                self.clear_msg();
            }
            Key::Tab | Key::BackTab => self.ns_field = 1 - self.ns_field,
            Key::Backspace => {
                if self.ns_field == 0 {
                    self.ns_pin.pop();
                } else {
                    self.ns_reason.pop();
                }
            }
            Key::Enter => self.do_no_sale(),
            Key::Char(ref c) if !m.ctrl && !m.alt => {
                if self.ns_field == 0 {
                    if digit(c).is_some() && self.ns_pin.len() < self.pin_room() {
                        self.ns_pin.push_str(c);
                        if !self.staff.real && self.ns_pin.len() == 4 {
                            self.ns_field = 1;
                        }
                    }
                } else if self.ns_reason.chars().count() < 80 {
                    self.ns_reason.push_str(c);
                }
                self.clear_msg();
            }
            _ => {}
        }
    }

    fn do_no_sale(&mut self) {
        let pin = self.ns_pin.clone();
        let Some(sup) = self.approval(&pin) else {
            self.ns_pin.clear();
            self.ns_field = 0;
            return;
        };
        if self.ns_reason.trim().is_empty() {
            self.ns_field = 1;
            self.set_msg(Msg::NoSaleReason, "");
            return;
        }
        let who = self.cashier.as_ref().map(|c| c.id).unwrap_or(sup.id);
        let now = self.clock.now();
        // recorded first: the drawer opens only once the record is on disk
        match self.store.record_no_sale(now, who, sup.id, self.ns_reason.trim()) {
            Ok(()) => {
                self.spool.kick();
                self.ns_pin.clear();
                self.ns_reason.clear();
                self.dialog = Dialog::None;
                self.clear_msg();
                self.show_toast(Toast::Msg(Msg::NoSaleDone, String::new()));
            }
            Err(e) => {
                let (m, a) = err_msg(&e);
                self.set_msg(m, a);
            }
        }
    }

    fn load_printer_form(&mut self) {
        let (list, err) = match crate::transport::installed_printers() {
            Ok(v) => (v, String::new()),
            Err(f) => (vec![], f.detail),
        };
        self.pform = PrintForm::from_settings(&self.spool.settings(), list, err);
        self.pform.motion = self.motion_pref as usize;
    }

    fn open_printer(&mut self) {
        self.load_printer_form();
        self.dialog = Dialog::Printer;
        self.clear_msg();
    }

    fn close_printer(&mut self) {
        // a test with unsaved choices is undone
        self.spool.set_settings(self.store.print_settings());
        self.dialog = Dialog::None;
        self.clear_msg();
    }

    fn key_printer(&mut self, k: Key, m: Mods) {
        let fields = self.pform.fields();
        let at = fields.iter().position(|f| *f == self.pform.field).unwrap_or(0);
        let field = fields[at];
        let text = matches!(field, pf::HOST | pf::PORT | pf::FOLDER);
        match k {
            Key::Esc => self.close_printer(),
            Key::Tab | Key::Down => self.pform.field = fields[(at + 1) % fields.len()],
            Key::BackTab | Key::Up => self.pform.field = fields[(at + fields.len() - 1) % fields.len()],
            Key::Left | Key::Right if !text => {
                self.pform.step(field, k == Key::Right);
                self.clear_msg();
            }
            Key::Backspace if text => {
                match field {
                    pf::HOST => self.pform.host.pop(),
                    pf::PORT => self.pform.port.pop(),
                    _ => self.pform.folder.pop(),
                };
            }
            Key::Char(ref c) if text && !m.ctrl && !m.alt => {
                match field {
                    pf::HOST if self.pform.host.len() < 100 && !c.chars().any(char::is_whitespace) => self.pform.host.push_str(c),
                    pf::PORT if self.pform.port.len() < 5 && c.chars().all(|x| x.is_ascii_digit()) => self.pform.port.push_str(c),
                    pf::FOLDER if self.pform.folder.chars().count() < 260 => self.pform.folder.push_str(c),
                    _ => {}
                }
                self.clear_msg();
            }
            // F5: a test slip with the choices on screen (not saved yet)
            Key::F(5) => match self.pform.settings() {
                Ok(s) if s.is_set() => {
                    let paper = s.paper;
                    self.spool.set_settings(s);
                    let rows = crate::receipt::test_rows(&self.store.shop(), &self.spool.words(), &self.cur, paper);
                    self.setup_tested = self.spool.test(rows).map(|n| (self.spool.settings().target, n));
                    self.set_msg(Msg::TestSent, "");
                }
                Ok(_) => self.set_msg(Msg::NoPrinter, ""),
                Err((msg, f)) => {
                    self.pform.field = f;
                    self.set_msg(msg, "");
                }
            },
            Key::Enter => {
                if self.save_printer_form() {
                    self.dialog = Dialog::None;
                    self.clear_msg();
                    self.show_toast(Toast::Msg(Msg::PrinterSaved, String::new()));
                }
            }
            _ => {}
        }
    }

    /// Keeps the choices on screen; or says why not.
    fn save_printer_form(&mut self) -> bool {
        match self.pform.settings() {
            Ok(s) => match self.store.save_print_settings(&s).and_then(|()| self.save_motion_pref(self.pform.motion as u8)) {
                Ok(()) => {
                    self.spool.set_settings(s);
                    return true;
                }
                Err(e) => {
                    let (_, a) = err_msg(&e);
                    self.set_msg(Msg::WriteFailed, a);
                }
            },
            Err((msg, f)) => {
                self.pform.field = f;
                self.set_msg(msg, "");
            }
        }
        false
    }
}

fn shut_msg(why: Shut) -> Msg {
    match why {
        Shut::NeedsCustomer => Msg::CreditRefundNeedsCustomer,
        Shut::FromTheWebApp => Msg::RefundFromTheWebApp,
        Shut::NotYet => Msg::RefundNotYet,
    }
}

/// A store failure as a message code + its argument (the real reason, never hidden).
pub fn err_msg(e: &StoreError) -> (Msg, String) {
    match e {
        StoreError::DiskFull => (Msg::DiskFull, String::new()),
        StoreError::Db(why) => (Msg::SaveFailed, why.clone()),
        StoreError::Empty => (Msg::BillEmpty, String::new()),
        StoreError::NoShift => (Msg::SaveFailed, "no open shift".into()),
        StoreError::OtherGstWay => (Msg::GstChanged, String::new()),
        StoreError::Payments => (Msg::SaveFailed, "the payments do not add up to the bill total".into()),
        StoreError::NotFound => (Msg::SaveFailed, "that bill is not on this PC".into()),
        StoreError::AlreadyVoided => (Msg::AlreadyVoid, String::new()),
        StoreError::NotWaiting => (Msg::VoidNeedsInternet, String::new()),
        StoreError::HasReturns => (Msg::HasReturns, String::new()),
        StoreError::TooMuch(_, left) => (Msg::TooMuchReturn, format_qty(*left)),
        StoreError::NothingToReturn => (Msg::NothingToReturn, String::new()),
        StoreError::RefundWay(why) => (shut_msg(*why), String::new()),
    }
}

fn is_char(k: &Key, c: &str) -> bool {
    matches!(k, Key::Char(s) if s.eq_ignore_ascii_case(c))
}

fn digit(s: &str) -> Option<u32> {
    let mut it = s.chars();
    let c = it.next()?;
    if it.next().is_some() {
        return None;
    }
    c.to_digit(10)
}

/// "3*sun" -> (3000, "sun"); "0.5*onion" -> (500, "onion"); "sun" -> (1000, "sun").
/// The web's "*" quantity prefix, in thousandths. Whether the item may take a part
/// quantity is checked when it is added. "100g*onion" -> (1000, "onion"): what a weight comes to depends on the
/// item (`qty::Weight`).
pub fn split_qty_prefix(s: &str) -> (i64, &str) {
    if let Some((_, rest)) = weight_prefix(s) {
        return (MILLI, rest);
    }
    if let Some((n, rest)) = s.split_once('*') {
        if let Some(q) = parse_qty(n, true) {
            return (q, rest);
        }
    }
    (MILLI, s)
}

/// Why nothing is paid for a bill that is not the same on the server any more. Void comes first: such a
/// bill takes no return on the web either.
fn changed(there: &Elsewhere) -> Option<Msg> {
    match there {
        Elsewhere { voided: true, .. } => Some(Msg::VoidedElsewhere),
        Elsewhere { edited: true, .. } => Some(Msg::BillEdited),
        Elsewhere { named: true, .. } => Some(Msg::NamedElsewhere),
        Elsewhere { other_customer: true, .. } => Some(Msg::CustomerChanged),
        _ => None,
    }
}

/// The bill is there and its lines, or some of them, are not: a paper with the total and without the items would
/// look like the bill. (Each line's amount is rounded, their sum once more.)
fn items_missing(r: &crate::receipt::Receipt) -> bool {
    let sum: i64 = r.lines.iter().map(|l| l.amount).sum();
    r.lines.is_empty() || (sum - r.gross).abs() > r.lines.len() as i64
}

/// One number for each picture in the whole program: the screen keeps the last picture by it,
/// and a second till in the same program must not get the first one's.
fn next_picture() -> u64 {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
}

#[cfg(test)]
#[path = "gst_tests.rs"]
mod gst_tests;
#[cfg(test)]
#[path = "held_tests.rs"]
mod held_tests;
#[cfg(test)]
#[path = "grams_tests.rs"]
mod grams_tests;
#[cfg(test)]
#[path = "slip_tests.rs"]
mod slip_tests;
#[cfg(test)]
#[path = "return_tests.rs"]
mod return_tests;

#[cfg(test)]
#[path = "long_offline_tests.rs"]
mod long_offline_tests;
#[cfg(test)]
#[path = "receipt_tests.rs"]
mod receipt_tests;
#[cfg(test)]
#[path = "many_bills_tests.rs"]
mod many_bills_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clock::FixedClock;
    use crate::money::{GST, INR};
    use crate::store::MemoryStore;

    #[test]
    fn backup_screen_keys_and_the_strip_while_billing() {
        let ctrl_shift = Mods { ctrl: true, shift: true, ..Default::default() };
        let mut t = signed_in();
        t.key(ch("b"), ctrl_shift);
        assert_eq!(t.screen, Screen::Billing, "no backup here (screenshots, tests): nothing opens");
        let plan = |id: &str| Plan { at: 21 * 60 + 30, places: vec![crate::autobackup::Place::Usb(id.into())] };
        let none = BackupView { at: 21 * 60 + 30, ..Default::default() };
        t.set_backup(none.clone());
        assert_eq!(t.offline_view().banner, Banner::None);
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        t.key(ch("b"), ctrl_shift);
        assert_eq!((t.screen, t.bk_back), (Screen::Backups, Screen::Billing));
        press(&mut t, Key::F(5));
        assert!(t.bk_ask.is_empty(), "nowhere to back up to");
        press(&mut t, Key::F(3));
        assert_eq!(std::mem::take(&mut t.bk_ask), [BackupAsk::Drives]);
        press(&mut t, Key::F(10));
        assert!(t.bk_ask.is_empty() && !t.bk_busy, "no drive is listed yet");
        let drive = |r: &str| crate::usb::Drive { root: r.into(), name: String::new(), free: None };
        t.set_backup(BackupView { drives: Some(vec![drive("E:"), drive("F:")]), ..none.clone() });
        press(&mut t, Key::Down);
        press(&mut t, Key::Down);
        press(&mut t, Key::Enter);
        assert!(t.bk_ask.is_empty(), "a barcode scanner sends Enter");
        press(&mut t, Key::F(10));
        press(&mut t, Key::F(10));
        assert_eq!(std::mem::take(&mut t.bk_ask), [BackupAsk::Choose("F:".into())], "once");
        // refused: said, and still choosing
        assert_eq!(t.backup_chosen(Err(BackupFail::ReadOnly)), None);
        assert!(t.bk_pick && t.bk_error == Some(BackupFail::ReadOnly));
        press(&mut t, Key::F(10));
        t.bk_ask.clear();
        let id = "0f".repeat(16);
        // Esc while the drive is made ready: it is not kept, and the next choice is
        press(&mut t, Key::Esc);
        assert!(!t.bk_pick);
        press(&mut t, Key::F(3));
        press(&mut t, Key::F(10));
        assert!(!t.bk_ask.iter().any(|a| matches!(a, BackupAsk::Choose(_))), "the first one is not done yet");
        assert_eq!(t.backup_chosen(Ok(plan(&id))), None);
        assert!(t.bk_pick && Plan::load(&*t.store).places.is_empty());
        press(&mut t, Key::F(10));
        t.bk_ask.clear();
        assert_eq!(t.backup_chosen(Ok(plan(&id))), Some(plan(&id)));
        assert!(!t.bk_pick && t.bk_error.is_none());
        assert_eq!(Plan::load(&*t.store), plan(&id));
        // a try ends while the screen is open: the drive is read again
        t.set_backup(BackupView { chosen: true, running: true, ..none.clone() });
        press(&mut t, Key::F(5));
        assert!(t.bk_ask.is_empty(), "one is running");
        t.set_backup(BackupView { chosen: true, ended: 1, fail: Some(BackupFail::NoDrive), alarm: true, ..none.clone() });
        assert_eq!(std::mem::take(&mut t.bk_ask), [BackupAsk::Look]);
        // one that began and ended between two looks was never seen running
        t.set_backup(BackupView { chosen: true, ended: 2, fail: Some(BackupFail::NoDrive), alarm: true, ..none });
        assert_eq!(std::mem::take(&mut t.bk_ask), [BackupAsk::Look]);
        press(&mut t, Key::F(5));
        assert_eq!(std::mem::take(&mut t.bk_ask), [BackupAsk::Now]);
        press(&mut t, Key::Esc);
        assert_eq!((t.screen, t.bill.lines.len()), (Screen::Billing, 1), "back at the bill");
        assert_eq!(t.offline_view().banner, Banner::Backup);
        assert!(t.bill_stop().is_none(), "billing carries on");
    }

    #[test]
    fn shop_sign_in_hands_over_once_and_keeps_no_password() {
        use crate::sync::Phase;
        let mut t = till();
        t.set_net(NetView { phase: Phase::NeedSignIn, ready: true, ..Default::default() });
        assert_eq!(t.screen, Screen::ShopSignIn, "not linked: the shop sign-in comes first");
        for c in "owner@shop.in".chars() {
            press(&mut t, ch(&c.to_string()));
        }
        press(&mut t, Key::Enter);
        for c in "pw-123".chars() {
            press(&mut t, ch(&c.to_string()));
        }
        assert_eq!(t.si_password.len(), 6);
        press(&mut t, Key::Esc);
        assert_eq!(t.screen, Screen::ShopSignIn, "no way round the first link");
        press(&mut t, Key::Enter);
        assert_eq!(t.si_submit, Some(("owner@shop.in".into(), "pw-123".into())));
        assert!(t.si_password.is_empty(), "the screen's copy is cleared at once");
        t.si_submit = None;
        t.set_net(NetView { phase: Phase::SigningIn, ready: true, ..Default::default() });
        assert_eq!(t.screen, Screen::ShopSignIn);
        t.set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, ..Default::default() });
        assert_eq!((t.screen, t.setup), (Screen::Setup, Some(setup::Step::Data)), "linked: on with the first start");
        t.setup = None;
        t.screen = Screen::SignIn;
        // signed out later: billing carries on, F8 opens the sign-in, Esc goes back
        t.set_net(NetView { phase: Phase::SignedOut, ready: true, linked: true, ..Default::default() });
        assert_eq!(t.screen, Screen::SignIn);
        assert_eq!(t.offline_view().banner, Banner::SignedOut);
        press(&mut t, Key::F(8));
        assert_eq!(t.screen, Screen::ShopSignIn);
        press(&mut t, Key::Esc);
        assert_eq!(t.screen, Screen::SignIn);
    }

    #[test]
    fn a_save_wakes_the_sender() {
        let mut t = till();
        t.net = Some(NetView::default());
        t.note_outbox();
        t.wake = false;
        t.store.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: t.clock.now(), opening_cash: 0, count_skipped: false }).unwrap();
        t.note_outbox();
        assert!(t.wake);
    }

    fn till() -> Till {
        till_with_clock().0
    }
    fn till_with_clock() -> (Till, Rc<FixedClock>) {
        let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 12, 9, 2, 330)));
        (Till::new(Box::new(MemoryStore::sample()), clock.clone(), INR, GST), clock)
    }
    fn ch(s: &str) -> Key {
        Key::Char(s.into())
    }
    fn press(t: &mut Till, k: Key) -> bool {
        t.key(k, Mods::default())
    }
    fn typ(t: &mut Till, s: &str) {
        for c in s.chars() {
            if !press(t, ch(&c.to_string())) {
                // the search box would have typed it
                let mut q = t.search.clone();
                q.push(c);
                t.search_edited(&q);
            }
        }
    }
    fn signed_in() -> Till {
        signed_in_with(till())
    }
    fn signed_in_with(mut t: Till) -> Till {
        press(&mut t, ch("1"));
        typ(&mut t, "1111");
        press(&mut t, Key::Enter);
        assert_eq!(t.screen, Screen::OpenShift);
        press(&mut t, ch("2")); // 2 x ₹500
        press(&mut t, Key::Enter);
        assert_eq!(t.screen, Screen::Billing);
        t
    }

    #[test]
    fn wrong_pin_stays_on_sign_in() {
        let mut t = till();
        press(&mut t, ch("2"));
        typ(&mut t, "1111");
        press(&mut t, Key::Enter);
        assert_eq!(t.screen, Screen::SignIn);
        assert_eq!(t.msg.0, Msg::WrongPin);
        assert!(t.pin.is_empty());
    }

    #[test]
    fn opening_count_and_shift() {
        let t = signed_in();
        assert_eq!(t.store.shift().unwrap().opening_cash, 100_000);
    }

    #[test]
    fn search_add_qty_prefix_and_barcode() {
        let mut t = signed_in();
        typ(&mut t, "3*sun");
        assert!(t.drop_open());
        press(&mut t, Key::Down);
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines.len(), 1);
        assert_eq!(t.bill.lines[0].qty, 3 * MILLI);
        assert!(t.search.is_empty() && t.search_dirty);
        let bc = t.store.search_products("Toor dal 1", 1).0[0].barcode.clone();
        typ(&mut t, &bc);
        assert!(!t.drop_open() || t.drop.is_empty());
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines.len(), 2);
        assert_eq!(t.bill.lines[1].code, "DAL-TR1");
        // + and - on the selected line when the search box is empty
        press(&mut t, ch("+"));
        assert_eq!(t.bill.lines[1].qty, 2 * MILLI);
        press(&mut t, ch("-"));
        press(&mut t, ch("-"));
        assert_eq!(t.bill.lines[1].qty, MILLI);
        press(&mut t, Key::Delete);
        assert_eq!(t.bill.lines.len(), 1);
    }

    #[test]
    fn split_payment_cash_change() {
        let mut t = signed_in();
        typ(&mut t, "Wheat atta 5");
        press(&mut t, Key::Enter); // ₹285
        press(&mut t, Key::F(10));
        assert_eq!(t.dialog, Dialog::Pay);
        t.key(ch("2"), Mods { alt: true, ..Default::default() });
        assert_eq!(t.p_method, Method::Upi);
        typ(&mut t, "100");
        press(&mut t, ch("+"));
        assert_eq!(t.p_splits, vec![(Method::Upi, 10_000)]);
        assert_eq!(t.p_method, Method::Cash);
        typ(&mut t, "200");
        let (take, change, after) = t.p_current();
        assert_eq!((take, change, after), (18_500, 1_500, 0));
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::None);
        assert!(t.bill.is_empty());
        match &t.toast {
            Some(Toast::Saved { total, change, .. }) => assert_eq!((*total, *change), (28_500, 1_500)),
            other => panic!("{other:?}"),
        }
        assert_eq!(t.shift_figures(), (28_500, 1));
        assert_eq!(t.by_method(), [18_500, 10_000, 0, 0]);
    }

    /// The payment panel (F10) locks the bill: no key or click changes a line, the
    /// cursor, the held list or the search; Esc gives the bill back exactly as it was.
    #[test]
    fn paying_locks_the_bill_against_keys_and_clicks() {
        let mut t = signed_in();
        for q in ["sugar 1", "Tea powder 250", "Toor dal 1"] {
            typ(&mut t, q);
            press(&mut t, Key::Enter);
        }
        press(&mut t, Key::Up);
        typ(&mut t, "sun");
        let (bill, cur, search) = (t.bill.clone(), t.cart_cur, t.search.clone());
        assert_eq!(cur, 1);
        press(&mut t, Key::F(10));
        assert_eq!(t.dialog, Dialog::Pay);
        assert!(!t.drop_open(), "no result list while paying");
        for k in [Key::Delete, Key::Up, Key::Down, Key::Tab, Key::F(4), Key::F(6), Key::F(8), Key::F(3), Key::F(7), ch("-"), ch("x")] {
            assert!(press(&mut t, k.clone()), "{k:?} is the panel's, never the search box's");
            assert_eq!(t.dialog, Dialog::Pay, "{k:?} leaves the panel open");
        }
        t.key(ch("d"), Mods { ctrl: true, ..Default::default() });
        // clicks on a row, on a quantity, on the customer and hold buttons
        t.pick("line", 0);
        t.pick("line-qty", 2);
        t.pick("drop", 0);
        assert_eq!((t.dialog, t.qty_edit.is_none()), (Dialog::Pay, true));
        assert_eq!(t.bill, bill, "no line changed");
        assert_eq!(t.cart_cur, cur, "the cursor did not move");
        assert!(t.store.held().is_empty(), "nothing was held");
        assert_eq!(t.search, search);
        // Esc: back to the bill, everything as it was
        press(&mut t, Key::Esc);
        assert_eq!(t.dialog, Dialog::None);
        assert_eq!((t.bill.clone(), t.cart_cur, t.search.clone()), (bill.clone(), cur, search));
        assert!(t.search_focused() && t.drop_open(), "the search box and its list are back");
        // and the bill is editable again: a click on a row moves the cursor
        t.pick("line", 0);
        assert_eq!(t.cart_cur, 0);
    }

    /// Esc after a part payment: the bill is unchanged and nothing was saved; F10 starts
    /// the payment afresh.
    #[test]
    fn esc_from_payment_restores_the_bill_unchanged() {
        let mut t = signed_in();
        typ(&mut t, "Wheat atta 5");
        press(&mut t, Key::Enter);
        let bill = t.bill.clone();
        press(&mut t, Key::F(10));
        t.key(ch("2"), Mods { alt: true, ..Default::default() });
        typ(&mut t, "100");
        press(&mut t, Key::Enter); // part payment: kept as a split, asks for the rest
        assert_eq!(t.p_splits, vec![(Method::Upi, 10_000)]);
        assert_eq!(t.p_method, Method::Cash);
        press(&mut t, Key::Esc);
        assert_eq!(t.dialog, Dialog::None);
        assert_eq!(t.bill, bill);
        assert!(t.store.shift_bills().is_empty(), "nothing saved");
        press(&mut t, Key::F(10));
        assert!(t.p_splits.is_empty() && t.p_input.is_empty() && t.p_method == Method::Cash);
    }

    /// The result block: no change due, change to give, a part payment (and the split
    /// that follows), from the same figures as before.
    #[test]
    fn pay_result_no_change_change_due_and_part() {
        let mut t = signed_in();
        typ(&mut t, "Wheat atta 5");
        press(&mut t, Key::Enter); // ₹285
        press(&mut t, Key::F(10));
        assert_eq!(t.p_result(), PayResult::NoChange, "empty box: exact");
        typ(&mut t, "285");
        assert_eq!(t.p_result(), PayResult::NoChange);
        for _ in 0..3 {
            press(&mut t, Key::Backspace);
        }
        typ(&mut t, "500");
        assert_eq!(t.p_result(), PayResult::Change { change: 21_500, gave: 50_000 });
        for _ in 0..3 {
            press(&mut t, Key::Backspace);
        }
        typ(&mut t, "100");
        assert_eq!(t.p_result(), PayResult::Part { take: 10_000, after: 18_500 });
        // UPI below what is left is a part too; above it is refused, nothing due shown
        t.key(ch("2"), Mods { alt: true, ..Default::default() });
        typ(&mut t, "100");
        assert_eq!(t.p_result(), PayResult::Part { take: 10_000, after: 18_500 });
        press(&mut t, ch("+"));
        assert_eq!(t.p_left_before(), 18_500);
        assert_eq!(t.p_result(), PayResult::NoChange);
        t.key(ch("3"), Mods { alt: true, ..Default::default() });
        typ(&mut t, "200");
        assert_eq!(t.p_result(), PayResult::NoChange);
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::MoreThanLeft);
        assert_eq!(t.dialog, Dialog::Pay);
        // cash after the split: change against what is left
        t.key(ch("1"), Mods { alt: true, ..Default::default() });
        typ(&mut t, "200");
        assert_eq!(t.p_result(), PayResult::Change { change: 1_500, gave: 20_000 });
    }

    #[test]
    fn credit_needs_customer() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(10));
        t.key(ch("4"), Mods { alt: true, ..Default::default() });
        assert_eq!(t.p_method, Method::Cash);
        assert_eq!(t.msg.0, Msg::CreditNeedsCustomer);
    }

    #[test]
    fn hold_and_recall_keeps_both_bills() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(8));
        assert!(t.bill.is_empty());
        typ(&mut t, "Tea powder 250");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(7));
        assert_eq!(t.dialog, Dialog::Held);
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines[0].code, "SUG-1");
        assert_eq!(t.store.held().len(), 1);
        assert_eq!(t.store.held()[0].bill.lines[0].code, "TEA-250");
    }

    #[test]
    fn qty_dialog_and_below_cost() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(4));
        typ(&mut t, "3");
        press(&mut t, Key::Tab);
        typ(&mut t, "10");
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::BelowCost);
        press(&mut t, Key::Tab);
        press(&mut t, Key::Tab);
        typ(&mut t, "50");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::None);
        assert_eq!((t.bill.lines[0].qty, t.bill.lines[0].rate), (3 * MILLI, 5_000));
    }

    #[test]
    fn qty_prefix() {
        assert_eq!(split_qty_prefix("3*sun"), (3000, "sun"));
        assert_eq!(split_qty_prefix("0.5*onion"), (500, "onion"));
        assert_eq!(split_qty_prefix("1.250*rice"), (1250, "rice"));
        assert_eq!(split_qty_prefix("sun"), (1000, "sun"));
        assert_eq!(split_qty_prefix("x*sun"), (1000, "x*sun"));
    }

    fn on_bill(t: &Till) -> Vec<(String, i64)> {
        t.bill.lines.iter().map(|l| (l.name.clone(), l.qty)).collect()
    }

    /// "sunoil": a near match goes on the bill only when somebody picked it. A scanner sends Enter by itself.
    #[test]
    fn enter_adds_no_near_match_that_was_not_picked() {
        let five = |qty| vec![("Sunflower oil 5 L".to_string(), qty)];
        for (typed, qty) in [("sunoil5", MILLI), ("2*sunoil5", 2 * MILLI), ("SUNOIL5", MILLI)] {
            let mut t = signed_in();
            typ(&mut t, typed);
            assert_eq!((t.drop[0].name.as_str(), t.drop_total, t.drop_row()), ("Sunflower oil 5 L", 1, None));
            for _ in 0..3 {
                press(&mut t, Key::Enter);
                assert_eq!((on_bill(&t), t.search.as_str()), (vec![], typed));
                assert_eq!(t.toast, Some(Toast::Msg(Msg::NearOnly, String::new())));
            }
            press(&mut t, Key::Up);
            press(&mut t, Key::Enter);
            assert_eq!((on_bill(&t), t.drop_row()), (vec![], None), "Up picks none");
            press(&mut t, Key::Down);
            assert_eq!(t.drop_row(), Some(0));
            press(&mut t, Key::Enter);
            assert_eq!((on_bill(&t), t.search.as_str()), (five(qty), ""), "{typed}");
        }
        let mut t = signed_in();
        // the second row, then more is typed: nothing is picked any more
        typ(&mut t, "sunoil");
        press(&mut t, Key::Down);
        press(&mut t, Key::Down);
        assert_eq!(t.drop_row(), Some(1));
        typ(&mut t, "5");
        assert_eq!(t.drop_row(), None);
        press(&mut t, Key::Enter);
        assert!(t.bill.is_empty());
        // a click is a pick
        t.pick_drop(0);
        assert_eq!(on_bill(&t), five(MILLI));
        // what fits nothing
        typ(&mut t, "sunoyl");
        press(&mut t, Key::Enter);
        assert_eq!((on_bill(&t).len(), &t.toast), (1, &Some(Toast::Msg(Msg::NoMatch, "sunoyl".into()))));
    }

    /// What was found before: the first row is highlighted and Enter adds it, as it always was.
    #[test]
    fn enter_adds_the_first_of_every_other_search() {
        let mut t = signed_in();
        let all: Vec<_> = (1..=t.store.product_count() as u32).filter_map(|id| t.store.product(id)).collect();
        let mut typed: Vec<String> = all.iter().map(|p| p.code.clone()).collect();
        typed.extend(all.iter().flat_map(|p| p.name.split_whitespace()).flat_map(|w| {
            let w: Vec<char> = w.chars().collect();
            [w[..w.len().min(3)].iter().collect::<String>(), w[w.len() / 2..].iter().collect()]
        }));
        typed.sort();
        typed.dedup();
        assert!(typed.len() > 300, "{}", typed.len());
        for q in typed {
            let (first, total) = t.store.search_products(&q, 1);
            assert!(total > 0, "{q}");
            t.search_edited(&q);
            assert_eq!((t.drop_row(), t.drop[0].id), (Some(0), first[0].id), "{q}");
            press(&mut t, Key::Enter);
            assert_eq!((on_bill(&t), t.search.as_str()), (vec![(first[0].name.clone(), MILLI)], ""), "{q}");
            press(&mut t, Key::Delete);
        }
    }

    fn pay_cash_exact(t: &mut Till) {
        press(t, Key::F(10));
        press(t, Key::Enter);
    }

    #[test]
    fn loose_items_take_part_quantities_packets_do_not() {
        let mut t = signed_in();
        typ(&mut t, "0.5*tomato loose");
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines.len(), 1);
        assert_eq!((t.bill.lines[0].qty, t.bill.lines[0].amount()), (500, 2_263));
        typ(&mut t, "0.5*sugar 1");
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines.len(), 1, "a packet is not halved");
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::WholeOnly, _))));
        t.set_search("");
        // the qty dialog takes 1.250 for the loose line
        t.cart_cur = 0;
        press(&mut t, Key::F(4));
        typ(&mut t, "1.250");
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines[0].qty, 1250);
        pay_cash_exact(&mut t);
        assert!(t.bill.is_empty(), "{:?}", t.msg);
        assert_eq!(t.store.waiting().bills, 1);
    }

    #[test]
    fn cart_survives_a_restart_of_the_controller() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        // the cart is written after the key; a new controller on the same store finds it
        let store = std::mem::replace(&mut t.store, Box::new(MemoryStore::sample()));
        let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 12, 9, 5, 330)));
        let t2 = Till::new(store, clock, INR, GST);
        assert_eq!(t2.bill.lines.len(), 1);
        assert_eq!(t2.restored, 1);
    }

    #[test]
    fn stock_below_zero_is_marked_never_blocked() {
        let mut t = signed_in();
        typ(&mut t, "3*Sunrise cream");
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines.len(), 1);
        assert!(t.line_below_zero(0));
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::OutOfStock, _))));
        pay_cash_exact(&mut t);
        assert!(t.bill.is_empty());
    }

    #[test]
    fn void_needs_a_supervisor_and_a_reason() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        press(&mut t, Key::F(9));
        assert_eq!(t.dialog, Dialog::Bills);
        press(&mut t, Key::Delete);
        assert_eq!(t.dialog, Dialog::Void);
        typ(&mut t, "1111"); // a cashier, not a supervisor
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::NotSupervisor);
        typ(&mut t, "9999");
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::ReasonNeeded);
        typ(&mut t, "wrong item");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::None);
        assert!(matches!(&t.toast, Some(Toast::Msg(Msg::Voided, n)) if n == "C1/26-27/1"));
        assert_eq!(t.shift_figures(), (0, 0));
        assert_eq!(t.store.peek_bill_number(&t.clock.now()), "C1/26-27/2");
    }

    /// Sells `qty` sugar for cash, then opens F9 on the newest bill (return mode).
    fn sold_then_return_mode(t: &mut Till, item: &str) {
        typ(t, item);
        press(t, Key::Enter);
        pay_cash_exact(t);
        press(t, Key::F(9));
        press(t, Key::Enter);
        assert_eq!(t.dialog, Dialog::Return);
    }

    /// Enter (confirm), Enter (pay out): the done screen.
    fn pay_out(t: &mut Till) {
        press(t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm, "msg {:?}", t.msg);
        press(t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnDone, "msg {:?}", t.msg);
    }

    #[test]
    fn return_part_of_a_bill_refunds_cash() {
        let mut t = signed_in();
        typ(&mut t, "3*sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        let before = t.expected_cash();
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::Return);
        assert_eq!(t.r_left(), vec![3 * MILLI]);
        // more than is left: the line is red at once, Enter pays nothing out
        typ(&mut t, "5");
        assert_eq!(t.r_over(), Some((0, 3 * MILLI)));
        assert_eq!(t.r_total(), 0);
        assert!(!t.r_can_pay());
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::Return, "no confirm over the limit");
        assert_eq!(t.store.waiting().bills, 1, "nothing saved");
        press(&mut t, Key::Backspace);
        typ(&mut t, "1");
        assert_eq!(t.r_over(), None);
        assert_eq!(t.r_refunds(), vec![4_600]);
        // the confirm: Esc goes back with the quantity kept
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm);
        press(&mut t, Key::Esc);
        assert_eq!(t.dialog, Dialog::Return);
        assert_eq!(t.r_values(), vec![MILLI]);
        pay_out(&mut t);
        let r = t.last_return.clone().expect("saved");
        assert_eq!((r.number.as_str(), r.amount, r.method), ("C1/26-27/R1", 4_600, Method::Cash));
        assert!(t.r_slip.is_some(), "the slip preview is drawn");
        assert_eq!(t.expected_cash(), before - 4_600);
        assert_eq!(t.store.waiting().bills, 2, "the return waits behind its bill");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::None, "Enter: back to billing");
    }

    fn alt(t: &mut Till, c: &str) {
        t.key(ch(c), Mods { alt: true, ..Default::default() });
    }

    /// A discount of the whole bill: Enter saves it with no payment. Nothing else in the panel counts.
    #[test]
    fn a_free_bill_moves_the_goods_and_no_money() {
        let mut t = signed_in();
        typ(&mut t, "2*sugar 1");
        press(&mut t, Key::Enter);
        t.bill.discount = t.bill.totals().gross;
        assert_eq!(t.bill.totals().total, 0);
        let (pid, name) = (t.bill.lines[0].product_id, t.bill.lines[0].name.clone());
        let stock = |t: &Till| t.store.product(pid).unwrap().stock;
        let (had, cash, bills, waiting) = (stock(&t), t.expected_cash(), t.shift_figures(), t.store.waiting().bills);
        press(&mut t, Key::F(10));
        assert_eq!((&t.dialog, t.p_result()), (&Dialog::Pay, PayResult::Nothing));
        // cash typed or another way of paying would be money for nothing
        typ(&mut t, "500");
        alt(&mut t, "2");
        t.pay_chip(50_000);
        t.pay_method_click(3);
        press(&mut t, ch("+"));
        assert_eq!((t.p_result(), t.p_method, t.p_input.as_str(), t.p_splits.len(), t.msg.0), (PayResult::Nothing, Method::Cash, "", 0, Msg::None));
        // Esc: back to the bill, nothing saved
        press(&mut t, Key::Esc);
        assert_eq!((&t.dialog, t.bill.lines.len(), t.store.waiting().bills), (&Dialog::None, 1, waiting));
        press(&mut t, Key::F(10));
        press(&mut t, Key::Enter);
        let saved = t.last_saved.clone().expect("saved");
        assert_eq!((saved.totals.total, saved.payments.len(), saved.change), (0, 0, 0));
        assert_eq!((stock(&t), t.store.waiting().bills), (had - 2 * MILLI, waiting + 1));
        assert_eq!((t.expected_cash(), t.shift_figures()), (cash, (bills.0, bills.1 + 1)), "one more bill, no cash");
        let r = t.store.bill_receipt(&saved.id).unwrap();
        assert!(!r.took_cash() && r.fully_paid(), "the drawer stays shut");
        assert_eq!((r.total, r.lines[0].name.as_str()), (0, name.as_str()));
        // the goods come back: no money either
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        press(&mut t, ch("1"));
        press(&mut t, Key::Enter);
        press(&mut t, Key::Enter);
        assert_eq!(t.last_return.as_ref().map(|r| r.amount), Some(0));
        assert_eq!((stock(&t), t.expected_cash()), (had - MILLI, cash));
    }

    /// Goods that end in half a paisa and a discount of the whole: a paisa below zero, which the server
    /// refuses. It is not saved, and the cashier is told why.
    #[test]
    fn a_bill_below_zero_is_not_saved_and_says_why() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        let line = &mut t.bill.lines[0];
        (line.qty, line.rate, line.loose, line.tax_bp) = (300, 1_005, true, 0);
        t.bill.discount = 302;
        assert_eq!(t.bill.totals().total, -1);
        let waiting = t.store.outbox_mark();
        press(&mut t, Key::F(10));
        assert_eq!(t.toast, Some(Toast::Msg(Msg::BelowZero, String::new())));
        assert_eq!((&t.dialog, t.bill.lines.len(), t.store.outbox_mark()), (&Dialog::None, 1, waiting), "the bill stays, nothing is saved");
        // the store says no whatever the screen did
        let (now, bill) = (t.clock.now(), t.bill.clone());
        for pays in [vec![], vec![(Method::Cash, 0)], vec![(Method::Cash, -1)]] {
            assert_eq!(t.store.save_bill(now, bill.clone(), pays, 0), Err(StoreError::Payments));
        }
        // a smaller discount, and it goes on
        t.bill.discount = 301;
        press(&mut t, Key::F(10));
        assert_eq!(t.dialog, Dialog::Pay);
    }

    #[test]
    fn a_walk_in_gets_cash_and_nothing_else() {
        let mut t = signed_in();
        sold_then_return_mode(&mut t, "2*sugar 1");
        for (key, why) in [("2", Msg::RefundNotYet), ("3", Msg::RefundNotYet), ("4", Msg::CreditRefundNeedsCustomer)] {
            alt(&mut t, key);
            assert_eq!((t.r_method, t.msg.0), (Method::Cash, why), "Alt {key}");
        }
        alt(&mut t, "1");
        assert_eq!((t.r_method, t.msg.0), (Method::Cash, Msg::None));
        let (bill, now) = (t.r_bill.clone().unwrap().id, t.clock.now());
        // the store says no as well, whatever the screen did, and writes nothing
        let waiting = t.store.outbox_mark();
        for (m, why) in [(Method::Upi, Shut::NotYet), (Method::Card, Shut::NotYet), (Method::Credit, Shut::NeedsCustomer)] {
            assert_eq!(t.store.save_return(now, &bill, &[MILLI], m), Err(StoreError::RefundWay(why)));
        }
        assert_eq!((t.store.returned_qty(&bill), t.store.outbox_mark()), (vec![0], waiting));
        typ(&mut t, "1");
        pay_out(&mut t);
        assert_eq!(t.last_return.as_ref().map(|r| r.method), Some(Method::Cash));
    }

    #[test]
    fn a_named_customer_gets_credit_and_the_drawer_stays_shut() {
        let mut t = signed_in();
        let id = t.store.customers("")[0].id;
        typ(&mut t, "2*sugar 1");
        press(&mut t, Key::Enter);
        t.bill.customer_id = Some(id);
        pay_cash_exact(&mut t);
        let before = t.expected_cash();
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.r_method), (Dialog::Return, Method::Credit), "chosen at once");
        for key in ["1", "2", "3"] {
            alt(&mut t, key);
            assert_eq!((t.r_method, t.msg.0), (Method::Credit, Msg::RefundFromTheWebApp), "Alt {key}");
        }
        let (bill, now) = (t.r_bill.clone().unwrap().id, t.clock.now());
        for m in [Method::Cash, Method::Upi, Method::Card] {
            assert_eq!(t.store.save_return(now, &bill, &[MILLI], m), Err(StoreError::RefundWay(Shut::FromTheWebApp)));
        }
        assert_eq!(t.store.returned_qty(&bill), vec![0]);
        typ(&mut t, "1");
        assert!(!t.r_will_kick());
        pay_out(&mut t);
        assert_eq!(t.last_return.as_ref().map(|r| r.method), Some(Method::Credit));
        assert!(!t.r_kicked);
        assert_eq!(t.expected_cash(), before, "no cash left the drawer");
        // in words: off what they owe first (4,600 came back), and still so on the page after
        for (owed, said) in [(0, (0, 4_600)), (4_600, (4_600, 0)), (100_000, (4_600, 0)), (1_000, (1_000, 3_600))] {
            t.r_owed = owed;
            assert_eq!(t.r_account(), said, "{owed}");
        }
    }

    #[test]
    fn a_second_return_on_the_same_bill_counts_the_first() {
        let mut t = signed_in();
        sold_then_return_mode(&mut t, "3*sugar 1");
        typ(&mut t, "1");
        pay_out(&mut t);
        press(&mut t, Key::Enter);
        // the bill again: 1 of 3 back, 2 left
        press(&mut t, Key::F(9));
        assert_eq!(t.b_marks[0], ReturnMark { kind: 1, amount: 4_600 }, "part returned");
        press(&mut t, Key::Enter);
        assert_eq!(t.r_before, vec![MILLI]);
        assert_eq!(t.r_left(), vec![2 * MILLI]);
        typ(&mut t, "3");
        assert_eq!(t.r_over(), Some((0, 2 * MILLI)), "3 is more than the 2 left");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::Return);
        // − brings it back to what is left; + never goes above it
        t.key(ch("-"), Mods::default());
        assert_eq!(t.r_qty[0], "2");
        t.key(ch("+"), Mods::default());
        assert_eq!(t.r_qty[0], "2");
        assert_eq!(t.r_over(), None);
        pay_out(&mut t);
        assert_eq!(t.last_return.as_ref().map(|r| r.number.as_str()), Some("C1/26-27/R2"));
        assert_eq!(t.store.returned_qty(&t.last_return.as_ref().unwrap().bill_id), vec![3 * MILLI]);
    }

    #[test]
    fn a_fully_returned_bill_takes_no_more() {
        let mut t = signed_in();
        typ(&mut t, "2*sugar 1");
        press(&mut t, Key::Enter);
        typ(&mut t, "tea powder 250");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        ctrl(&mut t, "a");
        assert_eq!(t.r_values(), t.r_left(), "Ctrl A: everything left");
        let total = t.r_total();
        pay_out(&mut t);
        assert_eq!(t.last_return.as_ref().map(|r| r.amount), Some(total));
        let bill_id = t.last_return.as_ref().unwrap().bill_id.clone();
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(9));
        assert_eq!(t.b_marks[0], ReturnMark { kind: 2, amount: total }, "returned");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::Bills, "nothing left to open");
        assert_eq!(t.msg.0, Msg::AllReturned);
        // the store refuses it too, whatever the screen did
        let now = t.clock.now();
        assert_eq!(t.store.save_return(now, &bill_id, &[MILLI, 0], Method::Cash), Err(StoreError::TooMuch(0, 0)));
    }

    #[test]
    fn a_voided_bill_is_refused_on_sight() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        typ(&mut t, "2*sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        // void the newest
        press(&mut t, Key::F(9));
        press(&mut t, Key::Delete);
        typ(&mut t, "9999");
        typ(&mut t, "wrong");
        press(&mut t, Key::Enter);
        assert!(matches!(&t.toast, Some(Toast::Msg(Msg::Voided, _))));
        // F9 opens on it: the refusal shows before Enter
        press(&mut t, Key::F(9));
        assert!(t.b_rows[0].voided);
        assert_eq!(t.msg.0, Msg::BillIsVoid, "said at once");
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.msg.0), (Dialog::Bills, Msg::BillIsVoid));
        press(&mut t, Key::Down);
        assert_eq!(t.msg.0, Msg::None, "the bill below is not void");
        press(&mut t, Key::Up);
        assert_eq!(t.msg.0, Msg::BillIsVoid);
        let id = t.b_rows[0].id.clone();
        let now = t.clock.now();
        assert_eq!(t.store.save_return(now, &id, &[MILLI], Method::Cash), Err(StoreError::AlreadyVoided));
    }

    #[test]
    fn a_typed_bill_number_finds_the_bill() {
        let mut t = signed_in();
        for _ in 0..3 {
            typ(&mut t, "sugar 1");
            press(&mut t, Key::Enter);
            pay_cash_exact(&mut t);
        }
        press(&mut t, Key::F(9));
        assert_eq!(t.b_rows.len(), 3);
        typ(&mut t, "2");
        assert_eq!(t.b_rows.iter().map(|b| b.number.as_str()).collect::<Vec<_>>(), vec!["C1/26-27/2"]);
        press(&mut t, Key::Backspace);
        assert_eq!(t.b_rows.len(), 3);
        typ(&mut t, "c1/26-27/1");
        assert_eq!(t.b_rows.len(), 1);
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::Return);
        assert_eq!(t.r_bill.as_ref().map(|b| b.number.as_str()), Some("C1/26-27/1"));
    }

    #[test]
    fn locked_lines_take_no_typing_and_the_cursor_passes_them() {
        let mut t = signed_in();
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        typ(&mut t, "tea powder 250");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        typ(&mut t, "1");
        pay_out(&mut t);
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        assert_eq!(t.r_cur, 1, "starts on the first line with something left");
        press(&mut t, Key::Up);
        assert_eq!(t.r_cur, 1, "the line that is all back is passed over");
        t.r_cur = 0;
        typ(&mut t, "1");
        assert_eq!(t.r_qty[0], "", "a locked line takes nothing");
    }

    #[test]
    fn a_cash_return_opens_the_drawer_and_prints_only_on_ctrl_p() {
        let fake = crate::fakeprinter::FakePrinter::start(crate::fakeprinter::Behaviour::Normal);
        let mut t = signed_in();
        typ(&mut t, "2*sugar 1");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(10));
        t.key(ch("2"), Mods { alt: true, ..Default::default() }); // UPI: no drawer, no printer yet
        press(&mut t, Key::Enter);
        set_tcp(&mut t, fake.port(), crate::printer::Mode::Raster);
        press(&mut t, Key::F(9));
        press(&mut t, Key::Enter);
        typ(&mut t, "1");
        assert!(t.r_will_kick());
        pay_out(&mut t);
        assert!(t.r_kicked);
        settle(&mut t);
        let jobs = fake.wait_jobs(1);
        std::thread::sleep(std::time::Duration::from_millis(150));
        assert_eq!(fake.jobs().len(), 1, "the drawer only: no slip unless asked");
        assert_eq!(jobs[0], crate::printer::DRAWER_KICK_PIN2.to_vec());
        ctrl(&mut t, "p");
        assert!(matches!(&t.toast, Some(Toast::Msg(Msg::PrintingSlip, n)) if n == "C1/26-27/R1"));
        settle(&mut t);
        let jobs = fake.wait_jobs(2);
        assert_eq!(&jobs[1][..5], &[0x1B, 0x40, 0x1D, 0x76, 0x30], "the slip, as a picture");
    }

    #[test]
    fn a_failed_return_save_says_why_and_keeps_the_quantities() {
        let mut t = signed_in();
        sold_then_return_mode(&mut t, "sugar 1");
        typ(&mut t, "1");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm);
        // the shift is gone under the screen (closed elsewhere): the store refuses
        t.store.close_shift(0, "", t.clock.now()).unwrap();
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::ReturnConfirm, "still asking");
        assert_eq!(t.msg, (Msg::ReturnNotSaved, "no open shift".to_string()));
        assert_eq!(t.r_values(), vec![MILLI]);
        assert!(t.last_return.is_none());
    }

    #[test]
    fn offline_limits_and_clock_rules() {
        let (t, clock) = till_with_clock();
        let mut t = signed_in_with(t);
        // installed 08:00 today: no banner yet
        assert_eq!(t.offline_view().banner, Banner::None);
        // 25 hours without reaching the server: banner, billing carries on
        clock.set(Stamp::civil(2026, 12, 13, 9, 2, 330));
        assert_eq!(t.offline_view().banner, Banner::Offline24);
        assert_eq!(t.bill_stop(), None);
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        assert!(t.bill.is_empty());
        // clock moved back 1 hour: warning only
        clock.advance_minutes(-60);
        assert_eq!(t.offline_view().banner, Banner::ClockWarn);
        // 7 hours back: new bills stopped, waiting bills untouched, never renumbered
        clock.advance_minutes(-6 * 60);
        assert_eq!(t.offline_view().banner, Banner::ClockStop);
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(10));
        assert_eq!(t.dialog, Dialog::None);
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::ClockBehind, _))));
        assert_eq!(t.store.waiting().bills, 1);
        // 30 days after install (default plan): hard stop with the day count
        clock.set(Stamp::civil(2027, 1, 11, 9, 0, 330));
        assert_eq!(t.offline_view().banner, Banner::HardStop);
        assert_eq!(t.bill_stop(), Some((Msg::OfflineTooLong, "30".into())));
        // a week after install: still billing on the default 30-day plan
        clock.set(Stamp::civil(2026, 12, 19, 9, 0, 330));
        assert_eq!(t.offline_view().banner, Banner::Offline24);
    }

    /// A line that needs the owner hides the one that counts the days: then it has to say them itself, or the stop
    /// comes without a word before it.
    #[test]
    fn the_stop_after_the_days_is_never_a_surprise() {
        let net = |phase| NetView { online: false, ready: true, linked: true, phase, ..Default::default() };
        use crate::sync::Phase::{Linked, SignedOut};
        let start = Stamp::civil(2026, 12, 12, 9, 2, 330);
        let dir = std::env::temp_dir().join(format!("till-days-said-{}", std::process::id()));
        let src = crate::synccheck::key_source(&dir);
        for (what, line) in [("refused", Banner::Refused), ("signed out", Banner::SignedOut), ("gst waits", Banner::GstWaits)] {
            // the fault is there from the first day, or comes on day 25
            for comes in [0, 25] {
                let _ = std::fs::remove_dir_all(&dir);
                let clock = Rc::new(FixedClock::at(start));
                let mut t = Till::new(Box::new(crate::secure::open_till_store(&dir, &src, start.unix).unwrap()), clock.clone(), INR, GST);
                let mut link = crate::secure::open_till_store(&dir, &src, start.unix).unwrap();
                link.server_time_is(start.unix, start.unix).unwrap();
                t.store.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: start, opening_cash: 0, count_skipped: false }).unwrap();
                let p = t.store.search_products("sugar", 1).0.remove(0);
                let bill = Bill { lines: vec![Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: 0 }], discount: 0, customer_id: None, mode: t.store.tax_mode() };
                let total = bill.totals().total;
                t.store.save_bill(start, bill, vec![(Method::Cash, total)], 0).unwrap();
                t.set_net(net(Linked));
                for day in 0..=30 {
                    clock.set(Stamp::from_unix(start.unix + day * 86_400 + 60, 330));
                    if day == comes {
                        match what {
                            "refused" => assert_eq!(link.conn().execute("UPDATE outbox SET state = 'refused', code = 'X' WHERE kind = 'sale'", []).unwrap(), 1),
                            "signed out" => t.set_net(net(SignedOut)),
                            _ => link.set_setting(crate::store::GST_WAITS, "1").unwrap(),
                        }
                    }
                    let v = t.offline_view();
                    let shown = if day == 30 { Banner::HardStop } else if day >= comes { line } else if day == 0 { Banner::Offline } else { Banner::Offline24 };
                    assert_eq!((v.banner, v.days, v.limit_is_near()), (shown, day, day >= 20), "{what} on day {comes}, day {day}");
                    assert_eq!(t.bill_stop().is_some(), day == 30);
                }
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The approved design: "No hard stop. A warning at 2,000 waiting bills". It takes the place of the other lines
    /// about no internet, not of what is worse, and is not there while the server answers.
    #[test]
    fn many_waiting_bills_are_said_and_stop_nothing() {
        let (t, clock) = till_with_clock();
        let mut t = signed_in_with(t);
        let sell = |t: &mut Till| {
            let p = t.store.search_products("sugar 1", 1).0.remove(0);
            let line = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: 0 };
            let b = Bill { lines: vec![line], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
            let total = b.totals().total;
            t.store.save_bill(t.clock.now(), b, vec![(Method::Cash, total)], 0).unwrap();
        };
        let net = |online| NetView { online, ready: true, linked: true, phase: crate::sync::Phase::Linked, ..Default::default() };
        (0..1_999).for_each(|_| sell(&mut t));
        t.set_net(net(false));
        assert_eq!((t.store.waiting().bills, t.offline_view().banner), (1_999, Banner::Offline));
        sell(&mut t);
        assert_eq!((t.store.waiting().bills, t.offline_view().banner), (2_000, Banner::ManyWaiting));
        // billing goes on, also after a day and right up to the limit in days
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        assert_eq!((t.bill_stop(), t.store.waiting().bills), (None, 2_001));
        clock.set(Stamp::civil(2026, 12, 14, 9, 2, 330));
        assert_eq!((t.offline_view().banner, t.offline_view().days, t.bill_stop()), (Banner::ManyWaiting, 2, None));
        clock.set(Stamp::civil(2027, 1, 11, 9, 0, 330));
        assert_eq!(t.offline_view().banner, Banner::HardStop, "the days stop, not the number");
        clock.set(Stamp::civil(2026, 12, 14, 9, 2, 330));
        // a sign-in that has ended needs the owner, not the internet
        t.set_net(NetView { phase: crate::sync::Phase::SignedOut, ..net(false) });
        assert_eq!(t.offline_view().banner, Banner::SignedOut);
        // the internet is back: they are being sent
        t.set_net(NetView { sending: Some((10, 2_001)), ..net(true) });
        assert_eq!(t.offline_view().banner, Banner::Sending);
        // a wrong clock (20 days ahead at the last contact) comes first for a day, as the bills get its time
        let (now, mut store) = (Stamp::civil(2026, 12, 12, 9, 2, 330), MemoryStore::sample());
        for (k, v) in [("last_sync_unix", now.unix - 20 * 86_400), ("server_offset_secs", -20 * 86_400)] {
            store.set_setting(k, &v.to_string()).unwrap();
        }
        let clock = Rc::new(FixedClock::at(now));
        let mut t = signed_in_with(Till::new(Box::new(store), clock.clone(), INR, GST));
        (0..2_000).for_each(|_| sell(&mut t));
        t.set_net(net(false));
        assert_eq!(t.offline_view().banner, Banner::ClockWrong);
        clock.advance_minutes(24 * 60 - 1);
        assert_eq!(t.offline_view().banner, Banner::ClockWrong);
        clock.advance_minutes(1);
        assert_eq!((t.offline_view().banner, t.offline_view().days, t.bill_stop()), (Banner::ManyWaiting, 1, None));
    }

    /// The clock was a year ahead for one bill, then it was put right. Without the internet
    /// that cannot be told from a clock that was set back. The server knows: one contact is enough.
    #[test]
    fn a_bill_from_a_clock_far_ahead_blocks_no_bills_after_the_next_contact() {
        use crate::clock::SystemClock;
        use crate::synccheck::{fast_knobs, key_source, test_spec, wait};
        use std::time::Duration;
        let dir = std::env::temp_dir().join(format!("till-clock-ahead-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let m = crate::mock::Mock::start(9);
        m.seed_catalogue(5);
        let now = SystemClock { offset_minutes: 330 }.now();
        let ahead = Stamp::from_unix(now.unix + 365 * 86_400, 330);
        let mut s = crate::secure::open_till_store(&dir, &key_source(&dir), now.unix).unwrap();
        let contact = || {
            let h = crate::sync::start(test_spec(&dir, &m.url, fast_knobs()).unwrap()).unwrap();
            h.sign_in(crate::mock::EMAIL.into(), crate::mock::PASSWORD.into());
            assert!(wait(&h, Duration::from_secs(10), |st| st.phase == crate::sync::Phase::Linked && st.pulls >= 1), "{:?}", h.status());
            h.stop();
        };
        contact();

        s.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: ahead, opening_cash: 0, count_skipped: false }).unwrap();
        let p = s.search_products("item", 1).0.remove(0);
        let line = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
        let bill = Bill { lines: vec![line], discount: 0, customer_id: None, mode: s.tax_mode() };
        let total = bill.totals().total;
        s.save_bill(ahead, bill, vec![(Method::Cash, total)], 0).unwrap();

        // put right, and no internet: it says so and makes no bill
        let t = Till::new(Box::new(s), Rc::new(FixedClock::at(now)), INR, GST);
        assert_eq!(t.offline_view().banner, Banner::ClockStop);
        assert!(matches!(t.bill_stop(), Some((Msg::ClockBehind, _))));

        contact();
        assert_eq!(t.bill_stop(), None, "the server has confirmed the time");
        assert!(!matches!(t.offline_view().banner, Banner::ClockStop | Banner::ClockWarn | Banner::HardStop));

        // set back now, it is behind what the server said: stopped as before, connected or not
        let t = Till::new(t.store, Rc::new(FixedClock::at(Stamp::from_unix(now.unix - 7 * 3600, 330))), INR, GST);
        assert!(matches!(t.bill_stop(), Some((Msg::ClockBehind, _))));
        drop(t);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// What this PC's clock said at the contact does not matter: the days without a contact count
    /// from the server's time, whether the clock is left wrong or put right afterwards.
    #[test]
    fn a_clock_that_was_wrong_at_the_contact_gives_no_days_and_takes_none() {
        use crate::clock::SystemClock;
        use crate::synccheck::{fast_knobs, key_source, test_spec, wait};
        use std::time::Duration;
        const DAY: i64 = 86_400;
        // by how much this PC is ahead of the server at the contact
        for (n, ahead) in [0, 365 * DAY, -365 * DAY, 3 * DAY, -3 * DAY].into_iter().enumerate() {
            let dir = std::env::temp_dir().join(format!("till-contact-{n}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            let m = crate::mock::Mock::start(9);
            m.seed_catalogue(5);
            m.with(|s| s.clock_offset = -ahead);
            let pc = SystemClock { offset_minutes: 330 }.now().unix;
            let s = crate::secure::open_till_store(&dir, &key_source(&dir), pc).unwrap();
            let h = crate::sync::start(test_spec(&dir, &m.url, fast_knobs()).unwrap()).unwrap();
            h.sign_in(crate::mock::EMAIL.into(), crate::mock::PASSWORD.into());
            assert!(wait(&h, Duration::from_secs(10), |st| st.phase == crate::sync::Phase::Linked && st.pulls >= 1), "{:?}", h.status());
            h.stop();

            let server = pc - ahead;
            let oc = s.offline_clock();
            let last = oc.last_sync_unix.unwrap();
            assert!((last - server).abs() < 60, "ahead {ahead}: the last contact is {} s from the server's time", last - server);

            let clock = Rc::new(FixedClock::at(Stamp::from_unix(pc, 330)));
            let mut t = Till::new(Box::new(s), clock.clone(), INR, GST);
            let limit = oc.plan_days;
            // an hour more than whole days, so that the seconds of the test do not matter
            for (days, left) in [(0, true), (limit - 2, true), (limit, false), (60, false)] {
                let real = server + days * DAY + 3600;
                for (how, at) in [("left as it was", real + ahead), ("put right", real)] {
                    clock.set(Stamp::from_unix(at, 330));
                    let v = t.offline_view();
                    if days > 0 && matches!((how, ahead / DAY), ("put right", 3) | ("left as it was", -3)) {
                        // Without a bill since, the two cannot be told apart. The three days the
                        // clock was off are the most there is to win, and once.
                        assert_eq!(v.days, days - 3);
                    } else {
                        assert_eq!(v.days, days, "ahead {ahead}, {how}");
                        assert_eq!(t.bill_stop().is_none(), left, "ahead {ahead}, {how}, day {days}: {:?}", t.bill_stop());
                    }
                }
            }

            // put right, and bills are made: a year later the old difference counts for nothing
            if ahead > 0 {
                let day = |d: i64| Stamp::from_unix(server + d * DAY + 3600, 330);
                clock.set(day(1));
                t.store.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: clock.now(), opening_cash: 0, count_skipped: false }).unwrap();
                let p = t.store.search_products("item", 1).0.remove(0);
                let line = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
                let bill = Bill { lines: vec![line], discount: 0, customer_id: None, mode: t.store.tax_mode() };
                let total = bill.totals().total;
                t.store.save_bill(clock.now(), bill, vec![(Method::Cash, total)], 0).unwrap();
                clock.set(day(ahead / DAY + 2));
                assert_eq!(t.offline_view().days, ahead / DAY + 2);
            }
            drop(t);
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    /// A bill every day until the till stops: exactly the days of the plan, however wrong the
    /// clock was at the contact, and whether it was put right that day or left as it was.
    #[test]
    fn a_bill_every_day_gives_exactly_the_days_of_the_plan() {
        const DAY: i64 = 86_400;
        let dir = std::env::temp_dir().join(format!("till-daily-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut real = Stamp::civil(2026, 12, 12, 9, 0, 330).unix;
        let src = crate::synccheck::key_source(&dir);
        let clock = Rc::new(FixedClock::at(Stamp::from_unix(real, 330)));
        let mut t = Till::new(Box::new(crate::secure::open_till_store(&dir, &src, real).unwrap()), clock.clone(), INR, GST);
        // the worker's own view of the same file
        let mut link = crate::secure::open_till_store(&dir, &src, real).unwrap();
        t.store.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: clock.now(), opening_cash: 0, count_skipped: false }).unwrap();
        let p = t.store.search_products("sugar", 1).0.remove(0);
        let mut wrong = Vec::new();
        // every offset with the 7 days of the small plan, some with the 30 of the others
        let few = [1, 10, 29, 30, 31, 60].into_iter().flat_map(|d| [(30, d), (30, -d)]);
        for (limit, off) in (1..=60).flat_map(|d| [(7, d), (7, -d)]).chain(few) {
            link.set_setting("plan_offline_days", &limit.to_string()).unwrap();
            // put right on this day; 99 = left as it was
            for put_right in [0, 99, 5] {
                real += 300 * DAY;
                link.server_time_is(real, real + off * DAY).unwrap();
                let (mut bills, mut last) = (0, -1);
                for day in 0..limit + off.abs() + 3 {
                    let now = real + day * DAY + 3600 + if day < put_right { off * DAY } else { 0 };
                    clock.set(Stamp::from_unix(now, 330));
                    if put_right == 5 {
                        // the app is open while the clock is put right, an hour before the bill
                        link.clock_says(now - 3600).unwrap();
                    }
                    if t.bill_stop().is_some() {
                        continue;
                    }
                    let line = Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
                    let bill = Bill { lines: vec![line], discount: 0, customer_id: None, mode: t.store.tax_mode() };
                    let total = bill.totals().total;
                    t.store.save_bill(clock.now(), bill, vec![(Method::Cash, total)], 0).unwrap();
                    (bills, last) = (bills + 1, day);
                }
                // put right only after bills were made: the till may stop earlier, never later
                let good = if put_right == 5 { last < limit } else { (bills, last) == (limit, limit - 1) };
                if !good {
                    wrong.push(format!("plan {limit}, {off} days ahead, put right on day {put_right}: {bills} days with bills, the last on day {last}"));
                }
            }
        }
        assert!(wrong.is_empty(), "{} are wrong:\n{}", wrong.len(), wrong.join("\n"));
        drop((t, link));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The server's time at the last contact says how wrong this PC's clock is, ahead too: a bill made then has the
    /// wrong date, and the server books it so. The strip says it. Nothing is stopped.
    #[test]
    fn a_clock_that_is_wrong_is_said_ahead_or_behind() {
        const MIN: i64 = 60;
        const HOUR: i64 = 3_600;
        const DAY: i64 = 86_400;
        const SAID: i32 = 13;
        let dir = std::env::temp_dir().join(format!("till-clock-said-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut real = Stamp::civil(2026, 12, 12, 9, 0, 330).unix;
        let src = crate::synccheck::key_source(&dir);
        let clock = Rc::new(FixedClock::at(Stamp::from_unix(real, 330)));
        let mut t = Till::new(Box::new(crate::secure::open_till_store(&dir, &src, real).unwrap()), clock.clone(), INR, GST);
        let mut link = crate::secure::open_till_store(&dir, &src, real).unwrap();
        t.store.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: clock.now(), opening_cash: 0, count_skipped: false }).unwrap();
        let p = t.store.search_products("sugar", 1).0.remove(0);
        let sell = |t: &mut Till| {
            let line = Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
            let bill = Bill { lines: vec![line], discount: 0, customer_id: None, mode: t.store.tax_mode() };
            let total = bill.totals().total;
            t.store.save_bill(clock.now(), bill, vec![(Method::Cash, total)], 0).unwrap();
        };
        let banner = |t: &Till| t.offline_view().banner as i32;
        clock.set(Stamp::from_unix(real + 3 * DAY, 330));
        assert_eq!(banner(&t), Banner::Offline24 as i32, "no contact yet: nobody knows");
        // `off`: how far this PC is ahead of the server
        for off in [0, 9 * MIN, -9 * MIN, 11 * MIN, -11 * MIN, 3 * HOUR, -3 * HOUR, 20 * DAY, -20 * DAY, 400 * DAY] {
            let says = if off.abs() > 10 * MIN { SAID } else { 0 };
            real += 900 * DAY;
            // sold before the contact: a clock that ran ahead then leaves nothing behind
            clock.set(Stamp::from_unix(real + off, 330));
            sell(&mut t);
            link.server_time_is(real, real + off).unwrap();
            assert_eq!((banner(&t), t.bill_stop()), (says, None), "{off} s ahead");
            clock.set(Stamp::from_unix(real + off + 5 * MIN, 330));
            sell(&mut t);
            assert_eq!((banner(&t), t.bill_stop()), (says, None), "{off} s ahead, a bill later");
            // put right, and the server is heard: gone at once
            clock.set(Stamp::from_unix(real + 10 * MIN, 330));
            link.server_time_is(real + 10 * MIN, real + 10 * MIN).unwrap();
            assert_eq!(banner(&t), 0, "{off} s ahead, put right");
        }
        // put right without the internet, before a bill was made
        for off in [3 * HOUR, -3 * HOUR, 20 * DAY] {
            real += 900 * DAY;
            clock.set(Stamp::from_unix(real + off, 330));
            link.server_time_is(real, real + off).unwrap();
            assert_eq!(banner(&t), SAID, "{off} s ahead");
            link.clock_says(real + MIN).unwrap();
            clock.set(Stamp::from_unix(real + MIN, 330));
            assert_eq!(banner(&t), 0, "{off} s ahead, put right offline");
        }
        drop((t, link));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Only one line shows. The clock's stands below what it would hide for good (nothing else tells the cashier of
    /// it, and without a contact it does not go), and above what the top bar shows anyway or passes by itself.
    #[test]
    fn a_wrong_clock_hides_no_line_that_is_told_nowhere_else() {
        const MIN: i64 = 60;
        const HOUR: i64 = 3_600;
        let dir = std::env::temp_dir().join(format!("till-clock-order-{}", std::process::id()));
        let src = crate::synccheck::key_source(&dir);
        let real = Stamp::civil(2026, 12, 12, 9, 0, 330).unix;
        let net = |online, phase| NetView { online, ready: true, linked: true, phase, ..Default::default() };
        use crate::sync::Phase::{Linked, SignedOut};
        // what is on besides the clock, and the line that shows then
        let pairs = [
            ("nothing", Banner::None, Banner::ClockWrong),
            ("signed out", Banner::SignedOut, Banner::SignedOut),
            ("gst waits", Banner::GstWaits, Banner::GstWaits),
            ("no contact for a day", Banner::Offline24, Banner::Offline24),
            ("no contact for 29 days", Banner::Offline24, Banner::Offline24),
            ("refused", Banner::Refused, Banner::ClockWrong),
            ("sending", Banner::Sending, Banner::ClockWrong),
            ("checking", Banner::Checking, Banner::ClockWrong),
            ("offline", Banner::Offline, Banner::ClockWrong),
            ("no backup", Banner::Backup, Banner::ClockWrong),
        ];
        for (what, alone, both) in pairs {
            for off in [0, 11 * MIN, -11 * MIN, 3 * HOUR, -3 * HOUR] {
                let _ = std::fs::remove_dir_all(&dir);
                let clock = Rc::new(FixedClock::at(Stamp::from_unix(real + off, 330)));
                let mut t = Till::new(Box::new(crate::secure::open_till_store(&dir, &src, real + off).unwrap()), clock.clone(), INR, GST);
                let mut link = crate::secure::open_till_store(&dir, &src, real + off).unwrap();
                link.server_time_is(real, real + off).unwrap();
                t.store.open_shift(crate::store::Shift { id: String::new(), cashier_id: 1, opened_at: clock.now(), opening_cash: 0, count_skipped: false }).unwrap();
                // a bill after the contact: from here on the clock counts as wrong until the next one
                clock.set(Stamp::from_unix(real + off + MIN, 330));
                let p = t.store.search_products("sugar", 1).0.remove(0);
                let line = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: 0 };
                let bill = Bill { lines: vec![line], discount: 0, customer_id: None, mode: t.store.tax_mode() };
                let total = bill.totals().total;
                t.store.save_bill(clock.now(), bill, vec![(Method::Cash, total)], 0).unwrap();
                t.set_net(net(true, Linked));
                let state = |s: &str| link.conn().execute("UPDATE outbox SET state = ?1, code = 'X' WHERE kind = 'sale'", [s]).unwrap();
                match what {
                    "signed out" => t.set_net(net(false, SignedOut)),
                    "gst waits" => link.set_setting(crate::store::GST_WAITS, "1").unwrap(),
                    "no contact for a day" => clock.set(Stamp::from_unix(real + off + 24 * HOUR, 330)),
                    "no contact for 29 days" => clock.set(Stamp::from_unix(real + off + 29 * 24 * HOUR, 330)),
                    "refused" => assert_eq!(state("refused"), 1),
                    "checking" => assert_eq!(state("unconfirmed"), 1),
                    "sending" => t.set_net(NetView { sending: Some((0, 1)), ..net(true, Linked) }),
                    "offline" => t.set_net(net(false, Linked)),
                    "no backup" => t.set_backup(crate::backups::BackupView { alarm: true, ..Default::default() }),
                    _ => {}
                }
                let v = t.offline_view();
                assert_eq!((v.banner, t.bill_stop()), (if off == 0 { alone } else { both }, None), "{what}, {off} s ahead");
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 70 years are more seconds than the window's number holds: ahead stays ahead.
    #[test]
    fn a_clock_off_by_a_lifetime_is_said_the_right_way_round() {
        let now = crate::drive::sample_clock().now().unix;
        for ahead in [70 * 365 * 86_400, -70 * 365 * 86_400] {
            let mut s = MemoryStore::sample();
            for (k, v) in [("last_sync_unix", now - ahead), ("server_offset_secs", -ahead), ("clock_high_water_unix", now)] {
                s.set_setting(k, &v.to_string()).unwrap();
            }
            let d = crate::drive::start(Box::new(s), crate::drive::sample_clock());
            assert_eq!((d.s().get_banner(), i64::from(d.s().get_banner_ahead()).signum()), (13, ahead.signum()), "{ahead}");
        }
    }

    #[test]
    fn demo_keys_are_off_unless_asked() {
        let mut t = till();
        t.demo_keys = false;
        press(&mut t, Key::F(11));
        assert_eq!(t.sync_demo, SyncDemo::Synced);
        t.demo_keys = true;
        press(&mut t, Key::F(11));
        assert_eq!(t.sync_demo, SyncDemo::Offline);
    }

    // ------------------------------------------------------------------ printing

    fn ctrl_shift(t: &mut Till, c: &str) {
        t.key(ch(c), Mods { ctrl: true, shift: true, alt: false });
    }
    fn ctrl(t: &mut Till, c: &str) {
        t.key(ch(c), Mods { ctrl: true, shift: false, alt: false });
    }
    fn set_tcp(t: &mut Till, port: u16, mode: crate::printer::Mode) {
        let s = PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port }, mode, ..PrintSettings::default() };
        t.store.save_print_settings(&s).unwrap();
        t.spool.set_settings(s);
    }
    fn settle(t: &mut Till) {
        assert!(t.spool.wait_idle(20_000));
        t.poll_print();
    }

    #[test]
    fn no_printer_set_nothing_prints_and_keys_say_so() {
        let mut t = signed_in();
        assert!(!t.printer_set());
        ctrl(&mut t, "p");
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::NoPrinter, _))));
        ctrl(&mut t, "d");
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::NoPrinter, _))));
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        assert!(matches!(t.toast, Some(Toast::Saved { .. })));
        assert_eq!(t.spool.status().pending, 0);
    }

    #[test]
    fn printer_dialog_sets_a_network_printer_and_a_cash_sale_kicks_then_prints() {
        let fake = crate::fakeprinter::FakePrinter::start(crate::fakeprinter::Behaviour::Normal);
        let mut t = signed_in();
        ctrl_shift(&mut t, "P");
        assert_eq!(t.dialog, Dialog::Printer);
        press(&mut t, Key::Right); // Windows printer
        press(&mut t, Key::Right); // Network
        assert_eq!(t.pform.kind, 2);
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::NeedAddress, "no address yet");
        assert_eq!(t.pform.field, pf::HOST);
        typ(&mut t, "127.0.0.1");
        press(&mut t, Key::Tab);
        for _ in 0..4 {
            press(&mut t, Key::Backspace);
        }
        typ(&mut t, &fake.port().to_string());
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::None);
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::PrinterSaved, _))));
        assert_eq!(t.store.print_settings().target, Target::Tcp { host: "127.0.0.1".into(), port: fake.port() });
        assert!(t.printer_set());

        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        assert!(matches!(t.toast, Some(Toast::Saved { .. })));
        settle(&mut t);
        let jobs = fake.wait_jobs(2);
        assert_eq!(jobs[0], crate::printer::DRAWER_KICK_PIN2.to_vec(), "drawer first");
        assert_eq!(&jobs[1][..5], &[0x1B, 0x40, 0x1D, 0x76, 0x30], "then the receipt, as a picture");
        assert!(!t.printer_bad && !t.drawer_bad);

        // a UPI bill: no drawer
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        press(&mut t, Key::F(10));
        t.key(ch("2"), Mods { alt: true, ..Default::default() });
        press(&mut t, Key::Enter);
        settle(&mut t);
        let jobs = fake.wait_jobs(3);
        assert_eq!(jobs.len(), 3, "receipt only");
        assert!(jobs[2].len() > 100);
    }

    #[test]
    fn printer_down_bill_saved_problem_shown_ctrl_p_prints_it_once() {
        let port = crate::fakeprinter::FakePrinter::closed_port();
        let mut t = signed_in();
        set_tcp(&mut t, port, crate::printer::Mode::Text);
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        // saved whatever the printer does
        assert!(matches!(&t.toast, Some(Toast::Saved { number, .. }) if number == "C1/26-27/1"));
        assert_eq!(t.store.recent_bills(5).len(), 1);
        settle(&mut t);
        assert!(t.printer_bad && t.drawer_bad);
        assert_eq!(t.print_status.printer.as_ref().map(|f| f.kind), Some(crate::transport::FaultKind::Unreachable));
        assert_eq!(t.print_status.failed.as_ref().map(|r| r.number.as_str()), Some("C1/26-27/1"));
        let fake = crate::fakeprinter::FakePrinter::start_on(port, crate::fakeprinter::Behaviour::Normal).unwrap();
        ctrl(&mut t, "p");
        assert!(matches!(&t.toast, Some(Toast::Msg(Msg::Reprinting, n)) if n == "C1/26-27/1"));
        ctrl(&mut t, "d"); // the drawer failed too: Ctrl D tries it again
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::DrawerRetry, _))));
        settle(&mut t);
        assert!(!t.printer_bad && !t.drawer_bad);
        let jobs = fake.wait_jobs(2);
        assert_eq!(jobs.len(), 2);
        let slip = jobs.iter().find(|j| j.len() > 5).unwrap();
        let text = String::from_utf8_lossy(slip);
        assert!(text.contains("#C1/26-27/1"), "{text}");
        assert_eq!(text.matches("TOTAL").count(), 1);
    }

    #[test]
    fn close_shift_ctrl_p_prints_the_summary_the_screen_shows_and_closes_nothing() {
        let mut t = signed_in();
        // no printer: says so, prints nothing
        typ(&mut t, "sugar 1");
        press(&mut t, Key::Enter);
        pay_cash_exact(&mut t);
        press(&mut t, Key::F(12));
        assert_eq!(t.screen, Screen::CloseShift);
        ctrl(&mut t, "p");
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::NoPrinter, _))));
        // a printer: the slip carries the screen's figures and the typed count and note
        let fake = crate::fakeprinter::FakePrinter::start(crate::fakeprinter::Behaviour::Normal);
        set_tcp(&mut t, fake.port(), crate::printer::Mode::Text);
        press(&mut t, Key::F(12));
        let sum = t.shift_summary().expect("open shift");
        let short = sum.expected[0] - 1_000;
        let typed = t.cur.format_number(short).replace(',', "");
        typ(&mut t, &typed);
        press(&mut t, Key::Tab);
        typ(&mut t, "counted twice");
        let mark = t.store.outbox_mark();
        ctrl(&mut t, "p");
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::ShiftPrinting, _))));
        settle(&mut t);
        let jobs = fake.wait_jobs(1);
        let text = String::from_utf8_lossy(jobs.last().unwrap()).to_string();
        let sum = t.shift_summary().unwrap();
        assert_eq!(sum.counted, Some(short));
        assert_eq!(sum.difference(), Some(-1_000));
        assert!(text.contains("SHIFT SUMMARY"), "{text}");
        assert!(text.contains("Short by Rs.10.00"), "{text}");
        assert!(text.contains("Note: counted twice"), "{text}");
        let ascii = crate::receipt::ascii(&t.cur.format(sum.expected[0]));
        assert!(text.contains(&ascii), "expected cash {ascii} in {text}");
        assert!(text.contains(&crate::receipt::ascii(&t.cur.format(sum.net()))), "{text}");
        // printing changes nothing: still on close shift, shift open, nothing queued
        assert_eq!(t.screen, Screen::CloseShift);
        assert!(t.store.shift().is_some());
        assert_eq!(t.store.outbox_mark(), mark);
        assert_eq!(t.cs_note, "counted twice");
    }

    #[test]
    fn no_sale_needs_a_supervisor_and_a_reason_and_is_kept_on_this_pc() {
        let fake = crate::fakeprinter::FakePrinter::start(crate::fakeprinter::Behaviour::Normal);
        let mut t = signed_in();
        set_tcp(&mut t, fake.port(), crate::printer::Mode::Text);
        let mark = t.store.outbox_mark();
        ctrl(&mut t, "d");
        assert_eq!(t.dialog, Dialog::NoSale);
        typ(&mut t, "1111");
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::NotSupervisor);
        typ(&mut t, "9999");
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::NoSaleReason);
        assert!(fake.jobs().is_empty(), "no kick before the record");
        typ(&mut t, "change for 500");
        press(&mut t, Key::Enter);
        assert_eq!(t.dialog, Dialog::None);
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::NoSaleDone, _))));
        let rows = t.store.no_sales(5);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].reason, "change for 500");
        assert_eq!(rows[0].cashier_id, t.cashier.as_ref().unwrap().id);
        assert_ne!(rows[0].supervisor_id, 0);
        assert!(rows[0].shift_id.is_some());
        assert_eq!(t.store.outbox_mark(), mark, "nothing queued for the server");
        settle(&mut t);
        assert_eq!(fake.wait_jobs(1), vec![crate::printer::DRAWER_KICK_PIN2.to_vec()]);
    }

    #[test]
    fn receipt_figures_are_the_saved_bill_in_every_tax_mode() {
        for mode in ["INCLUSIVE", "EXCLUSIVE", "NONE"] {
            let mut st = MemoryStore::sample();
            st.set_setting("tax_mode", mode).unwrap();
            let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 12, 9, 2, 330)));
            let mut t = signed_in_with(Till::new(Box::new(st), clock, INR, GST));
            typ(&mut t, "sugar 1");
            press(&mut t, Key::Enter);
            typ(&mut t, "0.35*tomato");
            press(&mut t, Key::Enter);
            press(&mut t, Key::F(6));
            typ(&mut t, "7.5");
            press(&mut t, Key::Enter);
            press(&mut t, Key::F(10));
            t.key(ch("2"), Mods { alt: true, ..Default::default() }); // UPI
            press(&mut t, Key::Enter);
            let saved = t.last_saved.clone().expect("saved");
            let r = t.store.bill_receipt(&saved.id).expect("receipt");
            assert_eq!((r.gross, r.discount, r.tax, r.total), (saved.totals.gross, saved.bill.discount, saved.totals.tax, saved.totals.total), "{mode}");
            assert_eq!(r.lines.len(), saved.bill.lines.len());
            for (d, l) in r.lines.iter().zip(&saved.bill.lines) {
                assert_eq!((d.qty, d.rate, d.amount), (l.qty, l.rate, l.amount()), "{mode}");
            }
            assert_eq!(r.payments, saved.payments);
            assert_eq!(r.mode.code(), saved.bill.mode.code());
            let rows = crate::receipt::rows(&r, &crate::receipt::Words::english(), &INR, "GST");
            let total_row = rows.iter().find_map(|x| match x {
                crate::receipt::Row::Pair { left, right, .. } if left == "TOTAL" => Some(right.clone()),
                _ => None,
            });
            assert_eq!(total_row, Some(INR.format(saved.totals.total)), "{mode}");
        }
    }
}
