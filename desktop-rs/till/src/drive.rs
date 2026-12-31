//! --selftest and --shots: drive the real window headlessly with synthetic key events
//! through the software renderer. Same code paths as a real keyboard, minus winit.
//!
//! The self-test runs on a real encrypted database file in a temp folder (key from a
//! test key file: the OS credential store is probed separately), and restarts the store
//! mid-flow. The screenshots use the in-memory sample store.

use crate::app::Till;
use crate::backups::Backups;
use crate::clock::{Clock, FixedClock, Stamp};
use crate::fitcheck::{on_the_border, SIZES};
use crate::headless;
use crate::money::{GST, INR};
use crate::secure::{open_till_store, probe_os_store, KeySource, OpenFail};
use crate::store::{MemoryStore, TillStore};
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

pub fn sample_clock() -> Rc<FixedClock> {
    Rc::new(FixedClock::at(Stamp::civil(2026, 12, 12, 9, 2, 330)))
}

pub fn start(store: Box<dyn TillStore>, clock: Rc<FixedClock>) -> Driver {
    start_with(store, clock, None, None)
}

pub(crate) fn start_with(store: Box<dyn TillStore>, clock: Rc<FixedClock>, sync: Option<crate::sync::SyncHandle>, backups: Option<Rc<Backups>>) -> Driver {
    // tests see settled frames only, unless a motion check turned motion on
    if crate::motion::test_mode() == crate::motion::TestMode::Real {
        crate::motion::set_test_mode(crate::motion::TestMode::Off);
    }
    crate::fonts::install();
    let platform = headless::install();
    let ui = TillWindow::new().expect("window");
    let mut till = Till::new(store, clock.clone(), INR, GST);
    till.demo_keys = true;
    let h = ui::wire_with(&ui, till, sync, backups);
    let win = platform.windows.borrow().last().expect("window").clone();
    win.set_size(slint::PhysicalSize::new(1366, 768));
    ui.show().expect("show");
    ui.invoke_refocus();
    Driver { win, ui, h, clock, w: 1366, h_px: 768 }
}

