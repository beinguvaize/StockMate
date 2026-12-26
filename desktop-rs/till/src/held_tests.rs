//! A key held a moment too long, in the real window: its repeats answer no page that the first press opened.
use super::gst_tests::Shop;
use super::*;
use crate::drive::{sample_clock, start, start_with, Driver};
use crate::store::MemoryStore;
use slint::platform::{Key as SK, WindowEvent};
use std::time::{Duration, Instant};

/// Pressed, and held for a second as Windows repeats it. Let go at the end.
pub(super) fn hold(d: &Driver, k: SK) {
    d.ev(k.into(), true);
    for _ in 0..30 {
        d.win.dispatch_event(WindowEvent::KeyPressRepeated { text: k.into() });
    }
    d.ev(k.into(), false);
}

fn signing_in() -> Driver {
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d
}

fn billing() -> Driver {
    let d = signing_in();
    d.key(SK::Return);
    d.key(SK::Return);
    assert_eq!(d.h.till.borrow().screen, Screen::Billing);
    d
}

#[test]
fn enter_after_the_pin_does_not_start_the_shift() {
    let d = signing_in();
    hold(&d, SK::Return);
    let at = || (d.h.till.borrow().screen, d.h.till.borrow().store.shift().is_some());
    assert_eq!(at(), (Screen::OpenShift, false));
    d.text("2");
    d.key(SK::Return);
    assert_eq!(at(), (Screen::Billing, true));
}

#[test]
fn enter_on_a_part_payment_does_not_take_the_rest() {
    let d = billing();
    d.add("sugar 1");
    let bills = d.h.till.borrow().store.recent_bills(100).len();
    d.key(SK::F10);
    d.typ("10");
    hold(&d, SK::Return);
    {
        let t = d.h.till.borrow();
        assert_eq!((t.dialog, t.p_splits.as_slice(), t.store.recent_bills(100).len()), (Dialog::Pay, &[(Method::Cash, 1_000)][..], bills));
    }
    // pressed anew it takes the rest, once
    hold(&d, SK::Return);
    let t = d.h.till.borrow();
    assert_eq!((t.dialog, t.bill.is_empty(), t.store.recent_bills(100).len()), (Dialog::None, true, bills + 1));
}

#[test]
fn delete_on_the_held_bills_asks_and_waits() {
    let d = billing();
    let held = || d.h.till.borrow().store.held().len();
    let before = held();
    for _ in 0..2 {
        d.add("sugar 1");
        d.key(SK::F8);
    }
    assert_eq!(held(), before + 2);
    d.key(SK::F7);
    hold(&d, SK::Delete);
    assert_eq!((held(), d.h.till.borrow().msg.0), (before + 2, Msg::DelAgain));
    hold(&d, SK::Delete);
    assert_eq!(held(), before + 1);
}

#[test]
fn delete_on_the_new_gst_question_asks_and_waits() {
    let shop = Shop::new("held-delete");
    let d = start_with(Box::new(shop.file()), sample_clock(), Some(shop.online()), None);
    d.h.till.borrow_mut().screen = Screen::Billing;
    d.h.after();
    d.add("8900000000017");
    assert_eq!(d.h.till.borrow().bill.lines.len(), 1);
    shop.set_way("INCLUSIVE");
    let end = Instant::now() + Duration::from_secs(20);
    while d.h.till.borrow().dialog != Dialog::NewGst {
        assert!(Instant::now() < end, "no question");
        std::thread::sleep(Duration::from_millis(20));
        d.h.poll_sync();
    }
    let at = || (d.h.till.borrow().dialog, d.h.till.borrow().msg.0, d.h.till.borrow().bill.lines.len());
    hold(&d, SK::Delete);
    assert_eq!(at(), (Dialog::NewGst, Msg::CancelAgain, 1));
    d.key(SK::Delete);
    assert_eq!((at().0, at().2), (Dialog::None, 0));
    d.h.sync.as_ref().unwrap().shutdown(Duration::from_secs(10));
}

