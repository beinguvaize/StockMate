//! --selftest and --shots: drive the real window headlessly with synthetic key events
//! through the software renderer. Same code paths as a real keyboard, minus winit.

use crate::app::Till;
use crate::clock::{FixedClock, Stamp};
use crate::headless;
use crate::money::{GST, INR};
use crate::store::MemoryStore;
use crate::ui::{self, Ui};
use crate::{TillWindow, S};
use slint::platform::software_renderer::MinimalSoftwareWindow;
use slint::platform::{Key as SK, WindowEvent};
use slint::{ComponentHandle, Model, SharedString};
use std::path::PathBuf;
use std::rc::Rc;

pub struct Driver {
    pub win: Rc<MinimalSoftwareWindow>,
    pub ui: TillWindow,
    pub h: Rc<Ui>,
    pub clock: Rc<FixedClock>,
    pub w: u32,
    pub h_px: u32,
}

pub fn start() -> Driver {
    crate::fonts::install();
    let platform = headless::install();
    let ui = TillWindow::new().expect("window");
    let clock = Rc::new(FixedClock::at(Stamp { year: 2026, month: 12, day: 12, hour: 9, minute: 2, weekday: 6 }));
    let till = Till::new(Box::new(MemoryStore::sample()), clock.clone(), INR, GST);
    let h = ui::wire(&ui, till);
    let win = platform.windows.borrow()[0].clone();
    win.set_size(slint::PhysicalSize::new(1366, 768));
    ui.show().expect("show");
    ui.invoke_refocus();
    Driver { win, ui, h, clock, w: 1366, h_px: 768 }
}

impl Driver {
    fn ev(&self, text: SharedString, down: bool) {
        let e = if down { WindowEvent::KeyPressed { text } } else { WindowEvent::KeyReleased { text } };
        self.win.dispatch_event(e);
    }
    pub fn key(&self, k: SK) {
        self.ev(k.into(), true);
        self.ev(k.into(), false);
    }
    pub fn text(&self, t: &str) {
        self.ev(t.into(), true);
        self.ev(t.into(), false);
    }
    /// Types one code point at a time (as a keyboard or IME commit would).
    pub fn typ(&self, s: &str) {
        for c in s.chars() {
            self.text(&c.to_string());
        }
    }
    fn with(&self, m: SK, t: &str) {
        self.ev(m.into(), true);
        self.text(t);
        self.ev(m.into(), false);
    }
    pub fn alt(&self, t: &str) {
        self.with(SK::Alt, t);
    }
    pub fn ctrl(&self, t: &str) {
        self.with(SK::Control, t);
    }
    pub fn shift_key(&self, k: SK) {
        self.ev(SK::Shift.into(), true);
        self.key(k);
        self.ev(SK::Shift.into(), false);
    }
    pub fn s(&self) -> S<'_> {
        self.ui.global::<S>()
    }
    pub fn shot(&self, dir: &std::path::Path, name: &str) {
        let p = dir.join(format!("{name}.png"));
        headless::snapshot(&self.win, self.w, self.h_px, &p).expect("write png");
        println!("shot {}", p.display());
    }
    pub fn size(&mut self, w: u32, h: u32) {
        self.w = w;
        self.h_px = h;
        self.win.set_size(slint::PhysicalSize::new(w, h));
    }
    /// Adds an item the way a cashier does: type, Enter.
    pub fn add(&self, q: &str) {
        self.typ(q);
        self.key(SK::Return);
    }
}

// ---------------------------------------------------------------------------- selftest

struct Checks {
    pass: u32,
    fail: u32,
}

impl Checks {
    fn check(&mut self, name: &str, ok: bool, detail: impl AsRef<str>) {
        if ok {
            self.pass += 1;
        } else {
            self.fail += 1;
        }
        println!("{} {name}  {}", if ok { "PASS" } else { "FAIL" }, detail.as_ref());
    }
}

