//! A saved bill's receipt on the screen (F9, Space): the paper's own picture, and nothing else
//! happens: no key and no click there prints, saves or sends.
use super::*;
use crate::clock::FixedClock;
use crate::drive::{sample_clock, start, Driver};
use crate::fakeprinter::{Behaviour, FakePrinter};
use crate::money::{GST, INR};
use crate::store::MemoryStore;
use slint::platform::Key as SK;

const NONE: Mods = Mods { alt: false, ctrl: false, shift: false };
const CTRL: Mods = Mods { alt: false, ctrl: true, shift: false };
const CTRL_SHIFT: Mods = Mods { alt: false, ctrl: true, shift: true };

fn ch(c: &str) -> Key {
    Key::Char(c.into())
}

/// Signed in, on a printer that takes every job, in a shop with entries refused and waiting.
fn till(printer: &FakePrinter) -> Till {
    let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330)));
    let mut t = Till::new(Box::new(crate::synclook::shop(true)), clock, INR, GST);
    t.net = Some(NetView { phase: crate::sync::Phase::Linked, online: true, ready: true, linked: true, ..Default::default() });
    for _ in 0..5 {
        t.key(ch("1"), NONE);
    }
    t.key(Key::Enter, NONE);
    assert_eq!(t.screen, Screen::Billing);
    t.spool.set_settings(PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port: printer.port() }, ..PrintSettings::default() });
    t
}

fn look(t: &mut Till) {
    if t.dialog == Dialog::None {
        t.key(Key::F(9), NONE);
    }
    assert_eq!(t.dialog, Dialog::Bills);
    t.key(ch(" "), NONE);
    assert_eq!(t.dialog, Dialog::Receipt);
}

/// Everything a key could have changed or started.
fn state(t: &Till) -> String {
    let bills: Vec<String> = t.store.recent_bills(50).iter().map(|b| format!("{b:?} {:?} {}", t.store.returned_qty(&b.id), t.store.returned_amount(&b.id))).collect();
    format!("{bills:?} {:?} {:?} {:?} {:?} {} {:?}", t.store.waiting(), t.store.no_sales(50), t.store.held(), t.store.print_settings(), t.retry_refused, t.retry_one)
}

#[test]
fn no_key_and_no_click_prints_saves_or_sends() {
    let printer = FakePrinter::start(Behaviour::Normal);
    let mut t = till(&printer);
    look(&mut t);
    let before = state(&t);
    let mut keys = vec![Key::Enter, Key::Esc, Key::Tab, Key::BackTab, Key::Up, Key::Down, Key::Left, Key::Right, Key::Backspace, Key::Delete, Key::Other];
    keys.extend((1..=12).map(Key::F));
    keys.extend((' '..='~').map(|c| Key::Char(c.into())));
    for k in keys {
        for bits in 0..8 {
            let m = Mods { alt: bits & 1 != 0, ctrl: bits & 2 != 0, shift: bits & 4 != 0 };
            t.key(k.clone(), m);
            let closes = k == Key::Esc || k == ch(" ");
            assert_eq!(t.dialog, if closes { Dialog::Bills } else { Dialog::Receipt }, "{k:?} {m:?}");
            assert_eq!((t.screen, t.b_slip.is_some()), (Screen::Billing, !closes), "{k:?} {m:?}");
            if closes {
                look(&mut t);
            }
        }
    }
    for what in ["bill", "held", "ret-line", "method", "customer", "sync", "sync-again"] {
        t.pick(what, 0);
        assert_eq!(t.dialog, Dialog::Receipt, "a click on {what}");
    }
    assert_eq!(state(&t), before);
    assert!(t.spool.wait_idle(20_000));

    // the same keys do something elsewhere, so this test would have seen it here
    t.key(Key::Esc, NONE);
    t.key(ch("p"), CTRL);
    assert!(t.spool.wait_idle(20_000));
    assert_eq!(printer.wait_jobs(1).len(), 1, "only the reprint from the list");
    t.key(Key::Esc, NONE);
    t.key(ch("R"), CTRL_SHIFT);
    assert!(std::mem::take(&mut t.retry_refused));
}

