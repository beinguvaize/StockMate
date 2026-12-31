//! Who is at the till: signing in with a PIN, changing over, the PINs of this PC, and approvals.
//! The people and their PINs are in the store (`bookledger_store::staff`); this decides what the
//! keys do. A till that is not linked to a shop has the sample cashiers and their 4-digit PINs.

use super::*;
use bookledger_store::staff::{By, OnlineSignIn, Staff, StaffFail};
use std::time::{Duration, Instant};

/// People on the sign-in screen, in the changeover dialog and in the list of PINs at a time.
pub const SIGN_IN_PAGE: usize = 6;
pub const SWITCH_PAGE: usize = 4;
pub const LIST_PAGE: usize = 5;

/// An owner's PIN opens the list of PINs for so long.
const OPEN_FOR: std::time::Duration = OnlineSignIn::LASTS;

/// Keys that follow each other with less than this between them are one run.
pub(super) const RUN: Duration = Duration::from_millis(100);
/// A run that is faster than a hand: (so many keys at least, less than this from key to key, on
/// average). The shortest barcodes have 8 digits, or 6 (UPC-E); a shop's own codes can have 5.
const SCANNED: [(u32, Duration); 2] = [(6, Duration::from_millis(50)), (5, Duration::from_millis(20))];
/// A slow scanner is as fast as a hand, but even: so many keys, less than this from key to key, and
/// the longest gap no more than `EVEN` above the shortest.
const SLOW: (u32, Duration) = (8, Duration::from_millis(80));
const EVEN: Duration = Duration::from_millis(15);
/// `Till::alive` is called this often. If it was not, the screen stood still, and what was typed
/// meanwhile comes all at once.
pub(crate) const ALIVE: Duration = Duration::from_millis(300);
const LATE: Duration = Duration::from_millis(40);

/// The keys typed last, by their time.
#[derive(Default)]
pub struct Run {
    keys: u32,
    first: Duration,
    last: Duration,
    shortest: Duration,
    longest: Duration,
    /// How long the screen had stood still when the run began: a hand had this time too.
    stood: Duration,
    /// The last call of `alive`, and the one before it.
    alive: (Duration, Duration),
}

impl Run {
    fn key(&mut self, now: Duration) {
        let gap = now.saturating_sub(self.last);
        if self.keys == 0 || gap >= RUN {
            let (at, before) = self.alive;
            let since = now.saturating_sub(at);
            let stood = if at.is_zero() { Duration::ZERO } else if since > ALIVE + LATE { since } else if since < RUN { at.saturating_sub(before) } else { Duration::ZERO };
            *self = Run { keys: 1, first: now, last: now, shortest: RUN, stood: if stood > ALIVE + LATE { stood } else { Duration::ZERO }, alive: self.alive, ..Default::default() };
            return;
        }
        (self.keys, self.last) = (self.keys + 1, now);
        (self.shortest, self.longest) = (self.shortest.min(gap), self.longest.max(gap));
    }

    /// No hand typed this.
    fn scanned(&self) -> bool {
        let took = self.last.saturating_sub(self.first) + self.stood;
        let faster = |(keys, gap): (u32, Duration)| self.keys >= keys && took < gap * (self.keys - 1);
        SCANNED.into_iter().any(faster) || (faster(SLOW) && self.longest - self.shortest <= EVEN)
    }
}

/// A new PIN, as it is being typed.
#[derive(Default)]
pub struct PinForm {
    /// The one they have now; only when somebody changes their own from the menu.
    pub old: Option<String>,
    pub new: String,
    pub again: String,
    /// 0 old, 1 new, 2 again
    pub field: usize,
    /// More digits came than a PIN may have.
    over: bool,
}

impl PinForm {
    fn blank(old: Option<String>) -> PinForm {
        PinForm { field: usize::from(old.is_none()), old, ..Default::default() }
    }
    fn first(&self) -> usize {
        usize::from(self.old.is_none())
    }
    fn typed(&mut self) -> &mut String {
        match (self.field, &mut self.old) {
            (0, Some(old)) => old,
            (2, _) => &mut self.again,
            _ => &mut self.new,
        }
    }
    /// Goes back to `field`; what was typed there and after it goes.
    fn back_to(&mut self, field: usize) {
        for f in field..=2 {
            self.field = f;
            self.typed().clear();
        }
        self.field = field;
    }
}