pub fn selftest() -> i32 {
    let d = start();
    let mut c = Checks { pass: 0, fail: 0 };
    let s = d.s();
    let t0 = std::time::Instant::now();

    // ---- sign in
    c.check("starts on sign in, key sink focused", s.get_screen() == 0 && d.ui.get_sink_has_focus(), format!("screen={}", s.get_screen()));
    d.text("1");
    d.typ("2222");
    d.key(SK::Return);
    c.check("wrong PIN refused", s.get_screen() == 0 && s.get_msg() == 1 && s.get_pin_len() == 0, format!("screen={} msg={}", s.get_screen(), s.get_msg()));
    d.typ("1111");
    d.key(SK::Return);
    c.check("PIN 1111 opens the open-shift screen", s.get_screen() == 1, format!("screen={}", s.get_screen()));
    c.check("shift figures empty before the shift opens", !s.get_shift_open(), format!("shift_open={}", s.get_shift_open()));

    // ---- open shift: 6 x 500, 5 x 200, coins 140
    d.typ("6");
    d.key(SK::Tab);
    d.typ("5");
    for _ in 0..5 {
        d.key(SK::Tab);
    }
    d.typ("140");
    c.check("note count adds up", s.get_opening_total() == "₹4,140.00", s.get_opening_total());
    d.key(SK::Return);
    c.check("Enter starts the shift: billing, search focused", s.get_screen() == 2 && d.ui.get_search_has_focus(), format!("screen={} search_focus={}", s.get_screen(), d.ui.get_search_has_focus()));
    c.check("top bar shift figures are real (zero)", s.get_shift_open() && s.get_shift_total() == "₹0.00" && s.get_shift_bills() == 0, format!("{} / {}", s.get_shift_total(), s.get_shift_bills()));

    // ---- Alt+digit must not type into the search box
    d.alt("1");
    c.check("Alt+1 on billing does not type into search", s.get_search_text().is_empty(), format!("search='{}'", s.get_search_text()));

    // ---- add 5 items, one Malayalam, one by barcode, one with the 2* prefix
    d.typ("atta 5");
    c.check("typing opens the result list", s.get_drop_open() && s.get_drop().row_count() >= 1, format!("rows={}", s.get_drop().row_count()));
    d.key(SK::Return);
    d.add("വെളിച്ചെ");
    let toor = d.h.till.borrow().store.search_products("Toor dal 1 kg", 1).0[0].barcode.clone();
    d.typ(&toor);
    c.check("a barcode opens no list", !s.get_drop_open(), format!("drop_open={}", s.get_drop_open()));
    d.key(SK::Return);
    d.add("2*sugar 1");
    d.add("tea powder 250");
    let lines = s.get_lines();
    c.check("5 lines in the cart", lines.row_count() == 5, format!("lines={}", lines.row_count()));
    c.check("Malayalam line added", lines.row_data(1).map(|l| l.name == "വെളിച്ചെണ്ണ 1L").unwrap_or(false), lines.row_data(1).map(|l| l.name.to_string()).unwrap_or_default());
    c.check("barcode line added", lines.row_data(2).map(|l| l.code == "DAL-TR1").unwrap_or(false), lines.row_data(2).map(|l| l.code.to_string()).unwrap_or_default());
    c.check("2* prefix gives qty 2", lines.row_data(3).map(|l| l.qty == "2").unwrap_or(false), lines.row_data(3).map(|l| l.qty.to_string()).unwrap_or_default());
    c.check("search cleared and still focused after adds", s.get_search_text().is_empty() && d.ui.get_search_has_focus(), format!("search='{}'", s.get_search_text()));
    c.check("total after 5 items", s.get_total() == "₹897.00", s.get_total());

    // ---- change qty of line 1 with F4
    for _ in 0..4 {
        d.key(SK::UpArrow);
    }
    c.check("arrow keys move the cart cursor", s.get_cart_cur() == 0, format!("cur={}", s.get_cart_cur()));
    d.key(SK::F4);
    c.check("F4 opens the qty dialog, focus leaves the search box", s.get_dialog() == 1 && !d.ui.get_search_has_focus() && d.ui.get_sink_has_focus(), format!("dialog={} search_focus={}", s.get_dialog(), d.ui.get_search_has_focus()));
    d.key(SK::F8);
    c.check("F8 is swallowed while a dialog is open", s.get_dialog() == 1 && s.get_held_count() == 0, format!("dialog={} held={}", s.get_dialog(), s.get_held_count()));
    d.key(SK::Tab);
    d.key(SK::Tab);
    d.typ("3");
    c.check("typing replaces the selected quantity", s.get_q_qty() == "3" && s.get_search_text().is_empty(), format!("q_qty={} search='{}'", s.get_q_qty(), s.get_search_text()));
    d.key(SK::Return);
    c.check("Enter applies qty 3 and closes", s.get_dialog() == 0 && s.get_lines().row_data(0).map(|l| l.qty == "3").unwrap_or(false), format!("dialog={}", s.get_dialog()));
    c.check("focus back in search after the dialog", d.ui.get_search_has_focus(), "");
    c.check("total after qty change", s.get_total() == "₹1,467.00", s.get_total());

    // ---- hold, start another bill, recall
    d.key(SK::F8);
    c.check("F8 holds the bill", s.get_lines().row_count() == 0 && s.get_held_count() == 1, format!("lines={} held={}", s.get_lines().row_count(), s.get_held_count()));
    d.text("x");
    c.check("next key hides the toast", !s.get_toast(), format!("toast={}", s.get_toast()));
    d.key(SK::Escape);
    d.add("glucose biscuits 100");
    d.key(SK::F7);
    c.check("F7 opens held bills", s.get_dialog() == 3 && s.get_held().row_count() == 1, format!("dialog={}", s.get_dialog()));
    d.key(SK::Return);
    c.check("recall brings the 5-line bill back", s.get_lines().row_count() == 5 && s.get_total() == "₹1,467.00", format!("lines={} total={}", s.get_lines().row_count(), s.get_total()));
    c.check("the open bill was held first, nothing lost", s.get_held_count() == 1 && s.get_held().row_data(0).map(|h| h.items == 1).unwrap_or(false), format!("held={}", s.get_held_count()));

    // ---- pay: UPI 1,000 + cash 500 tendered
    d.key(SK::F10);
    c.check("F10 opens payment", s.get_dialog() == 2 && s.get_p_total() == "₹1,467.00", format!("dialog={} total={}", s.get_dialog(), s.get_p_total()));
    d.alt("2");
    c.check("Alt+2 picks UPI", s.get_p_method() == 1, format!("method={}", s.get_p_method()));
    d.typ("1000");
    d.text("+");
    c.check("+ adds a UPI split, back to cash", s.get_p_splits().row_count() >= 1 && s.get_p_method() == 0, format!("splits={} method={}", s.get_p_splits().row_count(), s.get_p_method()));
    d.typ("500");
    c.check("change shown for cash", s.get_p_change() == "₹33.00" && s.get_p_left() == "₹0.00", format!("change={} left={}", s.get_p_change(), s.get_p_left()));
    d.alt("4");
    c.check("credit refused without a customer", s.get_p_method() == 0 && s.get_msg() == 6, format!("method={} msg={}", s.get_p_method(), s.get_msg()));
    d.key(SK::Return);
    c.check("Enter saves: dialog closed, cart empty", s.get_dialog() == 0 && s.get_lines().row_count() == 0, format!("dialog={} lines={}", s.get_dialog(), s.get_lines().row_count()));
    c.check("saved toast with bill number, total and change", s.get_toast() && s.get_toast_kind() == 0 && s.get_toast_bill() == "C1/26-27/1" && s.get_toast_total() == "₹1,467.00" && s.get_toast_change() == "₹33.00", format!("{} {} {}", s.get_toast_bill(), s.get_toast_total(), s.get_toast_change()));
    c.check("next bill number shown", s.get_bill_no() == "C1/26-27/2", s.get_bill_no());
    c.check("shift figures count the saved bill", s.get_shift_total() == "₹1,467.00" && s.get_shift_bills() == 1, format!("{} / {}", s.get_shift_total(), s.get_shift_bills()));
    c.check("search focused for the next customer", d.ui.get_search_has_focus(), "");
    {
        let t = d.h.till.borrow();
        let b = &t.store.shift_bills()[0];
        c.check("stored payments: UPI 1,000 + cash 467, change 33", b.payments == vec![(crate::store::Method::Upi, 100_000), (crate::store::Method::Cash, 46_700)] && b.change == 3_300, format!("{:?} change={}", b.payments, b.change));
    }

    // ---- customer, close shift
    d.key(SK::F3);
    d.typ("ra");
    c.check("customer search filters", s.get_dialog() == 4 && s.get_c_rows().row_count() == 3, format!("rows={}", s.get_c_rows().row_count()));
    d.key(SK::Return);
    c.check("Enter uses the customer", s.get_dialog() == 0 && s.get_has_customer() && s.get_cust_name() == "Ramesh K.", s.get_cust_name());
    d.key(SK::F12);
    c.check("F12 opens close shift", s.get_screen() == 3 && d.ui.get_sink_has_focus(), format!("screen={}", s.get_screen()));
    c.check("expected cash = opening + cash sales", s.get_cs_expected() == "₹4,607.00", s.get_cs_expected());
    d.key(SK::Escape);
    c.check("Esc goes back to billing with search focused", s.get_screen() == 2 && d.ui.get_search_has_focus(), "");

    let ms = t0.elapsed().as_millis();
    println!("selftest: {} passed, {} failed ({} ms, {})", c.pass, c.fail, ms, headless::mem_line());
    if c.fail == 0 {
        0
    } else {
        1
    }
}