/// The question comes by itself while Delete is held in the cart: the repeats do not answer it.
#[test]
fn a_page_that_opens_by_itself_takes_no_repeats() {
    let d = billing();
    for what in ["sugar 1", "sunflower", "tea"] {
        d.add(what);
    }
    let had = d.h.till.borrow().bill.lines.len();
    let repeats = || (0..5).for_each(|_| d.win.dispatch_event(WindowEvent::KeyPressRepeated { text: SK::Delete.into() }));
    d.ev(SK::Delete.into(), true);
    let at = || (d.h.till.borrow().dialog, d.h.till.borrow().msg.0, d.h.till.borrow().bill.lines.len());
    d.h.till.borrow_mut().dialog = Dialog::NewGst;
    d.h.after();
    repeats();
    assert_eq!(at(), (Dialog::NewGst, Msg::None, had - 1));
    // any other page as well: here it would delete the line and close
    d.h.till.borrow_mut().dialog = Dialog::Qty;
    d.h.after();
    repeats();
    assert_eq!(at(), (Dialog::Qty, Msg::None, had - 1));
    // back in the cart, where it was pressed: it counts again
    d.h.till.borrow_mut().dialog = Dialog::None;
    d.h.after();
    repeats();
    assert_eq!(at(), (Dialog::None, Msg::None, 0));
}

/// Pressed in another window that closes: the till gets its place with the key still down, and sees repeats only.
#[test]
fn a_key_that_was_pressed_in_another_window_does_nothing() {
    let repeats = |d: &Driver, k: SK| (0..5).for_each(|_| d.win.dispatch_event(WindowEvent::KeyPressRepeated { text: k.into() }));
    let away = |d: &Driver| {
        for back in [false, true] {
            d.win.dispatch_event(WindowEvent::WindowActiveChanged(back));
            slint::platform::update_timers_and_animations();
        }
    };
    // the count of the drawer: the last key there was another one
    let d = signing_in();
    d.key(SK::Return);
    d.text("2");
    away(&d);
    repeats(&d, SK::Escape);
    assert_eq!((d.h.till.borrow().screen, d.h.till.borrow().store.shift().is_some()), (Screen::OpenShift, false));
    // the cart: another key, or Delete itself, let go there
    let d = billing();
    for what in ["sugar 1", "sunflower", "tea", "wheat"] {
        d.add(what);
    }
    let lines = || d.h.till.borrow().bill.lines.len();
    let had = lines();
    assert!(had > 2);
    repeats(&d, SK::Delete);
    assert_eq!(lines(), had);
    d.key(SK::Delete);
    repeats(&d, SK::Delete);
    assert_eq!(lines(), had - 1);
    // Delete went down here and the till lost its place before it was let go
    d.ev(SK::Delete.into(), true);
    away(&d);
    repeats(&d, SK::Delete);
    assert_eq!(lines(), had - 2);
    // pressed here, it counts
    hold(&d, SK::Delete);
    assert_eq!(lines(), 0);
}

/// As before: a held Delete empties the cart, a held Backspace what was typed.
#[test]
fn delete_in_the_cart_and_backspace_still_repeat() {
    let d = billing();
    for what in ["sugar 1", "sunflower", "tea"] {
        d.add(what);
    }
    assert!(d.h.till.borrow().bill.lines.len() > 1);
    hold(&d, SK::Delete);
    assert!(d.h.till.borrow().bill.lines.is_empty());
    d.add("sugar 1");
    d.key(SK::F10);
    d.typ("125");
    hold(&d, SK::Backspace);
    let t = d.h.till.borrow();
    assert_eq!((t.dialog, t.p_input.as_str()), (Dialog::Pay, ""));
}

/// The first press deletes the last held bill or the line, and what it was pressed on closes: the open bill under
/// it keeps its lines.
#[test]
fn delete_that_closed_its_page_leaves_the_open_bill_alone() {
    let mut said = Vec::new();
    for on in ["held bills", "quantity page", "quantity box", "search text", "search text and a space"] {
        let d = billing();
        while let Some(h) = { let t = d.h.till.borrow(); t.store.held().first().map(|h| h.id) } {
            d.h.till.borrow_mut().store.delete_held(h).unwrap();
        }
        if on == "held bills" {
            d.add("sugar 1");
            d.key(SK::F8);
        }
        for what in ["sugar 1", "sunflower", "tea"] {
            d.add(what);
        }
        let lines = || d.h.till.borrow().bill.lines.len();
        let had = lines();
        assert!(had > 1);
        let mut gone = 1;
        match on {
            "held bills" => {
                d.key(SK::F7);
                d.key(SK::Delete);
                gone = 0;
            }
            "quantity page" => d.key(SK::F4),
            "quantity box" => d.key(SK::Tab),
            _ => {
                let text = if on == "search text" { "tea" } else { "tea " };
                d.typ(text);
                (0..text.len()).for_each(|_| d.key(SK::LeftArrow));
                gone = 0;
            }
        }
        hold(&d, SK::Delete);
        {
            let t = d.h.till.borrow();
            assert_eq!((t.dialog, t.qty_edit.is_none(), t.search.trim(), t.store.held().len()), (Dialog::None, true, "", 0), "{on}");
        }
        said.push((on, lines() + gone == had));
        // pressed anew, in the cart: it goes on through the lines
        hold(&d, SK::Delete);
        assert_eq!(lines(), 0, "{on}");
    }
    assert_eq!(said, ["held bills", "quantity page", "quantity box", "search text", "search text and a space"].map(|on| (on, true)));
}