/// What the list of PINs was opened with.
enum Opened {
    Owner { id: u32, pin: String, at: Instant },
    Online(OnlineSignIn),
}

/// What the user menu offers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MenuItem {
    Switch = 0,
    Lock = 1,
    ChangePin = 2,
    People = 3,
}

#[derive(Default)]
pub struct StaffUi {
    /// The shop's own people use this till, not the sample cashiers.
    pub real: bool,
    /// Minutes to wait after too many wrong PINs.
    pub wait: i64,
    pub rows: Vec<Staff>,
    /// Of the shop, but they may not make sales: they get no PIN here.
    pub others: usize,
    pub cur: usize,
    pub form: Option<PinForm>,
    /// The owner's PIN, being typed to open the list.
    pub ask: Option<String>,
    pub menu_cur: usize,
    /// Del was pressed once on this row.
    pub sure: bool,
    opened: Option<Opened>,
    /// The last online sign-in that was seen, and whether something is still to be done with it.
    online: Option<OnlineSignIn>,
    follow: bool,
    /// The person at the till may not use it any more.
    gone: bool,
}

impl StaffUi {
    /// The shop has an owner and nobody else yet.
    pub fn alone(&self) -> bool {
        self.rows.len() == 1 && self.others == 0 && self.rows[0].rights.owner()
    }
}

impl Till {
    /// Reads the people again: at the start, when the shop's list came, after a PIN was changed.
    pub fn refresh_staff(&mut self) {
        self.staff.real = self.store.has_shop();
        self.staff.wait = self.store.pin_wait();
        let chosen = self.cashiers.get(self.cashier_sel).map(|c| c.id);
        self.cashiers = self.store.cashiers();
        let still = self.cashiers.iter().position(|c| Some(c.id) == chosen);
        if still.is_none() {
            self.pin.clear();
            self.pin_step = false;
        }
        self.cashier_sel = still.unwrap_or(0);
        self.load_people();
        // (an empty list of people: it did not come yet, or could not be read just now)
        if self.staff.real && !self.store.people().is_empty() {
            if let Some(me) = &mut self.cashier {
                match self.cashiers.iter().find(|c| c.id == me.id) {
                    Some(now) => *me = now.clone(),
                    None => self.staff.gone = true,
                }
            }
        }
    }

    /// Somebody who was switched off in the shop leaves the till, but not in the middle of a bill.
    pub(super) fn leave_if_gone(&mut self) {
        let free = match self.screen {
            Screen::Billing => self.dialog == Dialog::None && self.bill.is_empty() && self.qty_edit.is_none(),
            Screen::OpenShift => true,
            _ => false,
        };
        if self.staff.gone && free {
            self.lock();
            self.show_toast(Toast::Msg(Msg::NotOnThisPc, String::new()));
        }
    }

    /// Digits a PIN box takes.
    pub fn pin_max(&self) -> usize {
        if self.staff.real { 8 } else { 4 }
    }

    /// One digit more than a PIN may have is taken: then it is seen that it is none.
    pub(super) fn pin_room(&self) -> usize {
        self.pin_max() + usize::from(self.staff.real)
    }

    /// Boxes to draw for a PIN of the shop's people: an owner has six or more.
    pub fn pin_boxes(&self) -> usize {
        let owner = self.cashiers.get(self.cashier_sel).is_some_and(|c| c.role == Role::Owner);
        self.pin.len().min(self.pin_max()).max(if self.staff.real && owner { 6 } else { 4 })
    }

    /// Whose PIN is being typed.
    pub fn pin_name(&self) -> String {
        match self.screen {
            Screen::People => self.staff.rows.get(self.staff.cur).map(|p| p.name.clone()),
            Screen::Backups => self.cashier.as_ref().map(|c| c.name.clone()),
            Screen::Billing if self.dialog != Dialog::SwitchPerson => self.cashier.as_ref().map(|c| c.name.clone()),
            _ => self.cashiers.get(self.cashier_sel).map(|c| c.name.clone()),
        }
        .unwrap_or_default()
    }