// ---------------------------------------------------------------------------- shots

pub fn shots(dir: PathBuf) -> i32 {
    std::fs::create_dir_all(&dir).expect("create shots dir");
    let mut d = start();

    d.shot(&dir, "01-sign-in");
    d.text("1");
    d.typ("11");
    d.shot(&dir, "01b-sign-in-pin");
    d.typ("11");
    d.key(SK::Return);
    // count the opening cash: 6x500 5x200 10x100 8x50 10x20 10x10 + 140 coins = 5,840 (matches last close)
    for (i, v) in ["6", "5", "10", "8", "10", "10", "140"].iter().enumerate() {
        if i > 0 {
            d.key(SK::Tab);
        }
        d.typ(v);
    }
    d.key(SK::UpArrow);
    d.key(SK::UpArrow);
    d.shot(&dir, "02-open-shift");
    d.key(SK::Return);
    d.shot(&dir, "03-billing-empty");

    // the mockup's mid-bill
    for q in ["wheat atta 5", "बासमती", "2*വെളിച്ചെ", "toor dal 1", "2*sugar 1", "iodised", "tea powder 250", "4*glucose biscuits 250", "detergent powder 1 kg"] {
        d.add(q);
    }
    d.key(SK::F6);
    d.typ("20");
    d.key(SK::Return);
    d.key(SK::F3);
    d.typ("ram");
    d.key(SK::Return);
    d.shot(&dir, "04-billing-mid-bill");
    d.size(1920, 1080);
    d.shot(&dir, "04b-billing-mid-bill-1920x1080");
    d.size(1366, 768);

    d.typ("sun");
    d.shot(&dir, "05-search-results");
    d.size(1920, 1080);
    d.shot(&dir, "05b-search-results-1920x1080");
    d.size(1366, 768);
    d.key(SK::Escape);

    for _ in 0..6 {
        d.key(SK::UpArrow);
    }
    d.key(SK::F4);
    d.shot(&dir, "06-qty-rate-dialog");
    d.key(SK::Escape);

    d.key(SK::F10);
    d.alt("2");
    d.typ("1000");
    d.text("+");
    d.typ("1000");
    d.shot(&dir, "07-payment");
    d.key(SK::Return);
    d.shot(&dir, "08-bill-saved");

    // three held bills at different times, then one on screen
    d.clock.advance_minutes(100);
    d.add("3*glucose biscuits 100");
    d.add("tea powder 100");
    d.add("sugar 1");
    d.key(SK::F8);
    d.clock.advance_minutes(23);
    d.key(SK::F3);
    d.typ("meena");
    d.key(SK::Return);
    for q in ["rice premium 5", "toor dal 1", "2*sugar 1", "milk 1", "bread 400", "eggs 12"] {
        d.add(q);
    }
    d.key(SK::F8);
    d.clock.advance_minutes(26);
    d.add("2*iodised");
    d.key(SK::F8);
    d.text("x");
    d.key(SK::Escape);
    for q in ["wheat atta 5", "ചായപ്പൊടി", "हल्दी"] {
        d.add(q);
    }
    d.key(SK::F7);
    d.shot(&dir, "09-held-bills");
    d.key(SK::Escape);

    d.key(SK::F3);
    d.typ("ra");
    d.shot(&dir, "10-customer");
    d.ctrl("n");
    d.key(SK::Tab);
    d.typ("9000012345");
    d.shot(&dir, "10b-customer-quick-add");
    d.key(SK::Escape);
    d.key(SK::Escape);

    for (i, name) in ["11a-offline", "11b-sending", "11c-checking", "11d-needs-owner"].iter().enumerate() {
        let _ = i;
        d.key(SK::F11);
        d.shot(&dir, name);
    }
    d.key(SK::F11); // back to synced
    d.shift_key(SK::F11);
    d.shot(&dir, "15-printer-drawer-problem");
    d.shift_key(SK::F11);

    d.clock.advance_minutes(560);
    d.key(SK::F12);
    d.typ("5000");
    d.key(SK::Tab);
    d.typ("Gave change twice on one bill");
    d.shot(&dir, "13-close-shift");
    d.key(SK::Escape);

    d.ev(SK::Control.into(), true);
    d.ev(SK::Shift.into(), true);
    d.text("A");
    d.ev(SK::Shift.into(), false);
    d.ev(SK::Control.into(), false);
    d.shot(&dir, "16-about");
    d.key(SK::Escape);

    println!("shots: done ({})", headless::mem_line());
    0
}