impl Driver {
    pub fn ev(&self, text: SharedString, down: bool) {
        let e = if down { WindowEvent::KeyPressed { text } } else { WindowEvent::KeyReleased { text } };
        self.win.dispatch_event(e);
    }
    /// A key as a cashier presses it: Enter on the question before a pay-out only after reading it.
    pub fn key(&self, k: SK) {
        if matches!(k, SK::Return) {
            let wait = self.h.till.borrow().r_reading();
            std::thread::sleep(wait);
        }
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
    pub fn ctrl_shift(&self, t: &str) {
        self.ev(SK::Control.into(), true);
        self.with(SK::Shift, t);
        self.ev(SK::Control.into(), false);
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

fn selftest_dir() -> std::path::PathBuf {
    std::env::temp_dir().join(format!("bookledger-till-selftest-{}", std::process::id()))
}

fn open_selftest_store(clock: &FixedClock) -> Result<crate::store::SqlStore, OpenFail> {
    let dir = selftest_dir();
    open_till_store(&dir, &KeySource::TestFile(dir.join("test.key")), clock.now().unix)
}

pub fn selftest() -> i32 {
    let mut c = Checks { pass: 0, fail: 0 };
    // The OS credential store (Windows Credential Manager / macOS Keychain): write,
    // read back, delete a throwaway entry. TILL_KEYRING_OPTIONAL=1 (CI without a
    // logged-in user session) reports a failure without failing the run.
    match probe_os_store() {
        Ok(()) => c.check("OS credential store: write, read back, delete", true, ""),
        Err(e) if std::env::var("TILL_KEYRING_OPTIONAL").as_deref() == Ok("1") => println!("SKIP OS credential store unusable here: {e}"),
        Err(e) => c.check("OS credential store: write, read back, delete", false, e),
    }
    let _ = std::fs::remove_dir_all(selftest_dir());
    crate::logfile::install();
    let clock = sample_clock();
    let store = match open_selftest_store(&clock) {
        Ok(st) => st,
        Err(e) => {
            println!("FAIL open encrypted test database  {e:?}");
            return 1;
        }
    };
    crate::logfile::open(&selftest_dir(), 330);
    let d = start(Box::new(store), clock);
    d.h.till.borrow_mut().demo_keys = false;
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

    // ---- Tab: the highlighted line's quantity edited in place
    let qty_of = |i: usize| s.get_lines().row_data(i).map(|l| l.qty.to_string()).unwrap_or_default();
    d.add("onion loose");
    c.check("the line just added is highlighted", s.get_cart_cur() == 5 && s.get_lines().row_count() == 6, format!("cur={}", s.get_cart_cur()));
    d.key(SK::Tab);
    c.check(
        "Tab edits that line's quantity in place, selected, focus off the search box",
        s.get_qe_active() && s.get_qe_line() == 5 && s.get_qe_text() == "1" && s.get_qe_fresh() && !d.ui.get_search_has_focus() && d.ui.get_sink_has_focus(),
        format!("active={} line={} text={} fresh={}", s.get_qe_active(), s.get_qe_line(), s.get_qe_text(), s.get_qe_fresh()),
    );
    d.typ("0.5");
    d.key(SK::Return);
    c.check(
        "a weighed item takes 0.5; Enter confirms, focus back in search",
        !s.get_qe_active() && qty_of(5) == "0.5" && d.ui.get_search_has_focus() && s.get_search_text().is_empty(),
        format!("qty={} active={} search='{}'", qty_of(5), s.get_qe_active(), s.get_search_text()),
    );
    d.key(SK::Tab);
    d.typ("1.250");
    d.key(SK::Tab);
    c.check("thousandths taken, Tab confirms too", !s.get_qe_active() && qty_of(5) == "1.25", qty_of(5));
    d.key(SK::Tab);
    d.typ("7");
    d.key(SK::Escape);
    c.check("Esc puts the old quantity back", !s.get_qe_active() && qty_of(5) == "1.25" && d.ui.get_search_has_focus(), qty_of(5));
    d.key(SK::UpArrow);
    d.key(SK::Tab);
    d.typ("1.5");
    d.key(SK::Return);
    c.check(
        "a packet item refuses a decimal: stays editing with a message",
        s.get_qe_active() && s.get_qe_line() == 4 && s.get_qe_msg() == 1 && s.get_qe_text() == "1.5" && qty_of(4) == "1",
        format!("active={} line={} msg={} text={} qty={}", s.get_qe_active(), s.get_qe_line(), s.get_qe_msg(), s.get_qe_text(), qty_of(4)),
    );
    for _ in 0..3 {
        d.key(SK::Backspace);
    }
    d.typ("0");
    d.key(SK::Return);
    c.check("0 is refused with the Del hint, still editing", s.get_qe_active() && s.get_qe_msg() == 2 && qty_of(4) == "1", format!("msg={} qty={}", s.get_qe_msg(), qty_of(4)));
    d.key(SK::Backspace);
    d.typ("2");
    d.key(SK::UpArrow);
    c.check(
        "Up confirms and moves to the line above, still editing",
        qty_of(4) == "2" && s.get_qe_active() && s.get_qe_line() == 3 && s.get_cart_cur() == 3 && s.get_qe_fresh(),
        format!("qty={} line={} cur={}", qty_of(4), s.get_qe_line(), s.get_cart_cur()),
    );
    d.key(SK::DownArrow);
    d.typ("1");
    d.key(SK::DownArrow);
    c.check("Down confirms and moves to the line below", qty_of(4) == "1" && s.get_qe_active() && s.get_qe_line() == 5, format!("qty={} line={}", qty_of(4), s.get_qe_line()));
    d.key(SK::Escape);
    c.check("focus back in search after the edit", !s.get_qe_active() && d.ui.get_search_has_focus(), "");
    s.invoke_pick("line-qty".into(), 1);
    c.check("a click on a quantity starts the same edit", s.get_qe_active() && s.get_qe_line() == 1 && s.get_cart_cur() == 1, format!("line={}", s.get_qe_line()));
    d.key(SK::Escape);
    d.typ("sun");
    d.key(SK::Tab);
    c.check("Tab with the result list showing does not edit", !s.get_qe_active() && s.get_drop_open() && s.get_search_text() == "sun", format!("active={} search='{}'", s.get_qe_active(), s.get_search_text()));
    d.key(SK::Escape);
    d.key(SK::F4);
    d.key(SK::Tab);
    c.check("Tab in a dialog keeps the dialog's meaning", s.get_dialog() == 1 && !s.get_qe_active() && s.get_q_field() == 1, format!("dialog={} q_field={}", s.get_dialog(), s.get_q_field()));
    d.key(SK::Escape);
    let lines_before = s.get_lines().row_count();
    d.typ(&toor);
    d.key(SK::Return);
    c.check(
        "a scanner's digits + Enter still add the item",
        !s.get_qe_active() && s.get_lines().row_count() == lines_before && qty_of(2) == "2" && s.get_cart_cur() == 2,
        format!("lines={} toor qty={}", s.get_lines().row_count(), qty_of(2)),
    );
    d.text("-");
    for _ in 0..3 {
        d.key(SK::DownArrow);
    }
    d.key(SK::Delete);
    c.check("back to the 5-line bill", s.get_lines().row_count() == 5 && s.get_total() == "₹1,467.00", format!("lines={} total={}", s.get_lines().row_count(), s.get_total()));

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

    // ---- pay: UPI 1,000 + cash 500 tendered, in the payment panel (no dialog)
    let bill_view = |d: &Driver| {
        let s = d.s();
        let lines: Vec<String> = s.get_lines().iter().map(|l| format!("{} {} {}", l.name, l.qty, l.amount)).collect();
        format!("{lines:?} cur={} total={} search='{}' held={} cust={}", s.get_cart_cur(), s.get_total(), s.get_search_text(), s.get_held_count(), s.get_cust_name())
    };
    d.key(SK::UpArrow);
    d.typ("sun");
    let before = bill_view(&d);
    d.key(SK::F10);
    c.check(
        "F10 opens the payment panel in the rail's place: nothing dimmed, bill locked",
        s.get_dialog() == 2 && s.get_p_total() == "₹1,467.00" && d.ui.get_dim_opacity() == 0.0 && d.ui.get_bill_locked() && !s.get_drop_open() && d.ui.get_sink_has_focus(),
        format!("dialog={} total={} dim={} locked={} drop={}", s.get_dialog(), s.get_p_total(), d.ui.get_dim_opacity(), d.ui.get_bill_locked(), s.get_drop_open()),
    );
    c.check(
        "an empty amount: no change due, Save bill (no printer set)",
        s.get_p_state() == 0 && d.ui.get_pay_save_label() == "Save bill" && s.get_p_change() == "₹0.00",
        format!("state={} label='{}'", s.get_p_state(), d.ui.get_pay_save_label()),
    );
    for k in [SK::Delete, SK::UpArrow, SK::DownArrow, SK::Tab, SK::F4, SK::F6, SK::F8, SK::F3] {
        d.key(k);
    }
    d.text("-");
    d.typ("x");
    c.check("paying: keys do not edit, move, hold or search the bill", bill_view(&d) == before && s.get_dialog() == 2 && !s.get_qe_active(), bill_view(&d));
    s.invoke_pick("line".into(), 0);
    s.invoke_pick("line-qty".into(), 2);
    s.invoke_press("Del".into());
    s.invoke_press("F8".into());
    c.check("paying: clicks on rows, quantities and buttons change nothing", bill_view(&d) == before && s.get_dialog() == 2 && !s.get_qe_active(), bill_view(&d));
    d.key(SK::Escape);
    c.check(
        "Esc: back to the bill exactly as it was, rail back, search and its list back",
        s.get_dialog() == 0 && bill_view(&d) == before && !d.ui.get_bill_locked() && d.ui.get_search_has_focus() && s.get_drop_open(),
        format!("dialog={} {}", s.get_dialog(), bill_view(&d)),
    );
    d.key(SK::Escape); // clears "sun"
    d.key(SK::F10);
    d.alt("2");
    c.check("Alt+2 picks UPI", s.get_p_method() == 1, format!("method={}", s.get_p_method()));
    d.typ("1000");
    c.check(
        "less than the total: part payment shown, Save says keep it and take the rest",
        s.get_p_state() == 2 && s.get_p_after() == "₹467.00" && d.ui.get_pay_save_label() == "Keep ₹1,000.00, take the rest",
        format!("state={} after={} label='{}'", s.get_p_state(), s.get_p_after(), d.ui.get_pay_save_label()),
    );
    d.text("+");
    c.check(
        "+ adds a UPI split, back to cash; the split bar shows what is left",
        s.get_p_splits().row_count() >= 1 && s.get_p_method() == 0 && s.get_p_split_count() == 1 && s.get_p_left_before() == "₹467.00" && s.get_p_state() == 0,
        format!("splits={} method={} left={}", s.get_p_splits().row_count(), s.get_p_method(), s.get_p_left_before()),
    );
    d.typ("500");
    c.check(
        "change shown for cash: customer gave, change to give, Save bill",
        s.get_p_change() == "₹33.00" && s.get_p_left() == "₹0.00" && s.get_p_state() == 1 && s.get_p_gave() == "₹500.00" && d.ui.get_pay_save_label() == "Save bill",
        format!("change={} left={} state={} gave={} label='{}'", s.get_p_change(), s.get_p_left(), s.get_p_state(), s.get_p_gave(), d.ui.get_pay_save_label()),
    );
    d.alt("4");
    c.check("credit refused without a customer", s.get_p_method() == 0 && s.get_msg() == 6, format!("method={} msg={}", s.get_p_method(), s.get_msg()));
    d.key(SK::Return);
    c.check("Enter saves: panel closed, rail back, cart empty", s.get_dialog() == 0 && !d.ui.get_bill_locked() && s.get_lines().row_count() == 0, format!("dialog={} lines={}", s.get_dialog(), s.get_lines().row_count()));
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

    c.check("top bar counts 1 bill waiting to send", s.get_sync_state() == 1 && s.get_sync_waiting() == 1, format!("state={} waiting={}", s.get_sync_state(), s.get_sync_waiting()));

    // ---- a loose item by weight, and a packet that cannot be halved
    d.add("0.5*tomato loose");
    c.check("0.5* adds half a kilo of a loose item", s.get_lines().row_data(0).map(|l| l.qty == "0.5" && l.amount == "₹22.63").unwrap_or(false), s.get_lines().row_data(0).map(|l| format!("{} {}", l.qty, l.amount)).unwrap_or_default());
    d.add("0.5*sugar 1");
    c.check("a packet is not halved", s.get_lines().row_count() == 1 && s.get_toast_msg() == 25, format!("lines={} toast={}", s.get_lines().row_count(), s.get_toast_msg()));
    d.key(SK::Escape);
    d.add("3*sunrise cream");
    c.check("stock below zero is marked, not blocked", s.get_lines().row_count() == 2 && s.get_lines().row_data(1).map(|l| l.below_zero).unwrap_or(false), format!("lines={}", s.get_lines().row_count()));
    d.key(SK::F10);
    d.key(SK::Return);
    c.check("bill 2 saved", s.get_toast_bill() == "C1/26-27/2" && s.get_sync_waiting() == 2, format!("{} waiting={}", s.get_toast_bill(), s.get_sync_waiting()));
    d.add("sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    c.check("bill 3 saved, 3 waiting", s.get_toast_bill() == "C1/26-27/3" && s.get_sync_waiting() == 3, format!("{} waiting={}", s.get_toast_bill(), s.get_sync_waiting()));

    // ---- hold one bill and leave another in progress, then restart the store
    d.add("tea powder 100");
    d.key(SK::F8);
    d.add("2*sugar 1");
    let held_before = s.get_held_count();
    c.check("held bills before restart", held_before == 2, format!("held={held_before}"));
    {
        let mut t = d.h.till.borrow_mut();
        // close the database (drop the store), then open the same file again
        t.store = Box::new(MemoryStore::sample());
        let clock = d.clock.clone();
        match open_selftest_store(&clock) {
            Ok(st) => {
                let mut fresh = Till::new(Box::new(st), clock, INR, GST);
                fresh.demo_keys = false;
                *t = fresh;
            }
            Err(e) => {
                drop(t);
                c.check("reopen the encrypted database", false, format!("{e:?}"));
                return 1;
            }
        }
    }
    d.h.after();
    c.check("after restart: sign in again, data still there", s.get_screen() == 0, format!("screen={}", s.get_screen()));
    c.check("after restart: 3 bills waiting to send", s.get_sync_waiting() == 3 && s.get_sync_state() == 1, format!("waiting={}", s.get_sync_waiting()));
    c.check("after restart: held bills still there", s.get_held_count() == held_before && s.get_held().row_data(1).map(|h| h.items == 1).unwrap_or(false), format!("held={}", s.get_held_count()));
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    c.check("after restart: the open shift goes straight to billing", s.get_screen() == 2 && s.get_shift_bills() == 3, format!("screen={} bills={}", s.get_screen(), s.get_shift_bills()));
    c.check("after restart: bill in progress restored", s.get_lines().row_count() == 1 && s.get_toast() && s.get_toast_msg() == 39, format!("lines={} toast={}", s.get_lines().row_count(), s.get_toast_msg()));
    c.check("after restart: numbers continue", s.get_bill_no() == "C1/26-27/4", s.get_bill_no());
    d.key(SK::F10);
    d.key(SK::Return);
    c.check("bill 4 saved after restart", s.get_toast_bill() == "C1/26-27/4" && s.get_sync_waiting() == 4, format!("{} waiting={}", s.get_toast_bill(), s.get_sync_waiting()));

    // ---- void bill 4 (newest) with the supervisor PIN
    d.key(SK::F9);
    c.check("F9 lists the bills on this PC", s.get_dialog() == 7 && s.get_b_rows().row_count() == 4, format!("dialog={} rows={}", s.get_dialog(), s.get_b_rows().row_count()));
    d.key(SK::Delete);
    d.typ("2222");
    d.key(SK::Return);
    c.check("a cashier PIN cannot void", s.get_dialog() == 8 && s.get_msg() == 30, format!("dialog={} msg={}", s.get_dialog(), s.get_msg()));
    d.typ("9999");
    d.typ("customer left");
    d.key(SK::Return);
    c.check("supervisor voids a waiting bill", s.get_dialog() == 0 && s.get_toast_msg() == 32 && s.get_toast_arg() == "C1/26-27/4", format!("toast={} {}", s.get_toast_msg(), s.get_toast_arg()));
    c.check("the voided bill leaves the shift total", s.get_shift_bills() == 3, format!("bills={}", s.get_shift_bills()));

    // ---- return 1 sugar from bill 3: F9 shows the voided bill refused at once, the
    // bill number typed finds bill 3, return mode, the limit, the confirm, done
    d.key(SK::F9);
    c.check("F9 on a voided bill says it at once", s.get_dialog() == 7 && s.get_msg() == 36, format!("dialog={} msg={}", s.get_dialog(), s.get_msg()));
    d.typ("3");
    c.check("a typed bill number finds the bill", s.get_b_rows().row_count() == 1 && s.get_b_rows().row_data(0).map(|b| b.number == "C1/26-27/3").unwrap_or(false), format!("rows={}", s.get_b_rows().row_count()));
    d.key(SK::Return);
    c.check("Enter opens return mode for bill 3", s.get_dialog() == 9 && s.get_r_number() == "C1/26-27/3", format!("dialog={} {}", s.get_dialog(), s.get_r_number()));
    d.typ("9");
    c.check("more than is left: the line is red, pay out is off", s.get_r_bad() == 0 && !s.get_r_can_pay(), format!("bad={} can={}", s.get_r_bad(), s.get_r_can_pay()));
    d.key(SK::Return);
    c.check("Enter over the limit pays nothing out", s.get_dialog() == 9, format!("dialog={}", s.get_dialog()));
    d.key(SK::Backspace);
    d.typ("1");
    c.check("refund shown as typed", s.get_r_total() == "₹46.00" && s.get_r_bad() == -1 && s.get_r_can_pay(), s.get_r_total());
    d.key(SK::Return);
    c.check("Enter asks once: pay out cash?", s.get_dialog() == 12, format!("dialog={}", s.get_dialog()));
    d.key(SK::Return);
    c.check("return saved with its own number, done screen", s.get_dialog() == 13 && s.get_rd_number() == "C1/26-27/R1" && s.get_rd_amount() == "₹46.00" && s.get_rd_has_slip(), format!("dialog={} {} {}", s.get_dialog(), s.get_rd_number(), s.get_rd_amount()));
    d.key(SK::Return);
    c.check("Enter on done: back to billing", s.get_dialog() == 0, format!("dialog={}", s.get_dialog()));
    d.key(SK::F9);
    d.typ("3");
    let mark = s.get_b_rows().row_data(0).map(|b| (b.ret, b.ret_amount.to_string()));
    c.check("the bill list marks the bill returned", mark == Some((2, "₹46.00".to_string())), format!("{mark:?}"));
    d.key(SK::Escape);
    d.key(SK::Escape);
    d.key(SK::F12);
    c.check("close shift: expected cash = opening + cash - refund", s.get_cs_expected() == "₹4,719.63" && s.get_cs_refunds() == "\u{2212}₹46.00", format!("{} {}", s.get_cs_expected(), s.get_cs_refunds()));
    d.typ("4719.63");
    d.key(SK::F10);
    c.check("shift closed", s.get_screen() == 0, format!("screen={}", s.get_screen()));
    {
        let t = d.h.till.borrow();
        c.check("closed shift kept with counted cash", t.store.shift().is_none() && t.store.last_close_cash() == Some(471_963), format!("{:?}", t.store.last_close_cash()));
    }

    // ---- printing: receipt + drawer through a pretend network printer (fakeprinter.rs)
    print_flow(&d, &mut c);

    // ---- linked shop vs the local mock server: sign in, register, pull, bill offline,
    // come online, all sent (synccheck.rs)
    crate::synccheck::linked_flow(&mut |name, ok, detail| c.check(&format!("sync: {name}"), ok, detail));
    crate::synccheck::tax_mode_flow(&mut |name, ok, detail| c.check(&format!("sync: {name}"), ok, detail));

    // ---- motion on, on the test clock (motioncheck.rs): first-frame keys, type-ahead,
    // settled frames, idle; then the software renderer's frame times
    crate::motioncheck::checks(&mut |name, ok, detail| c.check(name, ok, detail));
    crate::motioncheck::timing();

    // ---- last: a data file from a newer till shows the blocking screen, and keys do nothing
    *d.h.till.borrow_mut() = Till::blocked(OpenFail::NewerFile { db: PathBuf::from("till.db"), file: 9, known: 3 }, Box::new(MemoryStore::sample()), d.clock.clone(), INR, GST);
    d.h.after();
    d.key(SK::Return);
    d.key(SK::Escape);
    c.check("a newer till's file: the out-of-date screen with both versions, and it stays", s.get_screen() == 4 && s.get_block_kind() == 6 && s.get_block_file_version() == "9" && s.get_block_known_version() == "3", format!("screen={} kind={}", s.get_screen(), s.get_block_kind()));

    // the first-setup marker would not go away: said, and the till is not blocked
    *d.h.till.borrow_mut() = Till::new(Box::new(MemoryStore::sample()), d.clock.clone(), INR, GST);
    d.h.till.borrow_mut().note_setup_file("first-setup stays");
    d.h.after();
    c.check("a first-setup file that stays: said, and the till still starts", s.get_toast() && s.get_toast_kind() == 1 && s.get_toast_msg() == 60 && s.get_screen() != 4, format!("screen={} msg={}", s.get_screen(), s.get_toast_msg()));

    // an emptied or missing data file of a used till: its own screen, and it stays
    for (fail, kind, name) in [
        (OpenFail::EmptyFile { db: PathBuf::from("till.db"), finished: true }, 8, "an empty data file of a used till: refused, and it stays"),
        (OpenFail::MissingFile { db: PathBuf::from("till.db"), finished: false }, 9, "a missing data file of a used till: refused, and it stays"),
        (OpenFail::StillClosing(PathBuf::from("till.db")), 14, "the last till is still closing: said, and it stays"),
        (OpenFail::WalNotOurs(PathBuf::from("till.db")), 10, "a -wal that is not the data file's: refused, and it stays"),
        (OpenFail::Behind { db: PathBuf::from("till.db"), printed: "C1/26-27/4".into(), has: "C1/26-27/1".into() }, 11, "data older than the last printed bill: refused, and it stays"),
    ] {
        *d.h.till.borrow_mut() = Till::blocked(fail, Box::new(MemoryStore::sample()), d.clock.clone(), INR, GST);
        d.h.after();
        d.key(SK::Return);
        d.key(SK::Escape);
        c.check(name, s.get_screen() == 4 && s.get_block_kind() == kind && (kind > 9 || s.get_block_unsure() == (kind == 9)) && s.get_block_detail() == "till.db", format!("screen={} kind={}", s.get_screen(), s.get_block_kind()));
    }

    // last-bill was made again: asked until F10; a scanner's Enter does not answer it
    let mut m = MemoryStore::sample();
    m.set_setting("last_bill_remade", "C1/26-27/3").expect("setting");
    *d.h.till.borrow_mut() = Till::new(Box::new(m), d.clock.clone(), INR, GST);
    d.h.till.borrow_mut().ask_last_bill();
    d.h.after();
    d.key(SK::Return);
    d.key(SK::Escape);
    c.check("a last-bill that was made again: asked, with the last number", s.get_screen() == 4 && s.get_block_kind() == 12 && s.get_block_has() == "C1/26-27/3", format!("screen={} kind={}", s.get_screen(), s.get_block_kind()));
    d.key(SK::F10);
    let left = d.h.till.borrow().store.last_bill_remade();
    c.check("F10 answers it and the till starts", s.get_screen() == 0 && left.is_none(), format!("screen={} left={left:?}", s.get_screen()));

    busy_data_flow(None, &mut |name, ok, detail| c.check(name, ok, detail));
    backup_flow(&mut c);
    people_flow(None, &mut |name, ok, detail| c.check(name, ok, detail));
    crate::setupcheck::run(None, &mut |name, ok, detail| c.check(name, ok, detail));
    crate::topbarcheck::run(&mut |name, ok, detail| c.check(name, ok, detail));
    crate::synclook::looks(None, &mut |name, ok, detail| c.check(name, ok, detail));
    crate::fitcheck::run(None, &mut |name, ok, detail| c.check(name, ok, detail));
    crate::fitcheck::clock_words(&mut |name, ok, detail| c.check(name, ok, detail));
    crate::noticecheck::run(&mut |name, ok, detail| c.check(name, ok, detail));

    log_checks(&mut c);

    let ms = t0.elapsed().as_millis();
    let _ = std::fs::remove_dir_all(selftest_dir());
    println!("selftest: {} passed, {} failed ({} ms, {})", c.pass, c.fail, ms, headless::mem_line());
    if c.fail == 0 {
        0
    } else {
        1
    }
}

/// A real file, opened beside the window as after a crash; then something else holds its write
/// lock while the last-bill question is answered and while a bill is saved. `shots`: also
/// PNGs of the three screens.
fn busy_data_flow(shots: Option<&std::path::Path>, check: &mut dyn FnMut(&str, bool, String)) {
    use crate::opening::Opening;
    let shot = |d: &Driver, name: &str| shots.iter().for_each(|dir| d.shot(dir, name));
    let clock = sample_clock();
    let base = std::env::temp_dir().join(format!("bookledger-till-busy-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let (used, dir) = (base.join("used"), base.join("till"));
    let unix = clock.now().unix;
    // a till that was stopped suddenly: its files as they are while it is open
    {
        let mut s = open_till_store(&used, &KeySource::TestFile(used.join("test.key")), unix).expect("open");
        s.set_setting("last_bill_remade", "C1/26-27/987").expect("setting");
        std::fs::create_dir_all(&dir).expect("folder");
        for f in ["till.db", "till.db-wal", "test.key", "setup-done", "last-bill"] {
            std::fs::copy(used.join(f), dir.join(f)).expect("copy");
        }
    }
    let d = start(Box::new(MemoryStore::sample()), clock.clone());
    let src = || KeySource::TestFile(dir.join("test.key"));
    let opened = Rc::new(std::cell::RefCell::new(None));
    let to = opened.clone();
    let timer = match Opening::start(dir.clone(), src(), unix) {
        Ok(o) => crate::opening::checking(&d.ui, Rc::new(o), move |_, r| *to.borrow_mut() = Some(r)),
        Err(e) => return check("the data opens beside the window", false, format!("{e:?}")),
    };
    let s = d.s();
    check("while the data is opened: the checking screen", s.get_screen() == 4 && s.get_block_kind() == 13, format!("screen={} kind={}", s.get_screen(), s.get_block_kind()));
    shot(&d, "24o-checking-the-data");
    let t = std::time::Instant::now();
    while opened.borrow().is_none() && t.elapsed().as_secs() < 60 {
        std::thread::sleep(std::time::Duration::from_millis(10));
        headless::install().advance(40);
    }
    let store = match opened.take() {
        Some(Ok(s)) => s,
        other => return check("the data opens beside the window", false, format!("{:?}", other.map(|r| r.err()))),
    };
    check("the data opens beside the window, and the waiting ends", !timer.running(), String::new());
    let other = open_till_store(&dir, &src(), unix).expect("second connection");
    *d.h.till.borrow_mut() = Till::new(Box::new(store), clock, INR, GST);
    d.h.till.borrow_mut().ask_last_bill();
    d.h.after();
    check("then what it has to ask", s.get_block_kind() == 12 && s.get_block_problem().is_empty(), format!("kind={}", s.get_block_kind()));
    let hold = |on: bool| other.conn().execute_batch(if on { "BEGIN IMMEDIATE" } else { "COMMIT" }).expect("lock");
    hold(true);
    d.key(SK::F10);
    let why = s.get_block_problem();
    check("the answer cannot be saved: the reason is on the screen, and it stays", s.get_screen() == 4 && why.contains("database is locked"), format!("screen={} why={why}", s.get_screen()));
    shot(&d, "24p-answer-not-saved");
    hold(false);
    d.key(SK::F10);
    check("F10 again: saved, and the till starts", s.get_screen() == 0, format!("screen={}", s.get_screen()));
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    d.add("sugar 1");
    d.key(SK::F10);
    hold(true);
    d.key(SK::Return);
    let bills = || other.conn().query_row("SELECT COUNT(*) FROM bills", [], |r| r.get::<_, i64>(0)).unwrap_or(-1);
    check(
        "the data is in use for 5 s: the bill is not saved, is still on screen, and the till says both",
        s.get_dialog() == 2 && s.get_msg() == 23 && s.get_msg_arg().contains("database is locked") && s.get_lines().row_count() == 1 && bills() == 0,
        format!("dialog={} msg={} arg={} lines={} bills={}", s.get_dialog(), s.get_msg(), s.get_msg_arg(), s.get_lines().row_count(), bills()),
    );
    shot(&d, "36-bill-not-saved-data-in-use");
    hold(false);
    d.key(SK::Return);
    check("Enter again saves it, once", s.get_dialog() == 0 && s.get_lines().row_count() == 0 && bills() == 1, format!("dialog={} lines={} bills={}", s.get_dialog(), s.get_lines().row_count(), bills()));
    drop((other, d));
    let _ = std::fs::remove_dir_all(&base);
}

/// The daily backup from the keys to the files: a folder stands for the USB drive, all else is
/// real (the scheduler, the copy, its check, the drive's mark).
fn backup_flow(c: &mut Checks) {
    use crate::autobackup::Plan;
    let base = std::env::temp_dir().join(format!("bookledger-till-backup-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let (dir, usb, away) = (base.join("till"), base.join("SHOP BACKUP"), base.join("away"));
    std::fs::create_dir_all(&usb).expect("folder");
    let key = || KeySource::TestFile(dir.join("test.key"));
    // One time for the screens and the scheduler, and never the PC's: with that one, this check
    // was red when it ran shortly before 21:30: the copy was from before, the screen from after.
    let noon = Stamp::civil(2026, 12, 24, 12, 0, 330);
    let unix = noon.unix;
    let clock = Rc::new(FixedClock::at(noon));
    let store = open_till_store(&dir, &key(), unix).expect("open");
    let root = usb.clone();
    let drives = std::sync::Arc::new(move || if root.is_dir() { vec![root.clone()] } else { vec![] });
    let mut host = crate::autobackup::Host::new(dir.clone(), key(), 330);
    let time = std::sync::Arc::new(std::sync::atomic::AtomicI64::new(unix));
    let of_host = time.clone();
    host.clock = Box::new(move || Stamp::from_unix(of_host.load(std::sync::atomic::Ordering::SeqCst), 330));
    let backups = Rc::new(Backups::with_host(host, Plan::load(&store), 330, drives));
    let d = start_with(Box::new(store), clock, None, Some(backups.clone()));
    let s = d.s();
    let until = |ok: &dyn Fn() -> bool| {
        let t = std::time::Instant::now();
        while !ok() && t.elapsed().as_secs() < 60 {
            std::thread::sleep(std::time::Duration::from_millis(20));
            d.h.poll_backup();
        }
        ok()
    };
    let now = || format!("screen={} state={} fail={} look={} copies={} alarm={} error={}", s.get_screen(), s.get_bk_state(), s.get_bk_fail(), s.get_bk_look(), s.get_bk_copies().row_count(), s.get_bk_alarm(), s.get_bk_error());
    d.ctrl_shift("B");
    c.check("Ctrl Shift B: the backup screen, no place chosen", s.get_screen() == 6 && s.get_bk_state() == 0 && !s.get_bk_chosen(), now());
    d.key(SK::F3);
    until(&|| !s.get_bk_looking());
    let name = s.get_bk_drives().row_data(0).map(|r| r.name.to_string()).unwrap_or_default();
    c.check("F3 lists the USB drives by name", s.get_bk_pick() && s.get_bk_drives().row_count() == 1 && name == "SHOP BACKUP", format!("{} name={name}", now()));
    d.key(SK::Return);
    c.check("Enter (a barcode scanner sends it) chooses nothing", s.get_bk_pick() && !s.get_bk_busy(), now());
    d.key(SK::F10);
    let made = until(&|| s.get_bk_state() == 1 && s.get_bk_look() == 1 && s.get_bk_copies().row_count() == 1);
    c.check("F10: the drive is kept, and a copy is made at once and is good", made && !s.get_bk_pick() && s.get_bk_copies().row_data(0).is_some_and(|r| r.good) && s.get_bk_when() == 0, now());
    let kept = open_till_store(&dir, &key(), unix).map(|s| Plan::load(&s).places.len());
    c.check("the place is in the till's data", matches!(kept, Ok(1)), "");
    std::fs::rename(&usb, &away).expect("unplug");
    d.key(SK::F5);
    let told = until(&|| s.get_bk_state() == 4);
    c.check("without the drive, F5 fails and says so; today has its copy, so no alarm while billing", told && s.get_bk_fail() == 1 && !s.get_bk_alarm() && s.get_bk_has_good(), now());
    // in the evening a copy is due. The scheduler's clock still stands at noon: it cannot try yet
    let evening = Stamp::civil(2026, 12, 24, 21, 30, 330);
    d.clock.set(evening);
    d.h.poll_backup();
    c.check("21:30, and the evening's copy was not tried yet: what failed at noon is no alarm", s.get_bk_state() == 4 && !s.get_bk_alarm(), now());
    // that try fails, too
    time.store(evening.unix, std::sync::atomic::Ordering::SeqCst);
    let ended = || backups.view(&evening).ended;
    let tries = ended();
    d.key(SK::F5);
    let told = until(&|| ended() > tries && s.get_bk_state() == 4 && s.get_bk_alarm());
    c.check("still without it at 21:30, when a copy is due: that try fails, too, and it is an alarm", told, now());
    std::fs::rename(&away, &usb).expect("plug in");
    d.key(SK::F5);
    c.check("plugged in again, F5 works, and the alarm is over", until(&|| s.get_bk_state() == 1 && s.get_bk_look() == 1) && !s.get_bk_alarm(), now());
    d.key(SK::Escape);
    c.check("Esc goes back to where it was opened", s.get_screen() == 0, now());
    c.check("the backup thread ends with the till", backups.stop(std::time::Duration::from_secs(20)), "");
    drop((d, backups));
    let _ = std::fs::remove_dir_all(&base);
}

/// The backup screen in each of its states, and the strip while billing.
fn backup_shots(dir: &std::path::Path) {
    use crate::backup::{BackupFail, Copy, Moment};
    use crate::backups::{BackupView, Look};
    use crate::usb::Drive;
    let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330)));
    let mut d = start(Box::new(MemoryStore::sample()), clock);
    let drive = |name: &str, root: &str, free| Drive { root: root.into(), name: name.into(), free: Some(free) };
    let shop = drive("SHOP BACKUP", "E:\\", 25_100_000_000);
    let copy = |day: u32, bill: u32, mb: u64| Copy {
        file: PathBuf::new(),
        number: day.into(),
        made: format!("2026-12-{day} 21:30"),
        bytes: mb * 100_000,
        digest: true,
        checked: String::new(),
        state: Ok(Moment { version: 1, bills: 1, last_bill: Some(format!("C1/26-27/{bill}")), returns: 0, last_op: 1 }),
    };
    let mut copies = vec![copy(23, 168, 942), copy(22, 141, 940), copy(21, 118, 937), copy(20, 97, 935), copy(19, 71, 932), copy(18, 52, 929)];
    let at = |day| Some(Stamp::civil(2026, 12, day, 21, 30, 330).unix);
    let view = |done: u32, fail: Option<BackupFail>| BackupView {
        at: crate::autobackup::DEFAULT_AT,
        chosen: true,
        done: at(done),
        good: Some(format!("2026-12-{done} 21:30")),
        days: 24 - i64::from(done),
        alarm: fail.is_some(),
        fail,
        ..Default::default()
    };
    let show = |d: &Driver, v: BackupView, name: &str| {
        d.h.till.borrow_mut().set_backup(v);
        d.h.after();
        d.shot(dir, name);
    };
    show(&d, BackupView { at: crate::autobackup::DEFAULT_AT, ..Default::default() }, "40-sign-in-no-backup-place");
    d.ctrl_shift("B");
    d.shot(dir, "40b-backup-not-set");
    d.key(SK::F3);
    show(&d, BackupView { at: crate::autobackup::DEFAULT_AT, drives: Some(vec![shop.clone(), drive("", "F:\\", 3_200_000_000)]), ..Default::default() }, "40c-backup-choose-a-drive");
    d.h.till.borrow_mut().bk_error = Some(BackupFail::ReadOnly);
    d.h.after();
    d.shot(dir, "40d-backup-drive-refused");
    show(&d, BackupView { at: crate::autobackup::DEFAULT_AT, drives: Some(vec![]), ..Default::default() }, "40e-backup-no-drive-found");
    d.key(SK::Escape);
    let good = BackupView { copies: Some(Look { drive: Some(shop.clone()), copies: Ok(copies.clone()) }), ..view(23, None) };
    show(&d, good.clone(), "41-backup-good");
    // another drive: the owner's PIN, or who can do it
    d.size(1280, 720);
    d.h.till.borrow_mut().cashier = Some(crate::store::Cashier { id: 1, name: "Meera".into(), role: crate::store::Role::Owner });
    d.h.till.borrow_mut().bk_pin = Some("4829".into());
    show(&d, good.clone(), "41e-backup-owners-pin-1280");
    (d.h.till.borrow_mut().bk_pin, d.h.till.borrow_mut().msg) = (None, (crate::app::Msg::OwnersDrive, String::new()));
    show(&d, good.clone(), "41f-backup-not-the-owner-1280");
    (d.h.till.borrow_mut().cashier, d.h.till.borrow_mut().msg) = (None, (crate::app::Msg::None, String::new()));
    d.size(1366, 768);
    show(&d, view(23, None), "41b-backup-reading-the-drive");
    show(&d, BackupView { running: true, ..good.clone() }, "41c-backup-running");
    copies[3].state = Err(BackupFail::Damaged("it was found damaged at its last full check".into()));
    show(&d, BackupView { copies: Some(Look { drive: Some(shop.clone()), copies: Ok(copies) }), ..view(23, None) }, "41d-backup-one-damaged");
    let gone = Some(Look { drive: None, copies: Err(BackupFail::NoDrive) });
    show(&d, BackupView { copies: gone.clone(), ..view(23, Some(BackupFail::NoDrive)) }, "42-backup-no-drive");
    show(&d, BackupView { copies: gone, ..view(21, Some(BackupFail::NoDrive)) }, "42b-backup-3-days-old");
    show(&d, BackupView { fail: Some(BackupFail::Full), alarm: true, ..good.clone() }, "42c-backup-full");
    show(&d, BackupView { fail: Some(BackupFail::Io("E:\\bookledger-backup: The device is not ready. (os error 21)".into())), alarm: true, ..good }, "42d-backup-other-failure");
    show(&d, BackupView { at: crate::autobackup::DEFAULT_AT, broken: Some("Resource temporarily unavailable (os error 35)".into()), alarm: true, ..Default::default() }, "42e-backup-not-running");
    d.key(SK::Escape);
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape);
    d.add("sugar 1");
    // on the day the sample shop last reached the server, or that strip would come first
    d.clock.set(Stamp::civil(2026, 12, 12, 9, 2, 330));
    let gone = |days| BackupView { days, alarm: true, chosen: true, done: Some(0), fail: Some(BackupFail::NoDrive), at: crate::autobackup::DEFAULT_AT, ..Default::default() };
    show(&d, gone(3), "43-billing-no-backup-3-days");
    d.size(1280, 720);
    show(&d, gone(1), "43b-billing-backup-failed-1280");
    {
        let mut t = d.h.till.borrow_mut();
        (t.printer_bad, t.drawer_bad) = (true, true);
    }
    show(&d, gone(1), "43c-billing-three-faults-1280");
    d.h.till.borrow_mut().backup = None;
    d.h.after();
    d.shot(dir, "43d-billing-two-faults-1280");
}

/// Waits for the print queue, then lets the UI read it (as its 300 ms timer does).
fn settle_print(d: &Driver) -> bool {
    let idle = d.h.till.borrow().spool.wait_idle(20_000);
    d.h.poll_print();
    idle
}

/// What the whole self-test left in `till.log`: the faults it made, and nobody's secrets.
fn log_checks(c: &mut Checks) {
    crate::logfile::close();
    let said: String = [crate::logfile::OLD, crate::logfile::FILE].iter().map(|f| std::fs::read_to_string(selftest_dir().join(f)).unwrap_or_default()).collect();
    c.check("log: the printer that was off is in the file", said.contains(" did not print: "), format!("{} lines", said.lines().count()));
    c.check("log: a refused sign-in is in the file, without the server's words", said.contains("network: sign-in refused: HTTP 400 (other)\n") && !said.contains("Invalid login"), "");
    let found = log_secrets(&said);
    c.check("log: no PIN, password, key, customer, phone number or amount in it", found.is_empty(), format!("{found:?}"));
}

/// What must not stand in the log: the secrets and people of the self-test, and anything that looks
/// like an amount or a phone number: a number that stands alone is one, unless the words beside it say
/// what it counts. A new line with a number in it may need its word here.
pub(crate) fn log_secrets(said: &str) -> Vec<String> {
    use crate::mock;
    let people = MemoryStore::sample().customers("");
    let names = people.iter().flat_map(|p| [p.name.as_str(), p.gstin.as_str()]).filter(|n| !n.is_empty());
    let fixed = [mock::EMAIL, mock::OTHER_EMAIL, mock::PASSWORD, mock::ANON, "wrong-password", "\u{20b9}", "[4, 0, 7, 1]"];
    let mut found: Vec<String> = names.chain(fixed).filter(|w| said.contains(w)).map(String::from).collect();
    let pins = ["1111", "2222", "9999", "4071", "5820", "482913"];
    let secret = |w: &str| pins.contains(&w) || people.iter().any(|p| p.phone_last4 == w) || w.starts_with("at-") || w.starts_with("rt-");
    found.extend(said.split(|c: char| !c.is_alphanumeric() && c != '-').filter(|w| secret(w)).map(String::from));
    // each line begins with its day and time
    let split = |c: char| c.is_whitespace() || "(){}[]<>\"'".contains(c);
    let words: Vec<&str> = said.lines().flat_map(|l| l.split_once("  ").map_or(l, |(_, text)| text).split(split)).filter(|w| w.contains(char::is_alphanumeric)).collect();
    for (i, w) in words.iter().enumerate() {
        // numbers that have a place in the log, by the word before or after them ("ms/frame": "ms")
        let word = |i: Option<usize>| i.and_then(|i| words.get(i)).and_then(|w| w.split(|c: char| !c.is_alphanumeric()).find(|p| !p.is_empty())).unwrap_or_default();
        let one = ["ms", "s", "second", "minute", "hour", "day", "time", "bill", "entry", "row", "table", "copy", "byte"];
        let many = ["seconds", "minutes", "hours", "days", "more", "times", "bills", "entries", "rows", "tables", "copies", "bytes", "KB", "MB", "GB"];
        let counts = |w: &str| one.contains(&w) || many.contains(&w);
        // `3 bills`, `2 of 3 tables`; `500 days` is no number of days that the till counts to
        let next = word(Some(i + 1));
        let days = ["day", "days"].contains(&next) && w.parse().is_ok_and(|n: u32| n > 366);
        let counted = counts(next) && !days || next == "of" && word(Some(i + 2)).parse::<u32>().is_ok() && counts(word(Some(i + 3)));
        let id = ["error", "build"].contains(&word(i.checked_sub(1)));
        let known = ["HTTP", "code", "version", "port", "attempt"].contains(&word(i.checked_sub(1))) || counted || w.ends_with('%');
        let core = w.trim_matches(|c: char| !c.is_alphanumeric());
        let n = w.trim_matches(|c: char| !c.is_ascii_digit());
        let digits = n.bytes().filter(u8::is_ascii_digit).count();
        let only = |more: &[u8]| n.bytes().all(|b| b.is_ascii_digit() || more.contains(&b));
        let parts = |at: char| n.split(at).map(str::len).collect::<Vec<_>>();
        let amount = only(b",.") && (n.contains(',') || n.rsplit_once('.').is_some_and(|(whole, part)| part.len() == 2 && !whole.contains('.')));
        let day = [vec![4, 2, 2], vec![2, 2, 4]].contains(&parts('-'));
        let address = parts('.').len() == 4 && n.split('.').all(|p| p.parse::<u8>().is_ok());
        // `phone:98470/12345`
        let value = w.split_once([':', '=']).filter(|(name, _)| name.bytes().all(|b| b.is_ascii_alphabetic() || b == b'_')).map_or("", |(_, v)| v.trim_matches(|c: char| !c.is_alphanumeric()));
        // a phone number; a bill number (`C1/26-27/123456`) begins with a letter
        let phone = digits >= 5 && only(b"-") && !day || digits >= 10 && (core == n || value == n) && only(b"-._/") && !address;
        // `500`, `45.5`, `(500)`, `-500`, `500/-`, `total:500`, `paid=500`, `Rs.500`, `500rs`; not `app.rs:31` or `14:03`
        let (named, last) = (w.split([':', '=']).next().unwrap_or_default(), core.rsplit([':', '=']).next().unwrap_or_default().to_ascii_lowercase());
        let coin = ["rs", "inr", "rupees", "rupee"].iter().any(|c| last.strip_prefix(c).or(last.strip_suffix(c)).is_some_and(|r| r.trim_matches('.') == n));
        let bare = digits > 0 && only(b".") && n.matches('.').count() < 2 && (coin || last == n && (core == n || named.bytes().all(|b| b.is_ascii_alphabetic() || b == b'_')));
        if !id && (amount || phone || bare && !known) {
            found.push(w.to_string());
        }
    }
    found
}

fn print_flow(d: &Driver, c: &mut Checks) {
    use crate::fakeprinter::{Behaviour, FakePrinter};
    let s = d.s();
    c.check("receipt words from the screens' translations match the English source", ui::receipt_words(&d.ui) == crate::receipt::Words::english(), "");
    c.check("About: a till with no shop link says its products are sample data", !s.get_shop_linked(), "");
    // a new shift (the last one was closed above)
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.typ("2");
    d.key(SK::Return);
    c.check("print: billing again, no printer set", s.get_screen() == 2 && !s.get_printer_set(), format!("screen={} set={}", s.get_screen(), s.get_printer_set()));

    // set a network printer from the top-bar printer icon
    let mut fake = FakePrinter::start(Behaviour::Normal);
    let port = fake.port();
    s.invoke_pick("device".into(), 0);
    c.check("print: the printer icon opens printer settings", s.get_dialog() == 10, format!("dialog={}", s.get_dialog()));
    d.key(SK::RightArrow);
    d.key(SK::RightArrow);
    d.key(SK::Tab);
    d.typ("127.0.0.1");
    d.key(SK::Tab);
    for _ in 0..4 {
        d.key(SK::Backspace);
    }
    d.typ(&port.to_string());
    d.key(SK::Return);
    c.check("print: network printer saved", s.get_dialog() == 0 && s.get_toast_msg() == 47 && s.get_printer_set(), format!("dialog={} toast={} set={}", s.get_dialog(), s.get_toast_msg(), s.get_printer_set()));

    // save -> drawer kick + receipt queued -> bytes at the printer
    let waiting = s.get_sync_waiting();
    d.add("sugar 1");
    d.key(SK::F10);
    c.check("print: with a printer set, the panel's button says Save and print", d.ui.get_pay_save_label() == "Save and print", d.ui.get_pay_save_label());
    d.key(SK::Return);
    let bill = s.get_toast_bill().to_string();
    c.check("print: bill saved first", s.get_toast_kind() == 0 && s.get_sync_waiting() == waiting + 1, format!("{bill} waiting={}", s.get_sync_waiting()));
    c.check("print: queue empties", settle_print(d), "");
    let jobs = fake.wait_jobs(2);
    c.check(
        "print: printer got the drawer kick, then the receipt picture",
        jobs.len() == 2 && jobs[0] == crate::printer::DRAWER_KICK_PIN2.to_vec() && jobs[1].starts_with(&[0x1B, 0x40, 0x1D, 0x76, 0x30, 0x00, 72, 0]) && jobs[1].ends_with(&[0x1D, 0x56, 0x41, 0x00]),
        format!("jobs={} sizes={:?}", jobs.len(), jobs.iter().map(Vec::len).collect::<Vec<_>>()),
    );
    c.check("print: no problem shown", !s.get_printer_bad() && !s.get_drawer_bad(), "");

    // the printer is switched off: the bill still saves, the problem shows with its reason
    drop(fake);
    std::thread::sleep(std::time::Duration::from_millis(100));
    d.add("sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    let bill2 = s.get_toast_bill().to_string();
    c.check("print: printer off, bill saved anyway", s.get_toast_kind() == 0 && s.get_sync_waiting() == waiting + 2 && bill2 != bill, format!("{bill2} waiting={}", s.get_sync_waiting()));
    settle_print(d);
    c.check(
        "print: printer problem shown with the real reason and the bill to print",
        s.get_printer_bad() && s.get_printer_fault() == 2 && s.get_printer_job() == bill2.as_str() && !s.get_printer_detail().is_empty() && s.get_drawer_bad(),
        format!("bad={} fault={} job={} detail={}", s.get_printer_bad(), s.get_printer_fault(), s.get_printer_job(), s.get_printer_detail()),
    );

    // back on: Ctrl+P prints that bill (once), Ctrl+D tries the drawer again
    fake = match FakePrinter::start_on(port, Behaviour::Normal) {
        Ok(f) => f,
        Err(e) => {
            c.check("print: printer back on the same port", false, e.to_string());
            return;
        }
    };
    d.ctrl("p");
    c.check("print: Ctrl+P reprints the bill that did not print", s.get_toast_msg() == 48 && s.get_toast_arg() == bill2.as_str(), format!("toast={} {}", s.get_toast_msg(), s.get_toast_arg()));
    d.ctrl("d");
    c.check("print: Ctrl+D tries the failed drawer again", s.get_toast_msg() == 18, format!("toast={}", s.get_toast_msg()));
    settle_print(d);
    let jobs = fake.wait_jobs(2);
    std::thread::sleep(std::time::Duration::from_millis(200));
    let jobs_after = fake.jobs();
    c.check(
        "print: retry delivered once (receipt + kick), problem cleared",
        jobs.len() == 2 && jobs_after.len() == 2 && jobs.iter().filter(|j| j.len() > 5).count() == 1 && !s.get_printer_bad() && !s.get_drawer_bad(),
        format!("jobs={} bad={}/{}", jobs_after.len(), s.get_printer_bad(), s.get_drawer_bad()),
    );

    // no sale: supervisor PIN + reason, kept on this PC, then the drawer opens
    let mark = d.h.till.borrow().store.outbox_mark();
    d.ctrl("d");
    c.check("print: Ctrl+D opens 'no sale'", s.get_dialog() == 11, format!("dialog={}", s.get_dialog()));
    d.typ("9999");
    d.typ("change for 500");
    d.key(SK::Return);
    settle_print(d);
    let opens = d.h.till.borrow().store.no_sales(5);
    c.check(
        "print: no sale recorded locally (not queued for the server), drawer kicked",
        s.get_toast_msg() == 49 && opens.len() == 1 && d.h.till.borrow().store.outbox_mark() == mark && fake.wait_jobs(3).len() == 3,
        format!("toast={} opens={} jobs={}", s.get_toast_msg(), opens.len(), fake.jobs().len()),
    );

    // F9: reprint a chosen bill
    d.key(SK::F9);
    d.ctrl("p");
    settle_print(d);
    d.key(SK::Escape);
    c.check("print: F9 + Ctrl+P reprints the chosen bill", fake.wait_jobs(4).len() == 4 && s.get_toast_msg() == 48, format!("jobs={} toast={}", fake.jobs().len(), s.get_toast_msg()));

    // close shift, Ctrl+P: the shift summary with the screen's own figures; nothing closes
    d.key(SK::F12);
    let expected = s.get_cs_expected().to_string();
    d.typ("1");
    d.key(SK::Tab);
    d.typ("drawer check");
    let net = s.get_cs_net().to_string();
    d.ctrl("p");
    settle_print(d);
    let jobs = fake.wait_jobs(5);
    // the printer is in picture mode: the job is a picture; its rows are checked as text
    let rows = {
        let t = d.h.till.borrow();
        t.shift_summary().map(|sum| crate::receipt::shift_rows(&sum, &t.spool.words(), &t.cur)).unwrap_or_default()
    };
    let has = |label: &str, value: &str| rows.iter().any(|r| matches!(r, crate::receipt::Row::Pair { left, right, .. } if left == label && right == value));
    let note = rows.iter().any(|r| matches!(r, crate::receipt::Row::Center { text, .. } if text == "Note: drawer check"));
    c.check(
        "print: close shift Ctrl+P prints the summary with the screen's own figures",
        s.get_toast_msg() == 50 && jobs.len() == 5 && jobs[4].starts_with(&[0x1B, 0x40, 0x1D, 0x76, 0x30]) && has("Expected in drawer", &expected) && has("NET", &net) && has("Counted", "₹1.00") && note,
        format!("toast={} jobs={} expected={expected} net={net} rows={}", s.get_toast_msg(), jobs.len(), rows.len()),
    );
    c.check("print: printing the summary leaves the shift open", s.get_screen() == 3 && d.h.till.borrow().store.shift().is_some(), format!("screen={}", s.get_screen()));
    d.key(SK::Escape);
}

// ---------------------------------------------------------------------------- shots

pub fn shots(dir: PathBuf) -> i32 {
    std::fs::create_dir_all(&dir).expect("create shots dir");
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());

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
    // Tab: the quantity edited in place (selected: typing replaces it)
    d.key(SK::Tab);
    d.shot(&dir, "06b-qty-inline-edit");
    d.typ("2.5");
    d.key(SK::Return);
    d.shot(&dir, "06c-qty-inline-edit-refused");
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
    // printer settings (a network printer typed in) and "no sale"
    d.s().invoke_pick("device".into(), 0);
    d.key(SK::RightArrow);
    d.key(SK::RightArrow);
    d.key(SK::Tab);
    d.typ("192.168.1.50");
    d.shot(&dir, "15b-printer-settings");
    d.key(SK::Escape); // not saved: nothing is sent to that address
    // "no sale" needs a printer: a folder one for the picture, removed again after
    let set = |p: crate::printer::Settings| {
        let mut t = d.h.till.borrow_mut();
        t.store.save_print_settings(&p).expect("print settings");
        t.spool.set_settings(p);
    };
    set(crate::printer::Settings { target: crate::printer::Target::Folder(dir.join("prints").to_string_lossy().into()), ..Default::default() });
    d.ctrl("d");
    d.typ("99");
    d.shot(&dir, "15c-no-sale");
    d.key(SK::Escape);
    set(crate::printer::Settings::default());
    d.h.till.borrow_mut().hide_toast();
    d.h.after();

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

    // bills on this PC, void, return
    d.key(SK::F9);
    d.shot(&dir, "17-bills-on-this-pc");
    d.key(SK::Delete);
    d.typ("99");
    d.key(SK::Tab);
    d.typ("Customer changed mind");
    d.shot(&dir, "18-void");
    d.key(SK::Escape);
    d.key(SK::Escape);
    return_shots(&d, &dir);

    // loose item by weight + a line that takes stock below zero
    d.key(SK::F8);
    d.text("x");
    d.key(SK::Escape);
    for q in ["0.75*onion loose", "1.250*raw rice loose", "3*sunrise cream", "sugar 1"] {
        d.add(q);
    }
    d.shot(&dir, "20-loose-and-below-zero");

    // offline banners from the real rules: 2 days without the server, then the limit
    d.clock.advance_minutes(2 * 24 * 60);
    d.h.after();
    d.shot(&dir, "21-offline-2-days");
    d.clock.advance_minutes(29 * 24 * 60);
    d.h.after();
    d.shot(&dir, "22-offline-limit-reached");
    d.clock.set(Stamp::civil(2026, 12, 12, 1, 0, 330)); // 8 h before the last bill
    d.h.after();
    d.shot(&dir, "23-clock-behind");

    // the server link: shop sign-in (first link), then a signed-out banner
    {
        let mut t = d.h.till.borrow_mut();
        let clock = d.clock.clone();
        clock.set(Stamp::civil(2026, 12, 12, 9, 2, 330));
        *t = Till::new(Box::new(MemoryStore::sample()), clock, INR, GST);
        t.set_net(crate::app::NetView { phase: crate::sync::Phase::NeedSignIn, ready: true, ..Default::default() });
    }
    d.typ("owner@shop.in");
    d.key(SK::Return);
    d.typ("secret12");
    d.shot(&dir, "25-shop-sign-in");
    {
        let mut t = d.h.till.borrow_mut();
        t.set_net(crate::app::NetView { phase: crate::sync::Phase::NeedSignIn, ready: true, sign_in_error: "sign-in refused: HTTP 400: Invalid login credentials".into(), sign_in_no: crate::sync::SignInNo::Wrong, ..Default::default() });
    }
    d.h.after();
    d.shot(&dir, "26-shop-sign-in-refused");

    // the blocking screen when the key is missing
    {
        let mut t = d.h.till.borrow_mut();
        let clock = d.clock.clone();
        *t = Till::blocked(OpenFail::KeyMissing(PathBuf::from("%LOCALAPPDATA%\\bookledger\\till\\till.db")), Box::new(MemoryStore::sample()), clock, INR, GST);
    }
    d.h.after();
    d.shot(&dir, "24-blocked-key-missing");

    // a second till started on a data folder that is already open
    {
        let mut t = d.h.till.borrow_mut();
        let clock = d.clock.clone();
        *t = Till::blocked(OpenFail::AlreadyOpen(PathBuf::from("%LOCALAPPDATA%\\bookledger\\till")), Box::new(MemoryStore::sample()), clock, INR, GST);
    }
    d.h.after();
    d.shot(&dir, "24b-blocked-already-open");
    *d.h.till.borrow_mut() = Till::blocked(OpenFail::StillClosing(PathBuf::from("%LOCALAPPDATA%\\bookledger\\till")), Box::new(MemoryStore::sample()), d.clock.clone(), INR, GST);
    d.h.after();
    d.shot(&dir, "24q-still-closing");

    // the data file was last used by a newer till; then one whose version is unreadable
    let db = PathBuf::from("%LOCALAPPDATA%\\bookledger\\till\\till.db");
    for (fail, name) in [
        (OpenFail::NewerFile { db: db.clone(), file: 4, known: 3 }, "24c-blocked-newer-file"),
        (OpenFail::VersionUnreadable { db: db.clone(), why: "the version record is damaged".into() }, "24d-blocked-version-unreadable"),
        (OpenFail::KeyWrong(db.clone()), "24e-blocked-wrong-key-or-damaged"),
        (OpenFail::EmptyFile { db: db.clone(), finished: true }, "24f-blocked-empty-file"),
        (OpenFail::MissingFile { db: db.clone(), finished: true }, "24g-blocked-missing-file"),
        (OpenFail::MissingFile { db: db.clone(), finished: false }, "24h-blocked-missing-file-unsure"),
        (OpenFail::WalNotOurs(db.clone()), "24j-blocked-files-do-not-belong"),
        (OpenFail::Behind { db: db.clone(), printed: "C1/26-27/1042".into(), has: "C1/26-27/987".into() }, "24k-blocked-older-than-last-bill"),
        (OpenFail::Behind { db: db.clone(), printed: "C1/26-27/1042".into(), has: "none".into() }, "24l-blocked-older-than-last-bill-none"),
        (OpenFail::Behind { db, printed: "C1/26-27/1042".into(), has: crate::secure::UNREADABLE.into() }, "24m-blocked-numbers-unreadable"),
    ] {
        *d.h.till.borrow_mut() = Till::blocked(fail, Box::new(MemoryStore::sample()), d.clock.clone(), INR, GST);
        d.h.after();
        d.shot(&dir, name);
    }

    // a good start, but the first-setup marker would not go away
    *d.h.till.borrow_mut() = Till::new(Box::new(MemoryStore::sample()), d.clock.clone(), INR, GST);
    d.h.till.borrow_mut().note_setup_file("first-setup stays");
    d.h.after();
    d.shot(&dir, "24i-setup-file-stays");

    // last-bill was gone and was made again
    let mut m = MemoryStore::sample();
    m.set_setting("last_bill_remade", "C1/26-27/987, C1/26-27/R12").expect("setting");
    *d.h.till.borrow_mut() = Till::new(Box::new(m), d.clock.clone(), INR, GST);
    d.h.till.borrow_mut().ask_last_bill();
    d.h.after();
    d.shot(&dir, "24n-check-the-last-bill");

    let mut bad = 0;
    busy_data_flow(Some(&dir), &mut |name, ok, detail| {
        if !ok {
            println!("FAIL {name}  {detail}");
            bad = 1;
        }
    });

    pay_shots(&dir);
    backup_shots(&dir);
    return_refused_shots(&dir);
    new_gst_shots(&dir);
    many_waiting_shots(&dir);
    receipt_shots(&dir);
    clock_shots(&dir);
    question_shots(&dir);
    people_flow(Some(&dir), &mut |name, ok, detail| {
        if !ok {
            println!("FAIL {name}  {detail}");
            bad = 1;
        }
    });
    crate::setupcheck::run(Some(&dir), &mut |name, ok, why| {
        if !ok {
            println!("FAIL {name}  {why}");
            bad = 1;
        }
    });
    crate::synclook::looks(Some(&dir), &mut |name, ok, why| {
        if !ok {
            println!("FAIL {name}  {why}");
            bad = 1;
        }
    });
    crate::fitcheck::run(Some(&dir), &mut |name, ok, why| {
        if !ok {
            println!("FAIL {name}  {why}");
            bad = 1;
        }
    });

    println!("shots: done ({})", headless::mem_line());
    bad
}

/// A linked till with four people of the shop (mockups setup-13 to 15, shell-08, shell-09): the first
/// PINs, signing in, changing over, the menu, a change of PIN. Through the real window.
fn people_flow(dir: Option<&std::path::Path>, check: &mut dyn FnMut(&str, bool, String)) {
    use bookledger_store::staff::{take_list, OnlineSignIn, Person};
    let someone = |id: &str, name: &str, role: &str| Person { user_id: id.into(), name: name.into(), roles: vec![role.into()], permissions: None, on: true };
    let people = vec![someone("u1", "Meera", "OWNER"), someone("u2", "Anil", "SALES"), someone("u3", "Joseph", "SALES"), someone("u4", "Ravi", "INVENTORY")];
    let linked = |user: Option<&str>, n: u64| crate::app::NetView {
        phase: crate::sync::Phase::Linked,
        online: true,
        ready: true,
        linked: true,
        people: n,
        signed_in: user.map(OnlineSignIn::just_now),
        ..Default::default()
    };
    let store = |list: &[Person]| {
        let mut m = MemoryStore::sample();
        m.set_setting("link_tenant", "t1").expect("setting");
        take_list(&mut m, list, sample_clock().now()).expect("people");
        m
    };
    let mut seen: Vec<(String, String)> = Vec::new();
    let mut d = start(Box::new(store(&people)), sample_clock());
    let net = |d: &Driver, v| {
        d.h.till.borrow_mut().set_net(v);
        d.h.after();
    };
    let mut shot = |d: &mut Driver, name: &str| {
        // the menu and a message have their shadow on the border
        if name != "66-user-menu" && d.h.till.borrow().toast.is_none() {
            let was = (d.w, d.h_px);
            for (w, h) in SIZES {
                d.size(w, h);
                if let Some(why) = on_the_border(d) {
                    seen.push((format!("{w} x {h}, {name}"), why));
                }
            }
            d.size(was.0, was.1);
        }
        if let Some(dir) = dir {
            d.shot(dir, name);
        }
    };
    net(&d, linked(None, 1));
    shot(&mut d, "60-nobody-has-a-pin");
    d.key(SK::F8);
    check("F8 opens the sign-in for a PIN", d.s().get_screen() == 5, format!("screen={}", d.s().get_screen()));
    shot(&mut d, "60b-sign-in-for-a-pin");
    net(&d, linked(Some("u1"), 1));
    check("the owner's sign-in opens the list of PINs", d.s().get_screen() == 7, format!("screen={}", d.s().get_screen()));
    shot(&mut d, "61-people-and-pins");
    let set = |d: &Driver, pin: &str| {
        d.key(SK::Return);
        d.typ(pin);
        d.key(SK::Return);
        d.typ(pin);
        d.key(SK::Return);
    };
    set(&d, "4071");
    d.key(SK::Return);
    d.typ("5820");
    d.key(SK::Return);
    d.typ("582");
    shot(&mut d, "62-choose-a-pin");
    d.typ("1");
    d.key(SK::Return);
    shot(&mut d, "62b-pins-differ");
    d.typ("5820");
    d.key(SK::Return);
    set(&d, "482913");
    let set_now = d.s().get_people().iter().filter(|p| p.has_pin).count();
    check("three PINs are set", set_now == 3, format!("{set_now}"));
    shot(&mut d, "63-pins-are-set");
    d.key(SK::Delete);
    shot(&mut d, "63b-take-a-pin-away");
    d.key(SK::Escape);
    d.key(SK::Escape);
    check("and then the sign-in screen", d.s().get_screen() == 0 && d.s().get_cashiers().row_count() == 3, format!("screen={}", d.s().get_screen()));
    shot(&mut d, "64-sign-in");
    d.text("1");
    d.typ("9999");
    d.key(SK::Return);
    shot(&mut d, "64b-wrong-pin");
    d.typ("4071");
    d.key(SK::Return);
    d.key(SK::Escape);
    for q in ["wheat atta 5", "2*sugar 1"] {
        d.add(q);
    }
    d.ctrl("l");
    check("Ctrl L asks who is there", d.s().get_dialog() == 14, format!("dialog={}", d.s().get_dialog()));
    shot(&mut d, "65-switch-person");
    d.typ("111111");
    d.key(SK::Return);
    shot(&mut d, "65b-switch-wrong-pin");
    d.key(SK::Escape);
    d.ctrl("l");
    d.typ("5820");
    d.key(SK::Return);
    let t = d.h.till.borrow();
    let who = t.cashier.as_ref().map(|c| c.name.clone()).unwrap_or_default();
    check("the next person goes on with the open bill", who == "Joseph" && t.bill.lines.len() == 2, who);
    drop(t);
    d.ctrl("l");
    d.key(SK::RightArrow);
    d.key(SK::RightArrow);
    d.typ("482913");
    d.key(SK::Return);
    d.ctrl("u");
    check("Ctrl U opens the menu", d.s().get_dialog() == 15, format!("dialog={}", d.s().get_dialog()));
    shot(&mut d, "66-user-menu");
    d.key(SK::DownArrow);
    d.key(SK::DownArrow);
    d.key(SK::Return);
    d.typ("482913");
    d.key(SK::Return);
    d.typ("7703");
    shot(&mut d, "67-change-my-pin");
    d.key(SK::Escape);
    d.ctrl("u");
    for _ in 0..3 {
        d.key(SK::DownArrow);
    }
    d.key(SK::Return);
    check("the list asks for the owner's PIN", d.s().get_ask_open(), String::new());
    d.typ("482");
    shot(&mut d, "68-open-the-list");
    d.key(SK::Escape);

    // the smallest window
    d.size(1280, 720);
    d.ctrl("l");
    shot(&mut d, "65c-switch-person-1280x720");
    d.key(SK::Escape);

    // ten people in pages, and an owner alone
    let mut many = people.clone();
    many.extend((0..9).map(|i| someone(&format!("p{i}"), &format!("Person with a long name {i}"), "SALES")));
    let mut m = store(&many);
    for p in m.people() {
        let pin = if p.rights.owner() { "482913" } else { "5820" };
        m.set_pin(p.id, pin, bookledger_store::staff::By::SignedIn(&OnlineSignIn::just_now(&p.user_id)), sample_clock().now()).expect("a PIN");
    }
    *d.h.till.borrow_mut() = Till::new(Box::new(m), d.clock.clone(), INR, GST);
    net(&d, linked(None, 1));
    shot(&mut d, "69-sign-in-many-1280x720");
    d.text("4");
    for _ in 0..5 {
        d.typ("9999");
        d.key(SK::Return);
    }
    shot(&mut d, "69c-sign-in-many-and-wait-1280x720");
    *d.h.till.borrow_mut() = Till::new(Box::new(store(&people[..1])), d.clock.clone(), INR, GST);
    net(&d, linked(Some("u1"), 1));
    shot(&mut d, "69b-only-the-owner-1280x720");
    check("the screens for people fit in every size", seen.is_empty(), format!("{seen:?}"));
}

/// Return mode (mockups/till-return-refund.html, option 2B) on the 9-line bill saved
/// above: the bill list, return mode, the limit, the confirm, done, the second return
/// and the marks, a voided bill refused.
fn return_shots(d: &Driver, dir: &std::path::Path) {
    d.key(SK::F9);
    // the 9-line bill is the oldest: type its number
    d.typ("1");
    d.shot(dir, "19-return-find-bill");
    d.key(SK::Return);
    d.typ("1");
    d.shot(dir, "19b-return-mode");
    // the 4 glucose biscuits line: 5 is more than sold
    for _ in 0..7 {
        d.key(SK::DownArrow);
    }
    d.typ("5");
    d.shot(dir, "19c-return-over-the-limit");
    d.key(SK::Backspace);
    d.typ("2");
    d.key(SK::Return);
    d.shot(dir, "19d-return-confirm");
    d.key(SK::Return);
    d.shot(dir, "19e-return-done");
    d.key(SK::Return);
    // the same bill again: earlier returns counted, a line locked after all of it is back
    d.key(SK::F9);
    d.typ("1");
    d.key(SK::Return);
    d.text("+");
    d.text("+");
    d.shot(dir, "19f-return-second");
    d.alt("2");
    d.shot(dir, "19k-return-named-customer-asks-upi");
    d.key(SK::Return);
    d.key(SK::Return);
    d.key(SK::Return);
    d.key(SK::F9);
    d.shot(dir, "19g-bill-list-marks");
    // the server has another customer on it: by name, nobody, and one whose name is not on this PC
    use crate::{app::NetView, returned::Returned, store::Elsewhere};
    for (name, holder) in [("19t-return-customer-changed", Some("Meena S.")), ("19u-return-customer-taken-off", None), ("19v-return-customer-changed-no-name", Some(""))] {
        d.typ("1");
        d.key(SK::Return);
        let was = {
            let mut t = d.h.till.borrow_mut();
            let was = t.net.clone();
            let bill_id = t.r_bill.as_ref().expect("bill").id.clone();
            t.ask_again();
            let others = Some(Elsewhere { other_customer: true, holder: holder.map(str::to_string), checked: true, ..Default::default() });
            t.set_net(NetView { phase: crate::sync::Phase::Linked, online: true, ready: true, linked: true, returned: Some(Returned { bill_id, others, ended: true }), ..Default::default() });
            was
        };
        d.h.after();
        assert_eq!((d.s().get_dialog(), d.s().get_r_can_pay()), (9, false));
        d.shot(dir, name);
        d.h.till.borrow_mut().net = was;
        d.key(SK::Escape);
        // out of the list too: its search starts empty
        d.key(SK::Escape);
        d.key(SK::F9);
    }
    // no internet: nobody can say whether it is still this customer's bill; then the answer comes
    d.typ("1");
    d.key(SK::Return);
    let was = {
        let mut t = d.h.till.borrow_mut();
        let was = t.net.clone();
        t.set_net(NetView { phase: crate::sync::Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
        // no sender runs here: the bill is taken as sent
        t.r_bill.as_mut().expect("bill").send = crate::store::SendState::Sent;
        was
    };
    d.ctrl("a");
    d.key(SK::Return);
    assert_eq!((d.s().get_dialog(), d.s().get_r_not_checked()), (12, true));
    d.shot(dir, "19z-return-confirm-customer-not-checked");
    {
        let mut t = d.h.till.borrow_mut();
        let bill_id = t.r_bill.as_ref().expect("bill").id.clone();
        t.ask_again();
        t.set_net(NetView { phase: crate::sync::Phase::Linked, online: true, ready: true, linked: true, returned: Some(Returned { bill_id, others: Some(Elsewhere { checked: true, ..Default::default() }), ended: true }), ..Default::default() });
    }
    d.h.after();
    assert_eq!((d.s().get_dialog(), d.s().get_r_checked()), (12, true));
    d.shot(dir, "19z2-return-confirm-customer-checked");
    d.h.till.borrow_mut().net = was;
    for _ in 0..3 {
        d.key(SK::Escape);
    }
}

/// The receipt of a saved bill, looked at from the list (F9, Space): paid in cash, GST on top
/// for a customer, a long one at its start and end, part returned, voided, and on 58 mm paper.
fn receipt_shots(dir: &std::path::Path) {
    let mut s = MemoryStore::sample();
    let shop = crate::receipt::sample_shop();
    for (k, v) in [("shop_address", &shop.address), ("shop_phone", &shop.phone), ("shop_upi_id", &shop.upi_id)] {
        s.set_setting(k, v).expect("setting");
    }
    let mut d = start(Box::new(s), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    let look = |d: &Driver, name: &str| {
        d.key(SK::F9);
        d.text(" ");
        d.shot(dir, name);
    };
    let back = |d: &Driver| {
        d.key(SK::Escape);
        d.key(SK::Escape);
    };
    d.add("3*sugar 1");
    d.add("tea powder 250");
    d.key(SK::F10);
    d.typ("500");
    d.key(SK::Return);
    d.key(SK::F9);
    d.shot(dir, "22-bill-list-see-receipt");
    d.key(SK::Escape);
    look(&d, "22a-receipt-cash");
    back(&d);
    // two of the three come back
    d.key(SK::F9);
    d.key(SK::Return);
    d.typ("2");
    d.key(SK::Return);
    d.key(SK::Return);
    d.key(SK::Return);
    look(&d, "22b-receipt-part-returned");
    back(&d);
    d.add("2*sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    d.key(SK::F9);
    d.key(SK::Delete);
    d.typ("9999");
    d.typ("Rang up twice");
    d.key(SK::Return);
    d.key(SK::Escape);
    look(&d, "22c-receipt-voided");
    back(&d);
    for q in ["wheat atta 5", "sona masoori rice 5", "toor dal 1", "2*sugar 1", "groundnut oil 1", "tea powder 250", "4*glucose biscuits 100", "matchbox 1", "2*coriander powder 100", "rice premium 5", "milk 1", "bread 400", "eggs 12", "2*iodised", "2*വെളിച്ചെ", "बासमती", "detergent powder 1 kg"] {
        d.add(q);
    }
    d.key(SK::F10);
    d.key(SK::Return);
    look(&d, "22d-receipt-long");
    for _ in 0..40 {
        d.key(SK::DownArrow);
    }
    d.shot(dir, "22e-receipt-long-end");
    d.size(1280, 720);
    d.shot(dir, "22f-receipt-long-1280x720");
    d.size(1366, 768);
    back(&d);
    d.h.till.borrow_mut().store.save_local_setting("tax_mode", "EXCLUSIVE").expect("setting");
    d.add("wheat atta 5");
    d.add("tea powder 250");
    d.add("detergent powder 1 kg");
    d.key(SK::F3);
    d.typ("ram");
    d.key(SK::Return);
    d.key(SK::F10);
    d.alt("2");
    d.key(SK::Return);
    look(&d, "22g-receipt-gst-on-top");
    back(&d);
    let small = crate::printer::Settings { paper: crate::receipt::Paper::Mm58, ..Default::default() };
    d.h.till.borrow_mut().spool.set_settings(small);
    look(&d, "22h-receipt-58mm");
}

/// The shop's GST setting changes under an open bill with a discount: the question, and Del once.
fn new_gst_shots(dir: &std::path::Path) {
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    d.add("3*sugar 1");
    d.add("tea powder 250");
    d.key(SK::F6);
    d.typ("10");
    d.key(SK::Return);
    d.h.till.borrow_mut().store.save_local_setting("tax_mode", "EXCLUSIVE").expect("setting");
    d.key(SK::F10);
    d.shot(dir, "20-gst-setting-changed");
    d.key(SK::Delete);
    d.shot(dir, "20b-gst-setting-changed-cancel");
    d.key(SK::Delete);
    d.add("3*sugar 1");
    d.h.till.borrow_mut().store.save_local_setting("gst_waits", "1").expect("setting");
    d.add("tea powder 250");
    d.shot(dir, "20c-gst-prices-not-read");
}

/// The question before the pay-out of one bill that the server has: checked there, no internet, and no answer
/// in time. Leaves the till as it was, without internet.
fn not_checked_shots(d: &Driver, dir: &std::path::Path) {
    use crate::{app::NetView, returned::Returned, store::Elsewhere};
    let off = NetView { phase: crate::sync::Phase::Linked, online: false, ready: true, linked: true, ..Default::default() };
    let on = NetView { online: true, ..off.clone() };
    for (name, net, checked) in [("19m-return-confirm-checked", &on, true), ("19n-return-confirm-not-checked-offline", &off, false), ("19o-return-confirm-not-checked-no-answer", &on, false)] {
        d.h.till.borrow_mut().set_net(net.clone());
        d.key(SK::F9);
        d.key(SK::Return);
        {
            let mut t = d.h.till.borrow_mut();
            // no sender runs here: the bill is taken as sent, and the question as handed on
            t.to_ask = None;
            let b = t.r_bill.as_mut().expect("bill");
            b.send = crate::store::SendState::Sent;
            let bill_id = b.id.clone();
            if checked {
                t.set_net(NetView { returned: Some(Returned { bill_id, others: Some(Elsewhere { checked, ..Default::default() }), ended: true }), ..net.clone() });
            }
        }
        d.ctrl("a");
        if net.online && !checked {
            std::thread::sleep(crate::returned::WAIT);
        }
        // an Enter that comes too soon comes before the next picture: drawing one can take longer than "too soon"
        let enter = || {
            d.ev(SK::Return.into(), true);
            d.ev(SK::Return.into(), false);
        };
        d.key(SK::Return);
        if checked {
            enter();
            d.shot(dir, "19p-return-confirm-enter-too-soon");
            assert!(d.s().get_r_early());
            d.key(SK::Escape);
            d.key(SK::Return);
        }
        d.shot(dir, name);
        assert_eq!((d.s().get_dialog(), d.s().get_r_not_checked(), d.s().get_r_early()), (12, !checked, false), "{name}");
        if checked {
            // the server says what the web gave for a part of the goods
            let half = d.h.till.borrow().r_total() / 2;
            let says = |given: i64| {
                {
                    let mut t = d.h.till.borrow_mut();
                    let bill_id = t.r_bill.as_ref().expect("bill").id.clone();
                    t.ask_again();
                    t.set_net(NetView { returned: Some(Returned { bill_id, others: Some(Elsewhere { checked, given, ..Default::default() }), ended: true }), ..net.clone() });
                }
                d.h.after();
            };
            says(half);
            d.shot(dir, "19q-return-confirm-amount-changed");
            // the amount changes once more, back and again, and the Enter comes at once
            says(0);
            says(half);
            enter();
            d.shot(dir, "19r-return-confirm-amount-changed-enter-too-soon");
            assert_eq!((d.s().get_dialog(), d.s().get_r_early(), d.s().get_r_was().is_empty()), (12, true, false));
        } else if net.online {
            // the answer comes after all: nothing changed there
            {
                let mut t = d.h.till.borrow_mut();
                let bill_id = t.r_bill.as_ref().expect("bill").id.clone();
                t.ask_again();
                t.set_net(NetView { returned: Some(Returned { bill_id, others: Some(Elsewhere { checked: true, ..Default::default() }), ended: true }), ..net.clone() });
            }
            d.h.after();
            assert_eq!((d.s().get_dialog(), d.s().get_r_not_checked(), d.s().get_r_checked()), (12, false, true));
            d.shot(dir, "19s-return-confirm-answer-came");
        }
        for _ in 0..3 {
            d.key(SK::Escape);
        }
    }
    d.h.till.borrow_mut().set_net(off);
}

/// 2,000 bills waiting for the internet: on the first day, and two days later.
fn many_waiting_shots(dir: &std::path::Path) {
    let clock = sample_clock();
    let mut d = start(Box::new(MemoryStore::sample()), clock.clone());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    {
        let mut t = d.h.till.borrow_mut();
        let p = t.store.search_products("sugar 1", 1).0.remove(0);
        for _ in 0..crate::app::MANY_WAITING {
            let line = crate::bill::Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: 1_000, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: 0 };
            let b = crate::bill::Bill { lines: vec![line], discount: 0, customer_id: None, mode: crate::bill::TaxMode::Inclusive };
            let (at, total) = (t.clock.now(), b.totals().total);
            t.store.save_bill(at, b, vec![(crate::store::Method::Cash, total)], 0).expect("bill");
        }
        t.set_net(crate::app::NetView { phase: crate::sync::Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
    }
    d.add("2*sugar 1");
    d.size(1280, 720);
    for (name, later) in [("24b-many-waiting-1280x720", 0), ("24c-many-waiting-two-days-1280x720", 2 * 1_440)] {
        clock.advance_minutes(later);
        d.h.after();
        assert_eq!((d.s().get_banner(), d.s().get_sync_waiting()), (14, 2_000), "{name}");
        d.shot(dir, name);
    }
}

/// The last contact told the server's time: this PC's clock is ahead of it, or behind.
fn clock_shots(dir: &std::path::Path) {
    let now = sample_clock().now().unix;
    for (name, offset) in [("23b-clock-days-ahead", -20 * 86_400), ("23c-clock-minutes-behind", 7_199)] {
        // 119 minutes behind: the longest these words get
        let mut s = MemoryStore::sample();
        for (k, v) in [("last_sync_unix", now + offset), ("server_offset_secs", offset), ("clock_high_water_unix", now)] {
            s.set_setting(k, &v.to_string()).expect("setting");
        }
        let mut d = start(Box::new(s), sample_clock());
        d.text("1");
        d.typ("1111");
        d.key(SK::Return);
        d.key(SK::Escape); // skip the count: billing
        d.add("2*sugar 1");
        assert_eq!(d.s().get_banner(), 13, "{name}");
        d.shot(dir, name);
        d.size(1280, 720);
        d.shot(dir, &format!("{name}-1280x720"));
    }
}

/// The smallest window, and a bill of `n` different items of a customer with this name.
pub(crate) fn sold_many(who: &str, n: usize, item: &dyn Fn(usize) -> String) -> Driver {
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.size(1280, 720);
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    {
        let mut t = d.h.till.borrow_mut();
        let at = t.clock.now();
        let customer = t.store.add_customer(who, "", "", at).expect("customer");
        let p = t.store.search_products("sugar", 1).0.remove(0);
        let line = |i| crate::bill::Line { product_id: p.id, name: item(100 + i), code: p.code.clone(), qty: 2_000, loose: false, rate: 1_000, tax_bp: 500, cost: 0 };
        let b = crate::bill::Bill { lines: (0..n).map(line).collect(), discount: 0, customer_id: Some(customer.id), mode: crate::bill::TaxMode::Inclusive };
        let total = b.totals().total;
        t.store.save_bill(at, b, vec![(crate::store::Method::Cash, total)], 0).expect("bill");
    }
    d
}

/// The question before all of the newest bill comes back, a bill that the server has and that is not checked with it.
pub(crate) fn ask_all_back(d: &Driver, online: bool) {
    let net = crate::app::NetView { phase: crate::sync::Phase::Linked, online, ready: true, linked: true, ..Default::default() };
    d.h.till.borrow_mut().set_net(net);
    d.h.after();
    d.key(SK::F9);
    d.key(SK::Return);
    {
        let mut t = d.h.till.borrow_mut();
        t.r_bill.as_mut().expect("the bill").send = crate::store::SendState::Sent;
        t.ask_again();
    }
    d.ctrl("a");
    d.key(SK::Return);
}

/// The question before a return with many items or with long names, in the smallest window.
fn question_shots(dir: &std::path::Path) {
    let long = "ശ്രീ പത്മനാഭ ട്രേഡേഴ്സ് ആൻഡ് ഹോൾസെയിൽ പ്രൊവിഷൻ മർച്ചന്റ്സ് തിരുവനന്തപുരം ചാല കമ്പോളം കിഴക്കേക്കോട്ട";
    let joined = "ZzqxSreePadmanabhaTradersWholesaleProvisionMerchantsThiruvananthapuramChalaiBazaarEastFort";
    for (name, who, n) in [("19za-return-confirm-50-items-1280x720", long, 50), ("19zb-return-confirm-10-items-1280x720", "Ramesh K.", 10), ("19zc-return-confirm-name-without-space-1280x720", joined, 120)] {
        let d = sold_many(who, n, &|i| format!("Extra item number {i} family pack"));
        ask_all_back(&d, false);
        assert_eq!((d.s().get_dialog(), d.s().get_r_items()), (12, n as i32), "{name}");
        d.shot(dir, name);
    }
}

/// On a fresh till: a return with no internet (the done screen says so), then a fully
/// returned bill and a voided one side by side in the list, the voided one refused.
fn return_refused_shots(dir: &std::path::Path) {
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    // linked to a shop, no internet now (no sender runs here: nothing is sent)
    d.h.till.borrow_mut().set_net(crate::app::NetView { phase: crate::sync::Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
    d.add("3*sugar 1");
    d.add("tea powder 250");
    d.key(SK::F10);
    d.key(SK::Return);
    not_checked_shots(&d, dir);
    d.key(SK::F9);
    d.key(SK::Return);
    d.ctrl("a");
    d.alt("2");
    d.shot(dir, "19l-return-walk-in-asks-upi");
    d.key(SK::Return);
    d.key(SK::Return);
    d.shot(dir, "19i-return-done-offline");
    d.key(SK::Return);
    d.add("2*sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    d.key(SK::F9);
    d.key(SK::Delete);
    d.typ("9999");
    d.typ("Rang up twice");
    d.key(SK::Return);
    d.add("sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    d.key(SK::F9);
    d.key(SK::DownArrow);
    d.shot(dir, "19h-voided-bill-refused");
    d.key(SK::DownArrow);
    d.key(SK::Return);
    d.shot(dir, "19j-fully-returned-refused");
    d.key(SK::Escape);
    // weighed goods: the count of units is that of the slip
    d.add("0.5*onion loose");
    d.add("2*sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    d.key(SK::F9);
    // the list keeps its place: up to the newest
    d.key(SK::UpArrow);
    d.key(SK::UpArrow);
    d.key(SK::Return);
    d.ctrl("a");
    assert_eq!((d.s().get_r_items(), d.s().get_r_units().as_str()), (2, "2.5"));
    d.shot(dir, "19x-return-weighed");
    d.key(SK::Return);
    assert_eq!(d.s().get_dialog(), 12);
    d.shot(dir, "19y-return-weighed-confirm");
    d.key(SK::Escape);
    d.key(SK::Escape);
}

/// The payment panel (F10) in the approved mockup's states (payment-rework option E):
/// a 9-line bill with a customer paid exact, with change, as a split; then a 30-line
/// bill; plus a narrow window, a refused method and a long customer name.
fn pay_shots(dir: &std::path::Path) {
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    for q in ["wheat atta 5", "sona masoori rice 5", "toor dal 1", "2*sugar 1", "groundnut oil 1", "tea powder 250", "4*glucose biscuits 100", "matchbox 1", "2*coriander powder 100"] {
        d.add(q);
    }
    d.key(SK::F3);
    d.typ("ram");
    d.key(SK::Return);
    d.key(SK::F10);
    d.shot(dir, "30-pay-exact");
    // the customer hands over the next ₹500 note above the total
    let total = d.h.till.borrow().bill.totals().total;
    let gave = (total / 50_000 + 1) * 500;
    d.typ(&gave.to_string());
    d.shot(dir, "31-pay-change-due");
    d.size(1920, 1080);
    d.shot(dir, "31b-pay-change-due-1920x1080");
    d.size(1366, 768);
    // split: ₹800 by UPI kept, ₹300 cash being typed
    d.key(SK::Escape);
    d.key(SK::F10);
    d.alt("2");
    d.typ("800");
    d.text("+");
    d.typ("300");
    d.shot(dir, "32-pay-split");
    d.size(1280, 720);
    d.shot(dir, "32b-pay-split-1280x720");
    d.size(1366, 768);
    d.key(SK::Escape);
    // a part payment, right after its Enter
    d.key(SK::F10);
    d.typ("10");
    d.key(SK::Return);
    d.shot(dir, "32c-pay-part-kept");
    d.key(SK::Escape);
    d.shot(dir, "33-pay-esc-back-to-bill");

    // a 30-line wholesale bill, no customer
    d.key(SK::F8);
    d.text("x");
    d.key(SK::Escape);
    for q in [
        "6*atta 10", "4*sona masoori rice 25", "20*toor dal 1", "10*moong dal 1", "10*chana dal 1", "8*urad dal 1", "10*masoor dal 1", "2*groundnut oil 5",
        "24*sunflower oil 1", "12*coconut oil 500", "5*tea powder 1 kg", "4*filter coffee 500", "30*iodised", "10*jaggery 1", "10*poha 1", "10*rava 1",
        "10*maida 1", "6*besan 1", "10*turmeric powder 200", "10*chilli powder 200", "10*coriander powder 200", "12*mustard seeds 100", "12*cumin seeds 100",
        "48*glucose biscuits 100", "10*detergent powder 2", "36*toilet soap 100", "10*matchbox 10", "6*tamarind 500", "10*marie biscuits 250", "12*milk 1",
    ] {
        d.add(q);
    }
    println!("pay shots: long bill has {} lines", d.s().get_lines().row_count());
    d.key(SK::F10);
    d.shot(dir, "34-pay-long-bill");
    // where the mockup is silent: a refused method, a long customer name
    d.alt("4");
    d.shot(dir, "35-pay-credit-refused");
    d.key(SK::Escape);
    d.key(SK::F3);
    d.ctrl("n");
    d.typ("Sri Venkateswara Wholesale Provisions and General Stores");
    d.key(SK::Tab);
    d.typ("9000012345");
    d.key(SK::Return);
    d.key(SK::F10);
    d.alt("4");
    d.shot(dir, "36-pay-long-customer-name-credit");
    d.key(SK::Escape);
    // the whole bill given away
    let all = d.h.till.borrow().bill.totals().gross;
    d.key(SK::F6);
    d.typ(&format!("{}.{:02}", all / 100, all % 100));
    d.key(SK::Return);
    d.key(SK::F10);
    d.shot(dir, "37-pay-nothing");
    d.key(SK::Escape);
}