    /// Why a PIN was not taken. `approval`: it was one for a void or "No sale".
    fn say_pin(&mut self, e: StaffFail, approval: bool) {
        let minutes = |s: i64| ((s + 59) / 60).to_string();
        let real = self.staff.real;
        let (m, arg) = match e {
            StaffFail::WrongPin { .. } if !real => (if approval { Msg::NotSupervisor } else { Msg::WrongPin }, String::new()),
            StaffFail::WrongPin { left: 0 } => (if approval { Msg::ApprovalsWait } else { Msg::PinWaits }, self.staff.wait.to_string()),
            StaffFail::WrongPin { left } => (if approval { Msg::NotApprover } else { Msg::NotTheirPin }, left.to_string()),
            StaffFail::Wait { seconds } => (if approval { Msg::ApprovalsWait } else { Msg::PinWaits }, minutes(seconds)),
            StaffFail::NoPin if approval => (Msg::NoApprover, String::new()),
            StaffFail::NoPin => (Msg::NoPin, String::new()),
            StaffFail::NotHere | StaffFail::NotAllowed => (Msg::NotOnThisPc, String::new()),
            StaffFail::Digits { least, .. } => (Msg::PinDigits, least.to_string()),
            StaffFail::TooEasy => (Msg::PinTooEasy, String::new()),
            StaffFail::TooOften => (Msg::PinTooOften, String::new()),
            StaffFail::LastOwner => (Msg::LastOwner, String::new()),
            StaffFail::Minutes | StaffFail::BadList => (Msg::WriteFailed, format!("{e:?}")),
            StaffFail::Db(why) => (Msg::WriteFailed, why),
        };
        self.set_msg(m, arg);
    }

    /// The approver whose PIN this is; None = said on the screen why not.
    pub(super) fn approval(&mut self, pin: &str) -> Option<Cashier> {
        let asker = self.cashier.as_ref().map_or(0, |c| c.id);
        let now = self.clock.now();
        self.store.check_approval(asker, pin, now).map_err(|e| self.say_pin(e, true)).ok()
    }

    // ------------------------------------------------------------------ another backup drive

    /// Once a drive is chosen, only an owner puts another in its place: the copies hold all the
    /// shop's bills, and whoever takes the drive away unseen takes the backup away. False = the PIN
    /// is asked for now, or it is said that the owner has to come. The first drive is free.
    pub(super) fn may_change_drive(&mut self, chosen: bool) -> bool {
        // in the setup there is none yet; the owner's word was the sign-in, if it was in this run
        let free = if self.setup.is_some() { self.setup_fresh || !self.cashiers.iter().any(|c| c.role == Role::Owner) } else { !chosen };
        if free || !self.staff.real || self.bk_opened.is_some_and(|at| at.elapsed() < OPEN_FOR) {
            return true;
        }
        self.clear_msg();
        if self.setup.is_some() || self.cashier.as_ref().is_some_and(|c| c.role == Role::Owner) {
            self.bk_pin = Some(String::new());
        } else {
            self.set_msg(Msg::OwnersDrive, String::new());
        }
        false
    }