#[test]
fn it_is_the_picture_that_reprint_prints() {
    let printer = FakePrinter::start(Behaviour::Normal);
    let mut t = till(&printer);
    look(&mut t);
    let shown = crate::printer::raster_job(t.b_slip.as_ref().unwrap());
    t.key(Key::Esc, NONE);
    t.key(ch("p"), CTRL);
    assert!(t.spool.wait_idle(20_000));
    assert!(printer.wait_jobs(1)[0] == shown, "the paper is the picture, dot for dot");
}

/// A key goes to the list again afterwards, on the same bill; a list with no bill shows none.
#[test]
fn it_goes_back_to_the_same_bill() {
    let printer = FakePrinter::start(Behaviour::Normal);
    let mut t = till(&printer);
    t.key(Key::F(9), NONE);
    assert!(t.b_rows.len() > 1);
    t.key(Key::Down, NONE);
    let id = t.b_rows[t.b_cur].id.clone();
    let first = {
        look(&mut t);
        t.b_slip.as_ref().unwrap().to_png()
    };
    t.key(Key::Esc, NONE);
    assert_eq!((t.dialog, t.b_rows[t.b_cur].id == id), (Dialog::Bills, true));
    t.key(Key::Up, NONE);
    look(&mut t);
    assert!(t.b_slip.as_ref().unwrap().to_png() != first, "another bill, another picture");
    t.key(ch(" "), NONE);
    for c in "zz9".chars() {
        t.key(Key::Char(c.into()), NONE);
    }
    assert!(t.b_rows.is_empty());
    t.key(ch(" "), NONE);
    assert_eq!((t.dialog, t.b_query.as_str()), (Dialog::Bills, "zz9"));
}

/// Up and Down move a long receipt and stop at its ends; a short one stays where it is.
#[test]
fn a_long_receipt_moves_and_stops_at_its_ends() {
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count
    let seen = |d: &Driver| crate::fitcheck::pixels(d);
    let pay_and_look = |d: &Driver| {
        d.key(SK::F10);
        d.key(SK::Return);
        d.key(SK::F9);
        d.text(" ");
        assert_eq!(d.s().get_dialog(), 18);
    };
    d.add("sugar 1");
    pay_and_look(&d);
    let short = seen(&d);
    d.key(SK::DownArrow);
    assert!(seen(&d) == short, "all of it is on the screen already");
    d.key(SK::Escape);
    d.key(SK::Escape);
    for q in ["wheat atta 5", "sona masoori rice 5", "toor dal 1", "2*sugar 1", "groundnut oil 1", "tea powder 250", "4*glucose biscuits 100", "matchbox 1", "2*coriander powder 100", "milk 1", "bread 400", "eggs 12"] {
        d.add(q);
    }
    pay_and_look(&d);
    let top = seen(&d);
    d.key(SK::UpArrow);
    assert!(seen(&d) == top, "nothing above the top");
    d.key(SK::DownArrow);
    assert!(seen(&d) != top, "Down moves it, also after an Up at the top");
    for _ in 0..40 {
        d.key(SK::DownArrow);
    }
    let end = seen(&d);
    d.key(SK::DownArrow);
    assert!(seen(&d) == end, "nothing below the end");
    d.key(SK::UpArrow);
    assert!(seen(&d) != end, "one Up moves it back at once");
    for _ in 0..40 {
        d.key(SK::UpArrow);
    }
    assert!(seen(&d) == top);
}

/// Two tills in one program: the second one's first picture is its own, not the first one's.
#[test]
fn another_till_never_shows_the_last_tills_picture() {
    let shown = |q: &str| {
        let d = start(Box::new(MemoryStore::sample()), sample_clock());
        d.text("1");
        d.typ("1111");
        d.key(SK::Return);
        d.key(SK::Escape); // skip the count
        d.add(q);
        d.key(SK::F10);
        d.key(SK::Return);
        d.key(SK::F9);
        d.text(" ");
        let dots: Vec<bool> = d.s().get_b_slip().to_rgb8().unwrap().as_slice().iter().map(|p| p.r < 0x80).collect();
        assert!(dots == d.h.till.borrow().b_slip.as_ref().unwrap().px, "{q}: the screen has this till's picture");
    };
    shown("sugar 1");
    shown("3*tea powder 250");
}