/// Escape there means "start without a count": a held one that closed a page over it does not.
#[test]
fn escape_that_closed_a_page_does_not_start_the_shift() {
    let mut said = Vec::new();
    for (key, screen, dialog) in [("a", Screen::OpenShift, Dialog::About), ("s", Screen::SyncCentre, Dialog::None), ("b", Screen::Backups, Dialog::None)] {
        let d = signing_in();
        d.key(SK::Return);
        {
            let mut t = d.h.till.borrow_mut();
            t.set_net(NetView { phase: crate::sync::Phase::Linked, linked: true, ready: true, online: true, ..Default::default() });
            t.set_backup(BackupView::default());
        }
        d.ctrl_shift(key);
        let at = || (d.h.till.borrow().screen, d.h.till.borrow().dialog, d.h.till.borrow().store.shift().is_some());
        assert_eq!(at(), (screen, dialog, false), "{key}");
        hold(&d, SK::Escape);
        said.push((key, at()));
        if at().0 == Screen::OpenShift {
            d.key(SK::Escape);
            assert_eq!(at(), (Screen::Billing, Dialog::None, true), "{key}");
        }
    }
    assert_eq!(said, ["a", "s", "b"].map(|k| (k, (Screen::OpenShift, Dialog::None, false))));
}

/// Ctrl+P held for a second is one slip on every page that prints, and so is F5 on the printer page. Pressed again it
/// prints again.
#[test]
fn a_held_print_key_prints_once() {
    use crate::fakeprinter::{Behaviour, FakePrinter};
    let printer = FakePrinter::start(Behaviour::Normal);
    let d = billing();
    d.add("sugar 1");
    d.key(SK::F10);
    d.key(SK::Return);
    let settings = PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port: printer.port() }, drawer_on_cash: false, ..PrintSettings::default() };
    d.h.till.borrow_mut().store.save_print_settings(&settings).unwrap();
    d.h.till.borrow().spool.set_settings(settings);
    let jobs = std::cell::Cell::new(0);
    let once = |what: &str, press: &dyn Fn()| {
        for _ in 0..2 {
            press();
            assert!(d.h.till.borrow().spool.wait_idle(20_000), "{what}");
            jobs.set(jobs.get() + 1);
            assert_eq!(printer.wait_jobs(jobs.get()).len(), jobs.get(), "{what}");
        }
    };
    let ctrl_p = || {
        d.ev(SK::Control.into(), true);
        d.ev("p".into(), true);
        (0..30).for_each(|_| d.win.dispatch_event(WindowEvent::KeyPressRepeated { text: "p".into() }));
        d.ev("p".into(), false);
        d.ev(SK::Control.into(), false);
    };
    once("the last bill", &ctrl_p);
    d.key(SK::F9);
    once("a bill of the list", &ctrl_p);
    d.key(SK::Return);
    d.ctrl("a");
    d.key(SK::Return);
    d.key(SK::Return);
    assert_eq!(d.h.till.borrow().dialog, Dialog::ReturnDone);
    once("the return slip", &ctrl_p);
    d.key(SK::Return);
    d.key(SK::F12);
    assert_eq!(d.h.till.borrow().screen, Screen::CloseShift);
    once("the shift summary", &ctrl_p);
    d.key(SK::Escape);
    d.ctrl_shift("p");
    assert_eq!(d.h.till.borrow().dialog, Dialog::Printer);
    once("the test slip", &|| hold(&d, SK::F5));
}
