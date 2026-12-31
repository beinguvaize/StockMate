//! A saved bill's receipt on the screen (F9, Space): the paper's own picture, and nothing else
//! happens: no key and no click there prints, saves or sends.
use super::*;
use crate::clock::FixedClock;
use crate::drive::{sample_clock, start, Driver};
use crate::fakeprinter::{Behaviour, FakePrinter};
use crate::money::{GST, INR};
use crate::store::MemoryStore;
use slint::platform::Key as SK;
use slint::Model;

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
        let dots: Vec<bool> = d.s().get_b_slip().iter().flat_map(|part| part.to_rgb8().unwrap().as_slice().iter().map(|p| p.r < 0x80).collect::<Vec<_>>()).collect();
        assert!(dots == d.h.till.borrow().b_slip.as_ref().unwrap().px, "{q}: the screen has this till's picture");
    };
    shown("sugar 1");
    shown("3*tea powder 250");
}

/// Is there ink on the screen in these rows, `half` px to each side of the middle `x`?
fn ink(d: &Driver, x: u32, half: u32, rows: std::ops::Range<u32>) -> usize {
    let px = crate::fitcheck::pixels(d);
    rows.filter(|y| (x - half..x + half).any(|x| { let p = px[(y * d.w + x) as usize]; u32::from(p.0) + u32::from(p.1) + u32::from(p.2) < 300 })).count()
}

/// 150 lines: every view of the paper down to its end shows something, on both papers.
#[test]
fn a_very_long_receipt_is_drawn_to_its_end() {
    for paper in [Paper::Mm80, Paper::Mm58] {
        let d = start(Box::new(MemoryStore::sample()), sample_clock());
        d.text("1");
        d.typ("1111");
        d.key(SK::Return);
        d.key(SK::Escape); // skip the count
        d.h.till.borrow().spool.set_settings(PrintSettings { paper, ..PrintSettings::default() });
        d.add("sugar 1");
        long(&d);
        d.key(SK::F10);
        d.key(SK::Return);
        d.key(SK::F9);
        d.text(" ");
        assert_eq!(d.s().get_dialog(), 18);
        let (w, h) = (d.s().get_b_slip_w() as f32, d.s().get_b_slip_h() as f32);
        assert!(h > 5_000.0, "long enough: {h}");
        assert!(d.s().get_b_slip().iter().all(|part| part.size().height <= 1152));
        for k in 0..=(h * 0.625 / 80.0) as usize {
            assert!(ink(&d, d.w / 2, (w * 0.625 / 2.0) as u32 - 4, 180..d.h_px - 180) > 20, "{paper:?}: nothing drawn after {k} Down");
            d.key(SK::DownArrow);
        }
    }
}

/// The open bill gets 150 lines.
fn long(d: &Driver) {
    let mut t = d.h.till.borrow_mut();
    let l = t.bill.lines[0].clone();
    for i in 1..150 {
        t.bill.lines.push(crate::bill::Line { name: format!("Item {}", i + 1), ..l.clone() });
    }
}

/// The return slip shown after a return of 150 lines, too.
#[test]
fn a_very_long_return_slip_is_drawn_to_its_end() {
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count
    d.add("sugar 1");
    long(&d);
    d.key(SK::F10);
    d.key(SK::Return);
    d.key(SK::F9);
    d.key(SK::Return);
    d.h.till.borrow_mut().r_qty = vec!["1".into(); 150]; // typed one by one it takes a minute
    d.key(SK::Return);
    d.key(SK::Return);
    assert_eq!(d.h.till.borrow().dialog, Dialog::ReturnDone);
    assert!(d.s().get_rd_slip_h() > 5_000);
    // the slip lies in the middle of the left page (x 28..936, y 101..702)
    let top = crate::fitcheck::pixels(&d);
    let position = slint::LogicalPosition::new(482.0, 400.0);
    d.win.dispatch_event(slint::platform::WindowEvent::PointerScrolled { position, delta_x: 0.0, delta_y: -100_000.0 });
    assert!(crate::fitcheck::pixels(&d) != top, "the wheel moved the slip");
    assert!(ink(&d, 482, 150, 110..690) > 100, "the end of the slip is drawn");
}

/// A bill whose lines are gone, one or all, is neither shown nor printed as a paper with a total and no items.
#[test]
fn a_bill_without_its_items_is_not_shown_and_not_printed() {
    let printer = FakePrinter::start(Behaviour::Normal);
    let mut t = till(&printer);
    t.key(Key::F(9), NONE);
    let id = t.b_rows[t.b_cur].id.clone();
    let number = t.b_rows[t.b_cur].number.clone();
    let said = Some(Toast::Msg(Msg::ItemsUnreadable, number));
    for gone in ["line_no = 0", "true"] {
        t.store.file().unwrap().conn().execute(&format!("DELETE FROM bill_lines WHERE bill_id = ?1 AND {gone}"), [&id]).unwrap();
        for (key, m) in [(" ", NONE), ("p", CTRL)] {
            t.key(ch(key), m);
            assert_eq!((t.dialog, t.b_slip.is_some(), &t.toast), (Dialog::Bills, false, &said), "{gone} {key}");
        }
    }
    // the next bill prints, and is the only paper that came
    t.key(Key::Down, NONE);
    t.key(ch("p"), CTRL);
    assert!(matches!(t.toast, Some(Toast::Msg(Msg::Reprinting, _))));
    assert!(t.spool.wait_idle(20_000));
    assert_eq!(printer.wait_jobs(1).len(), 1);
}

/// A scanned code with a space in it neither closes the receipt nor goes to the list behind it.
#[test]
fn a_scanned_code_with_a_space_stays_out_of_the_list() {
    let printer = FakePrinter::start(Behaviour::Normal);
    let mut t = till(&printer);
    let now = Rc::new(std::cell::Cell::new(10_000u64));
    let c = now.clone();
    t.key_time = Some(Box::new(move || std::time::Duration::from_millis(c.get())));
    let scan = |t: &mut Till, code: &str| {
        now.set(now.get() + 2_000);
        for x in code.chars() {
            t.key(ch(&x.to_string()), NONE);
            now.set(now.get() + 10);
        }
        t.key(Key::Enter, NONE);
        now.set(now.get() + 2_000);
    };
    t.key(Key::F(9), NONE);
    let rows = t.b_rows.len();
    look(&mut t);
    scan(&mut t, "AB 12 7");
    assert_eq!((t.dialog, t.b_query.as_str()), (Dialog::Receipt, ""));
    // the space comes first: it closes the receipt, and the rest is dropped
    scan(&mut t, " 12");
    assert_eq!((t.dialog, t.b_query.as_str(), t.b_rows.len()), (Dialog::Bills, "", rows));
    // a hand's next key is a key again
    t.key(ch("9"), NONE);
    assert_eq!(t.b_query, "9");
}
