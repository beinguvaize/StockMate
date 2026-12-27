//! Does everything fit in a small window? A row that needs more room than there is pushes what is
//! to the right of it out of the window, and nothing says so: the bill's amounts were cut off at
//! 1280 x 720. Every screen leaves an empty border on the right and at the bottom, so whatever is
//! pushed out has to be drawn on that border first. The pixels tell, for every screen alike.

use crate::app::SyncDemo;
use crate::clock::Clock;
use crate::drive::{sample_clock, start, Driver};
use crate::headless;
use crate::store::{MemoryStore, TillStore};
use slint::platform::software_renderer::PremultipliedRgbaColor;
use slint::platform::Key as SK;
use std::path::Path;

/// The smallest window (`app.slint`), the usual one, a large one.
pub(crate) const SIZES: [(u32, u32); 3] = [(1280, 720), (1366, 768), (1920, 1080)];
/// `Tok.gap` and `Tok.topbar-h`; the top bar's border is 12 wide.
const GAP: u32 = 10;
const BAR: u32 = 52;

/// The window as it is drawn now, row by row.
pub(crate) fn pixels(d: &Driver) -> Vec<(u8, u8, u8)> {
    let (w, h) = (d.w, d.h_px);
    slint::platform::update_timers_and_animations();
    let mut px = vec![PremultipliedRgbaColor::default(); (w * h) as usize];
    d.win.request_redraw();
    headless::draw(&d.win, &mut px, w);
    px.iter().map(|p| (p.red, p.green, p.blue)).collect()
}

/// Where something is drawn on the border: its first pixel.
pub(crate) fn on_the_border(d: &Driver) -> Option<String> {
    let (w, h) = (d.w, d.h_px);
    let px = pixels(d);
    let at = |x: u32, y: u32| px[(y * w + x) as usize];
    let empty = at(0, h - 1);
    for y in 0..h {
        let from = if y >= h - GAP { 0 } else { w - if y < BAR { 12 } else { GAP } };
        if let Some(x) = (from..w).find(|x| at(*x, y) != empty) {
            return Some(format!("something is drawn at {x},{y}"));
        }
    }
    None
}

/// Goes through the screens in every size. `shots`: also a PNG of each in the smallest one.
pub fn run(shots: Option<&Path>, check: &mut dyn FnMut(&str, bool, String)) {
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    let mut n = 0;
    let mut look = |d: &mut Driver, name: &str| {
        for (w, h) in SIZES {
            d.size(w, h);
            let mut found = on_the_border(d);
            // the pane cuts off what is too long in it, so the border stays empty
            if d.s().get_screen() == 2 && d.s().get_dialog() == 0 {
                let (ends, room) = (d.s().get_pay_ends(), (h - GAP) as f32);
                found = found.or((ends <= 0.0 || ends > room).then(|| format!("Take payment ends at {ends}, the pane at {room}")));
            }
            check(&format!("{w} x {h}, {name}: nothing is cut off"), found.is_none(), found.unwrap_or_default());
        }
        let (w, h) = SIZES[0];
        d.size(w, h);
        n += 1;
        shots.iter().for_each(|dir| d.shot(dir, &format!("50-{n:02}-1280-{}", name.replace([' ', ','], "-"))));
    };
    look(&mut d, "sign in");
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    look(&mut d, "open shift");
    d.key(SK::Escape); // skip the count
    look(&mut d, "billing, empty");
    for q in ["wheat atta 5", "sona masoori rice 5", "toor dal 1", "2*sugar 1"] {
        d.add(q);
    }
    look(&mut d, "billing");
    d.key(SK::F10);
    look(&mut d, "payment");
    d.key(SK::Return);

    // the longest that can stand there: large figures, a long name, every fault
    d.add("900*sona masoori rice 5");
    d.key(SK::F10);
    d.key(SK::Return);
    d.add("900*sona masoori rice 5");
    let set = |d: &Driver, demo: SyncDemo, bad: bool| {
        {
            let mut t = d.h.till.borrow_mut();
            t.sync_demo = demo;
            (t.printer_bad, t.drawer_bad) = (bad, bad);
            // its shadow falls on the border
            t.toast = None;
            if let Some(c) = &mut t.cashier {
                c.name = "Mohammed Abdul Rahiman Kunju".into();
            }
        }
        d.h.after();
    };
    set(&d, SyncDemo::NeedsOwner, false);
    look(&mut d, "billing, large, needs the owner");
    set(&d, SyncDemo::Offline, true);
    look(&mut d, "billing, large, offline, printer and drawer");
    set(&d, SyncDemo::NeedsOwner, true);
    look(&mut d, "billing, large, needs the owner, printer and drawer");
    d.h.till.borrow_mut().print_status.missed = (1..=60).map(|n| format!("C1/26-27/{n}")).collect();
    d.h.after();
    look(&mut d, "billing, large, all faults, 60 bills did not print");
    d.key(SK::F10);
    look(&mut d, "payment, large, all faults");
    d.key(SK::Return);
    set(&d, SyncDemo::NeedsOwner, true);
    d.key(SK::F9);
    d.text(" ");
    look(&mut d, "a receipt looked at");
    d.key(SK::Escape);
    d.key(SK::Return);
    set(&d, SyncDemo::NeedsOwner, true);
    look(&mut d, "return, all faults");
    d.ctrl("a");
    d.key(SK::Return);
    d.key(SK::Return);
    set(&d, SyncDemo::NeedsOwner, true);
    look(&mut d, "return done, all faults");
    d.key(SK::Return);
    d.key(SK::F12);
    set(&d, SyncDemo::NeedsOwner, true);
    look(&mut d, "close shift, all faults");
}

