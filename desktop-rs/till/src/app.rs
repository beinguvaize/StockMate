//! The till's behaviour: one state machine driven by key presses (and mouse clicks that
//! are turned into the same actions). It owns no UI types; `ui.rs` copies its state into
//! the Slint window after every event.
//!
//! Visible text is never built here. Messages are numeric codes (`Msg`) that the .slint
//! side turns into translated strings; Rust only supplies data (names, numbers, money).

use crate::bill::{Bill, Line};
use crate::clock::Clock;
use crate::money::{Currency, TaxConfig};
use crate::store::{Cashier, Method, Product, Role, SavedBill, Shift, TillStore};
use std::rc::Rc;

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
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dialog {
    None = 0,
    Qty = 1,
    Pay = 2,
    Held = 3,
    Customer = 4,
    Discount = 5,
    About = 6,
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
    NotBuilt = 8,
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
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Toast {
    Saved { number: String, total: i64, change: i64 },
    Msg(Msg, String),
}

/// Pretend connection states, cycled with F11 so the banners can be reviewed. The
/// offline/sync design is not approved; nothing here sends anything.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SyncDemo {
    Synced = 0,
    Offline = 1,
    Sending = 2,
    Checking = 3,
    NeedsOwner = 4,
}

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

    // sign in
    pub cashiers: Vec<Cashier>,
    pub cashier_sel: usize,
    pub pin_step: bool,
    pub pin: String,
    pub cashier: Option<Cashier>,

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

    // device and connection demo states
    pub sync_demo: SyncDemo,
    pub printer_bad: bool,
    pub drawer_bad: bool,

    pub last_saved: Option<SavedBill>,
}

const DROP_ROWS: usize = 8;