    pub(super) fn key_drive_pin(&mut self, k: Key, m: Mods) {
        if let (Some(n), Key::Enter) = (self.bk_pin.as_ref().map(String::len), &k) {
            if !self.is_a_pin(n) {
                self.bk_pin = Some(String::new());
                return;
            }
        }
        let Some(pin) = &mut self.bk_pin else { return };
        match k {
            Key::Esc if self.setup.is_some() => {}
            Key::Esc => {
                self.bk_pin = None;
                self.clear_msg();
            }
            Key::Backspace => drop(pin.pop()),
            Key::Char(ref c) if !m.ctrl && !m.alt && digit(c).is_some() && pin.len() < 9 => {
                pin.push_str(c);
                self.clear_msg();
            }
            Key::Enter => {
                let (pin, now) = (std::mem::take(pin), self.clock.now());
                // in the setup nobody is at the till: any owner
                let said = match &self.cashier {
                    Some(me) => self.store.check_owner(me.id, &pin, now),
                    None => self.store.check_any_owner(&pin, now).map(drop),
                };
                match said {
                    Ok(()) => {
                        self.bk_pin = None;
                        self.bk_opened = Some(Instant::now());
                        self.clear_msg();
                        self.pick_drive();
                    }
                    Err(e) => self.say_pin(e, false),
                }
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------------ a scanner's digits

    /// How fast the keys come. Only the real till measures (`key_time`); tests type at any speed.
    pub(super) fn note_speed(&mut self, k: &Key) {
        let Some(now) = self.key_time.as_ref().map(|t| t()) else { return };
        if matches!(k, Key::Char(_)) {
            self.run.key(now);
        }
    }

    /// Every `ALIVE`, from the screen's own timer.
    pub fn alive(&mut self) {
        if let Some(now) = self.key_time.as_ref().map(|t| t()) {
            self.run.alive = (now, self.run.alive.0);
        }
    }

    /// What is in a PIN box (`len` digits) can be a PIN: not scanned, and not longer than one. If
    /// not, it is said, and it is no wrong try. Asked when the box is left, not later: what is typed
    /// after it has a speed of its own.
    fn is_a_pin(&mut self, len: usize) -> bool {
        if len == 0 {
            // whatever was scanned last went elsewhere
            self.forget_keys();
            return true;
        }
        if self.scanned() {
            return false;
        }
        let long = self.staff.real && len > self.pin_max();
        if long {
            self.set_msg(Msg::PinTooLong, "");
        }
        !long
    }

    /// What is typed from here on is judged by itself: a page with a PIN box opens, or a box is left
    /// that is no PIN box.
    pub(super) fn forget_keys(&mut self) {
        self.run.keys = 0;
    }

    /// The PIN box of the void is left, by key or by click: may it be?
    pub(super) fn void_pin_stands(&mut self) -> bool {
        if self.v_field != 0 {
            self.forget_keys();
            return true;
        }
        let stands = self.is_a_pin(self.v_pin.len());
        if !stands {
            self.v_pin.clear();
        }
        stands
    }

    pub(super) fn no_sale_pin_stands(&mut self) -> bool {
        if self.ns_field != 0 {
            self.forget_keys();
            return true;
        }
        let stands = self.is_a_pin(self.ns_pin.len());
        if !stands {
            self.ns_pin.clear();
        }
        stands
    }

    /// The digits typed last came from a barcode scanner: that is no PIN, and no wrong try.
    fn scanned(&mut self) -> bool {
        let scanned = self.run.scanned();
        self.forget_keys();
        if !scanned {
            return false;
        }
        self.set_msg(Msg::PinScanned, "");
        true
    }

    // ------------------------------------------------------------------ sign in

    /// The PIN of the chosen person. true: they are at the till now.
    fn check_chosen(&mut self) -> bool {
        let Some(c) = self.cashiers.get(self.cashier_sel).cloned() else { return false };
        if !self.is_a_pin(self.pin.len()) {
            self.pin.clear();
            return false;
        }
        if self.pin.len() < 4 {
            self.set_msg(if self.staff.real { Msg::PinDigits } else { Msg::PinShort }, "4");
            return false;
        }
        let pin = std::mem::take(&mut self.pin);
        let now = self.clock.now();
        match self.store.check_person(c.id, &pin, now) {
            Ok(who) => {
                self.pin_step = false;
                self.clear_msg();
                self.store.set_biller(Some(who.id));
                self.cashier = Some(who);
                self.staff.gone = false;
                true
            }
            Err(e) => {
                self.say_pin(e, false);
                false
            }
        }
    }

    pub(super) fn try_sign_in(&mut self) {
        if !self.check_chosen() {
            return;
        }
        if self.store.shift().is_some() {
            self.go_billing();
        } else {
            self.counts = vec![String::new(); self.cur.notes.len() + 1];
            self.count_sel = 0;
            self.count_fresh = true;
            self.screen = Screen::OpenShift;
        }
    }

    /// Moves the choice; `by` in the order of the list.
    pub(super) fn choose(&mut self, by: isize) {
        let to = self.cashier_sel.saturating_add_signed(by);
        if to < self.cashiers.len() && to != self.cashier_sel {
            self.cashier_sel = to;
            self.pin.clear();
            self.clear_msg();
        }
    }

    /// People beside each other on the sign-in screen.
    pub fn columns(&self) -> usize {
        if self.cashiers.len() > 3 { 2 } else { 1 }
    }

    // ------------------------------------------------------------------ menu, changeover, lock

    pub(super) fn open_switch(&mut self) {
        // most often it is somebody else
        let me = self.cashier.as_ref().map(|c| c.id);
        self.cashier_sel = self.cashiers.iter().position(|c| Some(c.id) != me).unwrap_or(0);
        self.pin.clear();
        self.clear_msg();
        self.dialog = Dialog::SwitchPerson;
    }

    pub(super) fn key_switch(&mut self, k: Key, m: Mods) {
        match k {
            Key::Esc => {
                self.pin.clear();
                self.clear_msg();
                self.dialog = Dialog::None;
            }
            Key::Left | Key::Up | Key::BackTab => self.choose(-1),
            Key::Right | Key::Down | Key::Tab => self.choose(1),
            Key::Backspace => drop(self.pin.pop()),
            Key::Enter => {
                // the open bill and the shift stay as they are
                if self.check_chosen() {
                    self.dialog = Dialog::None;
                }
            }
            Key::Char(ref c) if !m.ctrl && !m.alt && digit(c).is_some() && self.pin.len() < self.pin_room() => {
                self.pin.push_str(c);
                self.clear_msg();
            }
            _ => {}
        }
    }

    /// The sign-in screen; the shift and the open bill stay.
    pub(super) fn lock(&mut self) {
        let me = self.cashier.take().map(|c| c.id);
        self.cashier_sel = self.cashiers.iter().position(|c| Some(c.id) == me).unwrap_or(0);
        self.dialog = Dialog::None;
        self.pin.clear();
        self.pin_step = !self.cashiers.is_empty();
        self.clear_msg();
        self.staff.gone = false;
        self.screen = Screen::SignIn;
    }

    pub fn menu(&self) -> Vec<MenuItem> {
        let mut v = vec![MenuItem::Switch, MenuItem::Lock];
        if self.staff.real {
            v.push(MenuItem::ChangePin);
            if self.cashier.as_ref().is_some_and(|c| c.role == Role::Owner) {
                v.push(MenuItem::People);
            }
        }
        v
    }

    pub(super) fn open_menu(&mut self) {
        self.staff.menu_cur = 0;
        self.clear_msg();
        self.dialog = Dialog::UserMenu;
    }

    pub(super) fn key_menu(&mut self, k: Key) {
        let n = self.menu().len();
        match k {
            Key::Esc => self.dialog = Dialog::None,
            Key::Up => self.staff.menu_cur = self.staff.menu_cur.saturating_sub(1),
            Key::Down => self.staff.menu_cur = (self.staff.menu_cur + 1).min(n - 1),
            Key::Enter => self.menu_pick(self.staff.menu_cur),
            _ => {}
        }
    }

    pub(super) fn menu_pick(&mut self, i: usize) {
        match self.menu().get(i) {
            Some(MenuItem::Switch) => self.open_switch(),
            Some(MenuItem::Lock) => self.lock(),
            Some(MenuItem::ChangePin) => {
                self.staff.form = Some(PinForm::blank(Some(String::new())));
                self.dialog = Dialog::ChangePin;
            }
            Some(MenuItem::People) => {
                self.dialog = Dialog::None;
                self.staff.ask = Some(String::new());
                self.staff.opened = None;
                self.open_people();
            }
            None => {}
        }
    }

    // ------------------------------------------------------------------ a new PIN

    /// A box of a new PIN is left, by key or by click: may it be? If not, it is emptied. Never the
    /// first 8 digits of something longer: they would be a PIN that nobody knows, and a scanned
    /// barcode would even set one, with its Enter. A short one has no more digits than a PIN.
    fn new_pin_stands(&mut self) -> bool {
        let Some(f) = &mut self.staff.form else { return false };
        let (over, empty) = (std::mem::take(&mut f.over), f.typed().is_empty());
        if over {
            self.forget_keys();
            self.set_msg(Msg::PinTooLong, "");
        } else if empty {
            self.forget_keys();
            return true;
        } else if !self.scanned() {
            return true;
        }
        if let Some(f) = &mut self.staff.form {
            f.typed().clear();
        }
        false
    }

    /// Keys of the boxes of a new PIN. true: Enter on the last one.
    fn key_form(&mut self, k: &Key, m: Mods) -> bool {
        let Some(f) = &mut self.staff.form else { return false };
        let leaves = matches!(k, Key::Enter | Key::Tab | Key::Down | Key::BackTab | Key::Up);
        if (leaves || f.over && !matches!(k, Key::Char(_))) && !self.new_pin_stands() {
            return false;
        }
        let Some(f) = &mut self.staff.form else { return false };
        match k {
            Key::Tab | Key::Down => f.field = (f.field + 1).min(2),
            Key::BackTab | Key::Up => f.field = f.field.saturating_sub(1).max(f.first()),
            Key::Backspace => drop(f.typed().pop()),
            Key::Enter if f.field < 2 => f.field += 1,
            Key::Enter => return true,
            Key::Char(c) if !m.ctrl && !m.alt && digit(c).is_some() => {
                if f.typed().len() < 8 {
                    f.typed().push_str(c);
                } else {
                    f.over = true;
                }
                self.clear_msg();
            }
            _ => {}
        }
        false
    }

    fn same_twice(&mut self) -> bool {
        let Some(f) = &mut self.staff.form else { return false };
        let same = f.new == f.again;
        if !same {
            f.back_to(2);
            self.set_msg(Msg::PinsDiffer, "");
        }
        same
    }

    pub(super) fn key_change_pin(&mut self, k: Key, m: Mods) {
        if k == Key::Esc {
            self.staff.form = None;
            self.clear_msg();
            self.dialog = Dialog::None;
            return;
        }
        if !self.key_form(&k, m) || !self.same_twice() {
            return;
        }
        let (Some(me), Some(f)) = (self.cashier.clone(), &self.staff.form) else { return };
        let (old, new) = (f.old.clone().unwrap_or_default(), f.new.clone());
        let now = self.clock.now();
        match self.store.set_pin(me.id, &new, By::Own { pin: &old }, now) {
            Ok(()) => {
                self.staff.form = None;
                self.dialog = Dialog::None;
                self.clear_msg();
                self.show_toast(Toast::Msg(Msg::PinSaved, me.name));
            }
            Err(e) => {
                let old_one = matches!(e, StaffFail::WrongPin { .. } | StaffFail::Wait { .. });
                if let Some(f) = &mut self.staff.form {
                    f.back_to(usize::from(!old_one));
                }
                self.say_pin(e, false);
            }
        }
    }

    // ------------------------------------------------------------------ the list of PINs

    fn open_people(&mut self) {
        self.staff.form = None;
        self.staff.sure = false;
        self.staff.cur = 0;
        self.clear_msg();
        self.screen = Screen::People;
        self.load_people();
        self.staff.cur = self.staff.rows.iter().position(|p| !p.has_pin).unwrap_or(0);
    }

    fn load_people(&mut self) {
        if self.screen != Screen::People {
            return;
        }
        let at = self.staff.rows.get(self.staff.cur).map(|p| p.id);
        let on: Vec<Staff> = self.store.people().into_iter().filter(|p| p.on).collect();
        let who = match &self.staff.opened {
            Some(Opened::Online(o)) => on.iter().find(|p| p.user_id == o.user_id()).cloned(),
            _ => None,
        };
        let only = who.filter(|p| !p.rights.owner()).map(|p| p.id);
        let all = on.len();
        self.staff.rows = on.into_iter().filter(|p| p.may_bill() && only.is_none_or(|id| id == p.id)).collect();
        self.staff.others = if only.is_some() { 0 } else { all - self.staff.rows.len() };
        // the row being worked on stays the same person
        match self.staff.rows.iter().position(|p| Some(p.id) == at) {
            Some(i) => self.staff.cur = i,
            None => {
                self.staff.cur = 0;
                self.staff.form = None;
                self.staff.sure = false;
            }
        }
    }

    pub(super) fn forget_open_list(&mut self) {
        self.staff.opened = None;
        self.staff.ask = None;
        self.staff.form = None;
        self.staff.sure = false;
        self.staff.rows.clear();
        self.clear_msg();
    }

    fn close_people(&mut self) {
        self.forget_open_list();
        if self.cashier.is_some() {
            self.go_billing();
        } else {
            self.screen = Screen::SignIn;
            self.pin_step = false;
        }
    }

    fn still_open(&self) -> bool {
        match &self.staff.opened {
            Some(Opened::Owner { at, .. }) => at.elapsed() < OPEN_FOR,
            Some(Opened::Online(o)) => o.counts(),
            None => false,
        }
    }

    pub(super) fn key_people(&mut self, k: Key, m: Mods) {
        if let (Some(n), Key::Enter) = (self.staff.ask.as_ref().map(String::len), &k) {
            if !self.is_a_pin(n) {
                self.staff.ask = Some(String::new());
                return;
            }
        }
        if let Some(pin) = &mut self.staff.ask {
            match k {
                Key::Esc => self.close_people(),
                Key::Backspace => drop(pin.pop()),
                Key::Char(ref c) if !m.ctrl && !m.alt && digit(c).is_some() && pin.len() < 9 => {
                    pin.push_str(c);
                    self.clear_msg();
                }
                Key::Enter => {
                    let (pin, now) = (std::mem::take(pin), self.clock.now());
                    let Some(id) = self.cashier.as_ref().map(|c| c.id) else { return };
                    match self.store.check_owner(id, &pin, now) {
                        Ok(()) => {
                            self.staff.ask = None;
                            self.staff.opened = Some(Opened::Owner { id, pin, at: Instant::now() });
                            self.clear_msg();
                        }
                        Err(e) => self.say_pin(e, false),
                    }
                }
                _ => {}
            }
            return;
        }
        if !self.still_open() {
            // nobody was here for some minutes
            if self.setup.is_some() {
                self.pins_again();
            } else {
                self.close_people();
            }
            self.show_toast(Toast::Msg(Msg::TookTooLong, String::new()));
            return;
        }
        if self.staff.form.is_some() {
            if k == Key::Esc {
                self.staff.form = None;
                self.clear_msg();
            } else if self.key_form(&k, m) && self.same_twice() {
                self.save_new_pin();
            }
            return;
        }
        let sure = std::mem::take(&mut self.staff.sure);
        match k {
            // in the setup there is nothing to go back to
            Key::Esc if self.setup.is_some() => self.clear_msg(),
            Key::F(10) if self.setup.is_some() => self.pins_done(),
            Key::Esc => self.close_people(),
            Key::Up => {
                self.staff.cur = self.staff.cur.saturating_sub(1);
                self.clear_msg();
            }
            Key::Down => {
                self.staff.cur = (self.staff.cur + 1).min(self.staff.rows.len().saturating_sub(1));
                self.clear_msg();
            }
            Key::Enter if !self.staff.rows.is_empty() => {
                self.staff.form = Some(PinForm::blank(None));
                self.clear_msg();
            }
            Key::Delete if self.staff.rows.get(self.staff.cur).is_some_and(|p| p.has_pin) => {
                if sure {
                    self.take_pin_away();
                } else {
                    self.staff.sure = true;
                    self.clear_msg();
                }
            }
            _ => {}
        }
    }

    /// Does `what` with what the list was opened with.
    fn as_opened(&mut self, what: impl FnOnce(&mut dyn TillStore, By, Stamp) -> Result<(), StaffFail>) -> Result<(), StaffFail> {
        let now = self.clock.now();
        let by = match &self.staff.opened {
            Some(Opened::Owner { id, pin, .. }) => By::Owner { id: *id, pin },
            Some(Opened::Online(o)) => By::SignedIn(o),
            None => return Err(StaffFail::NotAllowed),
        };
        what(&mut *self.store, by, now)
    }

    fn save_new_pin(&mut self) {
        let (Some(who), Some(f)) = (self.staff.rows.get(self.staff.cur).cloned(), &self.staff.form) else { return };
        let new = f.new.clone();
        match self.as_opened(|s, by, now| s.set_pin(who.id, &new, by, now)) {
            Ok(()) => {
                if let Some(Opened::Owner { id, pin, .. }) = &mut self.staff.opened {
                    if *id == who.id {
                        *pin = new;
                    }
                }
                self.staff.form = None;
                self.clear_msg();
                self.refresh_staff();
                if let Some(next) = self.staff.rows.iter().position(|p| !p.has_pin) {
                    self.staff.cur = next;
                }
                self.show_toast(Toast::Msg(Msg::PinSaved, who.name));
            }
            Err(e) => {
                if let Some(f) = &mut self.staff.form {
                    f.back_to(1);
                }
                self.say_pin(e, false);
            }
        }
    }

    fn take_pin_away(&mut self) {
        let Some(who) = self.staff.rows.get(self.staff.cur).cloned() else { return };
        match self.as_opened(|s, by, now| s.clear_pin(who.id, by, now)) {
            Ok(()) => {
                self.refresh_staff();
                self.show_toast(Toast::Msg(Msg::PinGone, who.name));
            }
            Err(e) => self.say_pin(e, false),
        }
    }

    // ------------------------------------------------------------------ the shop's sign-in

    /// After each word from the network thread: did somebody sign in with their password just now?
    pub(super) fn follow_sign_in(&mut self, seen: Option<OnlineSignIn>) {
        if seen.is_some() && seen != self.staff.online {
            self.staff.online = seen;
            self.staff.follow = true;
        }
        if self.setup.is_some_and(|s| s != setup::Step::Pins) {
            return; // not their turn yet (`pins_after_sign_in`)
        }
        let Some(who) = self.staff.online.clone().filter(|w| self.staff.follow && w.counts()) else { return };
        if !matches!(self.screen, Screen::SignIn | Screen::ShopSignIn) || (self.screen == Screen::ShopSignIn && !self.si_confirm) {
            return;
        }
        let people = self.store.people();
        if people.is_empty() {
            return; // the list is still coming
        }
        let found = people.iter().find(|p| p.on && p.user_id == who.user_id());
        let asked = self.si_confirm;
        match found {
            // for a PIN; or the till was linked just now, or again, and they have none
            Some(p) if (asked || !p.has_pin) && (p.may_bill() || p.rights.owner()) => {
                self.staff.follow = false;
                self.leave_shop_sign_in();
                self.staff.ask = None;
                self.staff.opened = Some(Opened::Online(who));
                self.open_people();
            }
            // it may be in the list that comes next
            None if asked => self.set_msg(Msg::NotOfThisShop, ""),
            Some(_) if asked => {
                self.staff.follow = false;
                self.set_msg(Msg::NotOnThisPc, "");
            }
            _ => self.staff.follow = false,
        }
    }

    /// In the setup: whoever has just signed in goes on with the PINs. False: the password is needed.
    pub(super) fn pins_after_sign_in(&mut self) -> bool {
        let Some(who) = self.staff.online.clone().filter(OnlineSignIn::counts) else { return false };
        self.staff.follow = false;
        let there = self.store.people().iter().any(|p| p.on && p.user_id == who.user_id() && (p.may_bill() || p.rights.owner()));
        if there {
            self.si_confirm = false;
            self.staff.opened = Some(Opened::Online(who));
            self.open_people();
        } else {
            self.set_msg(Msg::NotOnThisPc, "");
        }
        there
    }

    /// F8 on the sign-in screen: the password once more, for a first or a forgotten PIN.
    pub(super) fn open_shop_sign_in(&mut self) {
        use crate::sync::Phase;
        let Some(phase) = self.net.as_ref().map(|n| n.phase) else { return };
        if phase == Phase::Failed {
            // the network part did not start: the password could not be checked
            let why = self.net.as_ref().map(|n| n.error.clone()).unwrap_or_default();
            self.show_toast(Toast::Msg(Msg::ServerSetup, why));
        }
        if !phase.needs_sign_in() && phase != Phase::Linked {
            return;
        }
        self.si_confirm = phase == Phase::Linked;
        self.staff.follow = false;
        self.clear_msg();
        self.pin.clear();
        self.screen = Screen::ShopSignIn;
        self.si_field = if self.si_email.is_empty() { 0 } else { 1 };
    }

    pub(super) fn leave_shop_sign_in(&mut self) {
        self.si_password.clear();
        self.si_email.clear();
        self.si_field = 0;
        self.si_confirm = false;
        self.clear_msg();
        self.screen = Screen::SignIn;
    }

    // ------------------------------------------------------------------ mouse

    pub(super) fn pick_person(&mut self, what: &str, i: usize) {
        match (what, self.screen, self.dialog) {
            ("user", Screen::Billing, Dialog::None) if self.qty_edit.is_none() => self.open_menu(),
            ("user", Screen::Billing, Dialog::UserMenu) => self.dialog = Dialog::None,
            ("menu", _, Dialog::UserMenu) => self.menu_pick(i),
            ("switch", _, Dialog::SwitchPerson) if i < self.cashiers.len() => {
                self.cashier_sel = i;
                self.pin.clear();
                self.clear_msg();
            }
            ("pin-field", _, _) => {
                let to = |f: &PinForm| i.clamp(f.first(), 2);
                if self.staff.form.as_ref().is_some_and(|f| f.field != to(f)) && self.new_pin_stands() {
                    if let Some(f) = &mut self.staff.form {
                        f.field = to(f);
                    }
                }
            }
            ("person" | "person-set" | "person-del", Screen::People, _) if self.staff.ask.is_none() && self.staff.form.is_none() && i < self.staff.rows.len() => {
                if i != self.staff.cur {
                    self.staff.sure = false;
                    self.clear_msg();
                }
                self.staff.cur = i;
                match what {
                    "person-set" => self.key_people(Key::Enter, Mods::default()),
                    "person-del" => self.key_people(Key::Delete, Mods::default()),
                    _ => {}
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
#[path = "people_tests.rs"]
mod tests;