/// The line over the bill in the smallest window, on a till with these settings: which one it is,
/// and how many pixels are free after its last word. Words that are too long end in "…" at the
/// line's end, so the border does not tell; next to nothing is free then.
fn line_over_the_bill(settings: &[(&str, i64)]) -> (i32, u32) {
    let mut s = MemoryStore::sample();
    for (k, v) in settings {
        s.set_setting(k, &v.to_string()).unwrap();
    }
    let mut d = start(Box::new(s), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    d.add("2*sugar 1");
    d.size(SIZES[0].0, SIZES[0].1);
    let _ = pixels(&d);
    let px = pixels(&d);
    let at = |x: u32, y: u32| px[(y * d.w + x) as usize];
    // the line is 38 high under the search box; its colour, between the icon and the words, goes on
    // above the words up to the line's end, 14 before which the words have to stop
    let (top, colour) = (130, at(61, 149));
    let end = (61..d.w).find(|x| at(*x, top + 5) != colour).expect("the end of the line");
    let last = (61..end).rev().find(|x| (top + 8..top + 30).any(|y| at(*x, y) != colour)).expect("words");
    (d.s().get_banner(), (end - 14).saturating_sub(last))
}

/// The words about a wrong clock, in the smallest window. Not a `cargo test`: there a window on a
/// second thread sets the same words tighter than the till ever does (one thread draws its screens).
pub fn clock_words(check: &mut dyn FnMut(&str, bool, String)) {
    let now = sample_clock().now().unix;
    // 119 minutes, 47 hours, and 20,000 days: a clock at its first day after the battery was empty
    for secs in [660, 7_199, 172_799, 400 * 86_400, 20_000 * 86_400] {
        for ahead in [secs, -secs] {
            let (line, free) = line_over_the_bill(&[("last_sync_unix", now - ahead), ("server_offset_secs", -ahead), ("clock_high_water_unix", now)]);
            check(&format!("1280 x 720, clock {ahead} s ahead: the words fit"), line == 13 && free > 20, format!("line {line}, {free} px free"));
        }
    }
    // that this can tell: the words about bills being stopped are too long for this window (when
    // they are made shorter, take another long line here)
    let (line, free) = line_over_the_bill(&[("clock_high_water_unix", now + 7 * 3_600)]);
    check("1280 x 720: words that are too long are seen", line == 8 && free < 12, format!("line {line}, {free} px free"));
}

#[test]
fn everything_fits_in_a_small_window() {
    let mut bad = Vec::new();
    run(None, &mut |name, ok, why| {
        if !ok {
            bad.push(format!("{name}: {why}"));
        }
    });
    assert!(bad.is_empty(), "\n{}", bad.join("\n"));
}

/// Two columns: a name of three lines lost its FIRST line, and "Christopher Alexander ..." was
/// somebody called Alexander. A tile must look different if only the first word is.
#[test]
fn a_long_name_keeps_its_first_word() {
    use crate::store::{Cashier, Role};
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.size(1280, 720);
    let drawn = |first: &str| {
        let names = [first, "Muhammed Abdurahiman Kunhalikutty Thangal", "Meenakshi Sundareswaran Venkataraman Iyer", "Anil", "Ravi"];
        {
            let mut t = d.h.till.borrow_mut();
            t.cashiers = names.iter().enumerate().map(|(i, n)| Cashier { id: i as u32 + 1, name: n.to_string(), role: Role::Cashier }).collect();
        }
        d.h.after();
        assert_eq!(d.s().get_cashier_cols(), 2);
        pixels(&d)
    };
    let one = drawn("Christopher Alexander Montgomery-Fitzgerald");
    assert!(one == drawn("Christopher Alexander Montgomery-Fitzgerald"));
    assert!(one != drawn("Chrystopher Alexander Montgomery-Fitzgerald"), "the first word is not drawn");
}