impl Till {
    pub fn new(store: Box<dyn TillStore>, clock: Rc<dyn Clock>, cur: Currency, tax: TaxConfig) -> Till {
        let cashiers = store.cashiers();
        let notes = cur.notes.len();
        Till {
            store,
            clock,
            cur,
            tax,
            screen: Screen::SignIn,
            dialog: Dialog::None,
            msg: (Msg::None, String::new()),
            toast: None,
            toast_seq: 0,
            cashiers,
            cashier_sel: 0,
            pin_step: false,
            pin: String::new(),
            cashier: None,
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
            sync_demo: SyncDemo::Synced,
            printer_bad: false,
            drawer_bad: false,
            last_saved: None,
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

    /// True when the search box should own keyboard focus (typing goes to it).
    pub fn search_focused(&self) -> bool {
        self.screen == Screen::Billing && self.dialog == Dialog::None
    }

    // ------------------------------------------------------------------ keys

    /// Handles one key press. Returns true if the till used it; false lets the focused
    /// search box type it (only ever false on the billing screen with no dialog open).
    pub fn key(&mut self, k: Key, m: Mods) -> bool {
        // A toast goes away on the next key (it also times out after 4 s).
        let had_toast = self.toast.is_some();
        self.hide_toast();
        // Debug-only demo keys, anywhere.
        if k == Key::F(11) {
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
        if m.ctrl && m.shift && is_char(&k, "a") {
            self.dialog = if self.dialog == Dialog::About { Dialog::None } else { Dialog::About };
            return true;
        }
        let _ = had_toast;
        match self.screen {
            Screen::SignIn => {
                self.key_sign_in(k, m);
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
            Screen::Billing => match self.dialog {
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
                Dialog::About => {
                    if matches!(k, Key::Esc | Key::Enter) {
                        self.dialog = Dialog::None;
                    }
                    true
                }
            },
        }
    }

    // ------------------------------------------------------------------ sign in

    fn key_sign_in(&mut self, k: Key, m: Mods) {
        let n = self.cashiers.len();
        match k {
            Key::Up if self.cashier_sel > 0 => {
                self.cashier_sel -= 1;
                self.pin.clear();
                self.clear_msg();
            }
            Key::Down if self.cashier_sel + 1 < n => {
                self.cashier_sel += 1;
                self.pin.clear();
                self.clear_msg();
            }
            Key::Char(ref c) if !m.ctrl && digit(c).is_some() => {
                let d = digit(c).unwrap();
                if !self.pin_step || m.alt {
                    if d >= 1 && (d as usize) <= n {
                        self.cashier_sel = d as usize - 1;
                        self.pin_step = true;
                        self.pin.clear();
                        self.clear_msg();
                    }
                } else if self.pin.len() < 4 {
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
                    self.pin_step = true;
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

    fn try_sign_in(&mut self) {
        if self.pin.len() < 4 {
            self.set_msg(Msg::PinShort, "");
            return;
        }
        let c = self.cashiers[self.cashier_sel].clone();
        if !self.store.check_pin(c.id, &self.pin) {
            self.pin.clear();
            self.set_msg(Msg::WrongPin, "");
            return;
        }
        self.pin.clear();
        self.pin_step = false;
        self.clear_msg();
        self.cashier = Some(c);
        if self.store.shift().is_some() {
            self.go_billing();
        } else {
            self.counts = vec![String::new(); self.cur.notes.len() + 1];
            self.count_sel = 0;
            self.count_fresh = true;
            self.screen = Screen::OpenShift;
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
        let opening = if skipped { 0 } else { self.opening_total() };
        let cashier_id = self.cashier.as_ref().map(|c| c.id).unwrap_or(0);
        let now = self.clock.now();
        self.store.open_shift(Shift { cashier_id, opened_at: now, opening_cash: opening, count_skipped: skipped });
        self.go_billing();
    }

    fn go_billing(&mut self) {
        self.screen = Screen::Billing;
        self.dialog = Dialog::None;
        self.clear_msg();
    }

    // ------------------------------------------------------------------ billing

    pub fn search_edited(&mut self, text: &str) {
        self.search = text.to_string();
        self.refresh_drop();
    }

    fn refresh_drop(&mut self) {
        let (_, q) = split_qty_prefix(&self.search);
        let q = q.trim();
        // A pure number is probably a barcode being scanned: no list.
        if q.is_empty() || (q.len() >= 8 && q.chars().all(|c| c.is_ascii_digit())) {
            self.drop.clear();
            self.drop_total = 0;
        } else {
            let (rows, total) = self.store.search_products(q, DROP_ROWS);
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
                self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            } else if is_char(&k, "d") {
                self.show_toast(Toast::Msg(Msg::DrawerRetry, String::new()));
            }
            // Other Ctrl keys (copy/paste/select-all) go to the search box.
            return is_char(&k, "p") || is_char(&k, "d");
        }
        let searching = !self.search.trim().is_empty();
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
                self.show_toast(Toast::Msg(Msg::NotBuilt, "F9".into()));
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
                    if self.drop_cur + 1 < self.drop.len() {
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
            Key::Char(ref c) if !searching && (c == "+" || c == "-") && !self.bill.lines.is_empty() => {
                let l = &mut self.bill.lines[self.cart_cur];
                if c == "+" {
                    l.qty += 1;
                } else if l.qty > 1 {
                    l.qty -= 1;
                }
                true
            }
            _ => false,
        }
    }

    fn add_from_search(&mut self) {
        let (qty, q) = split_qty_prefix(&self.search);
        let q = q.trim().to_string();
        let product = if q.chars().all(|c| c.is_ascii_digit()) && q.len() >= 8 {
            match self.store.find_barcode(&q) {
                Some(p) => Some(p),
                None => {
                    self.show_toast(Toast::Msg(Msg::NoMatch, q.clone()));
                    None
                }
            }
        } else if let Some(p) = self.drop.get(self.drop_cur).cloned() {
            Some(p)
        } else {
            self.show_toast(Toast::Msg(Msg::NoMatch, q.clone()));
            None
        };
        if let Some(p) = product {
            if p.stock <= 0 {
                self.show_toast(Toast::Msg(Msg::OutOfStock, p.name.clone()));
            }
            self.add_product(&p, qty);
            self.set_search("");
        }
    }

    pub fn add_product(&mut self, p: &Product, qty: i64) {
        let i = self.bill.add(Line {
            product_id: p.id,
            name: p.name.clone(),
            code: p.code.clone(),
            qty,
            rate: p.rate,
            tax_bp: p.tax_bp,
            cost: p.cost,
        });
        self.cart_cur = i;
    }

    /// Mouse: click a dropdown row.
    pub fn pick_drop(&mut self, i: usize) {
        if i < self.drop.len() {
            self.drop_cur = i;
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
        let bill = std::mem::take(&mut self.bill);
        self.store.hold(at, bill);
        self.cart_cur = 0;
        self.set_search("");
        if toast {
            self.show_toast(Toast::Msg(Msg::BillHeld, String::new()));
        }
        true
    }

    // ------------------------------------------------------------------ qty / rate

    fn open_qty(&mut self) {
        if self.bill.lines.is_empty() {
            self.show_toast(Toast::Msg(Msg::BillEmpty, String::new()));
            return;
        }
        let l = &self.bill.lines[self.cart_cur];
        self.q_qty = l.qty.to_string();
        self.q_rate = self.cur.plain(l.rate);
        self.q_field = 0;
        self.q_fresh = true;
        self.dialog = Dialog::Qty;
        self.clear_msg();
    }

    /// Quantity and rate as currently typed (falls back to the line's values).
    pub fn q_values(&self) -> (i64, i64) {
        let l = &self.bill.lines[self.cart_cur];
        (self.q_qty.parse().unwrap_or(0), self.cur.parse(&self.q_rate).unwrap_or(l.rate))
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
                if qty < 1 {
                    self.set_msg(Msg::QtyMin, "");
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
                let next = format!("{base}{c}");
                let ok = if self.q_field == 0 { next.len() <= 5 && next.chars().all(|c| c.is_ascii_digit()) } else { self.cur.accepts_typing(&next) };
                if ok {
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

    // ------------------------------------------------------------------ payment

    fn open_pay(&mut self) {
        if self.bill.is_empty() {
            self.show_toast(Toast::Msg(Msg::BillEmpty, String::new()));
            return;
        }
        self.p_method = Method::Cash;
        self.p_input.clear();
        self.p_fresh = true;
        self.p_splits.clear();
        self.dialog = Dialog::Pay;
        self.clear_msg();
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
        if take <= 0 {
            return;
        }
        if after > 0 {
            // Part payment: keep it as a split and ask for the rest.
            self.commit_split();
            return;
        }
        let mut payments = self.p_splits.clone();
        payments.push((self.p_method, take));
        let at = self.clock.now();
        let bill = std::mem::take(&mut self.bill);
        match self.store.save_bill(at, bill.clone(), payments, change) {
            Ok(saved) => {
                self.show_toast(Toast::Saved { number: saved.number.clone(), total: saved.totals.total, change });
                self.last_saved = Some(saved);
                self.dialog = Dialog::None;
                self.cart_cur = 0;
                self.set_search("");
                self.clear_msg();
            }
            Err(_) => {
                // Put the bill back; never lose it.
                self.bill = bill;
                self.set_msg(Msg::BillEmpty, "");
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
                    self.store.delete_held(held[self.h_cur].id);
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
        self.hold_current(false);
        if let Some(h) = self.store.take_held(id) {
            self.bill = h.bill;
            self.cart_cur = self.bill.lines.len().saturating_sub(1);
            self.dialog = Dialog::None;
            self.show_toast(Toast::Msg(Msg::Recalled, String::new()));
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
                    let c = self.store.add_customer(&self.qa[0], &self.qa[1], &self.qa[2]);
                    self.use_customer(Some(c.id));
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

    /// Per-method takings this shift: [cash, upi, card, credit].
    pub fn by_method(&self) -> [i64; 4] {
        let mut v = [0i64; 4];
        for b in self.store.shift_bills() {
            for (m, a) in &b.payments {
                v[*m as usize] += a;
            }
        }
        v
    }

    pub fn shift_figures(&self) -> (i64, usize) {
        let bills = self.store.shift_bills();
        (bills.iter().map(|b| b.totals.total).sum(), bills.len())
    }

    pub fn expected_cash(&self) -> i64 {
        self.store.shift().map(|s| s.opening_cash).unwrap_or(0) + self.by_method()[0]
    }

    fn key_close_shift(&mut self, k: Key, m: Mods) {
        match k {
            Key::Esc => self.go_billing(),
            Key::Tab | Key::BackTab => self.cs_field = 1 - self.cs_field,
            Key::F(10) => {
                let counted = self.cur.parse(&self.cs_counted).unwrap_or(self.expected_cash());
                let note = self.cs_note.clone();
                self.store.close_shift(counted, &note);
                self.cashier = None;
                self.bill = Bill::default();
                self.screen = Screen::SignIn;
                self.pin_step = false;
                self.show_toast(Toast::Msg(Msg::ShiftClosed, String::new()));
            }
            Key::F(1) => self.go_billing(),
            Key::Char(ref c) if m.ctrl && c.eq_ignore_ascii_case("p") => {
                self.show_toast(Toast::Msg(Msg::NoPrinter, String::new()));
            }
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
        self.hide_toast();
        match what {
            "cashier" => self.pick_cashier(i),
            "count" => {
                if i < self.counts.len() {
                    self.count_sel = i;
                    self.count_fresh = true;
                }
            }
            "drop" => self.pick_drop(i),
            "line" => {
                if i < self.bill.lines.len() {
                    self.cart_cur = i;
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
            _ => {}
        }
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

/// "3*sun" -> (3, "sun"); "sun" -> (1, "sun"). The web's "*" quantity prefix.
pub fn split_qty_prefix(s: &str) -> (i64, &str) {
    if let Some((n, rest)) = s.split_once('*') {
        if let Ok(q) = n.trim().parse::<i64>() {
            if q >= 1 {
                return (q, rest);
            }
        }
    }
    (1, s)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clock::{FixedClock, Stamp};
    use crate::money::{GST, INR};
    use crate::store::MemoryStore;

    fn till() -> Till {
        let clock = Rc::new(FixedClock::at(Stamp { year: 2026, month: 12, day: 12, hour: 9, minute: 2, weekday: 6 }));
        Till::new(Box::new(MemoryStore::sample()), clock, INR, GST)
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
        let mut t = till();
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
        assert_eq!(t.bill.lines[0].qty, 3);
        assert!(t.search.is_empty() && t.search_dirty);
        let bc = t.store.search_products("Toor dal 1", 1).0[0].barcode.clone();
        typ(&mut t, &bc);
        assert!(!t.drop_open() || t.drop.is_empty());
        press(&mut t, Key::Enter);
        assert_eq!(t.bill.lines.len(), 2);
        assert_eq!(t.bill.lines[1].code, "DAL-TR1");
        // + and - on the selected line when the search box is empty
        press(&mut t, ch("+"));
        assert_eq!(t.bill.lines[1].qty, 2);
        press(&mut t, ch("-"));
        press(&mut t, ch("-"));
        assert_eq!(t.bill.lines[1].qty, 1);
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
        assert_eq!((t.bill.lines[0].qty, t.bill.lines[0].rate), (3, 5_000));
    }

    #[test]
    fn qty_prefix() {
        assert_eq!(split_qty_prefix("3*sun"), (3, "sun"));
        assert_eq!(split_qty_prefix("sun"), (1, "sun"));
        assert_eq!(split_qty_prefix("x*sun"), (1, "x*sun"));
    }
}
