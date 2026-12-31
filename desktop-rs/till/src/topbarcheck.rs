//! The top bar in the smallest window: what is wrong with the printer and the drawer stands there
//! in words, whatever else is in the bar. With ordinary values nothing gives way for it.

use crate::drive::{sample_clock, start, Driver};
use crate::fitcheck::{on_the_border, pixels, SIZES};
use crate::store::MemoryStore;
use crate::S;
use slint::platform::Key as SK;

/// What is wrong: `S.printer-fault` (0 = nothing), the drawer, the backup.
const FAULTS: [(i32, bool, bool); 7] = [(0, false, false), (2, false, false), (3, false, false), (3, true, false), (0, true, false), (0, false, true), (3, true, true)];

fn set(s: &S, big: bool, sync: i32, (printer, drawer, backup): (i32, bool, bool)) {
    let n = if big { 99_999 } else { 12 };
    s.set_sync_state(sync);
    s.set_sync_ever(true);
    s.set_sync_waiting(n);
    s.set_sync_sent(n);
    s.set_shift_open(true);
    s.set_shift_total(if big { "₹99,99,999.00" } else { "₹12,450.00" }.into());
    s.set_shift_bills(if big { 99_999 } else { 86 });
    s.set_held_count(if big { 999 } else { 3 });
    s.set_till_name(if big { "Counter 100" } else { "Counter 1" }.into());
    s.set_cashier_name(if big { "Mohammed Abdul Rahiman Kunju" } else { "Anil" }.into());
    s.set_printer_set(true);
    s.set_printer_bad(printer > 0);
    s.set_printer_fault(printer);
    s.set_drawer_bad(drawer);
    s.set_bk_on(true);
    s.set_bk_chosen(true);
    s.set_bk_alarm(backup);
}

/// How wide the pills of this colour are, from left to right. Along a row above every icon and
/// letter: 52 is the bar, 30 a pill.
fn pills(px: &[(u8, u8, u8)], w: u32, colour: (u8, u8, u8)) -> Vec<u32> {
    let row = &px[(14 * w) as usize..(15 * w) as usize];
    row.split(|p| *p != colour).filter(|r| r.len() > 8).map(|r| r.len() as u32).collect()
}

pub fn run(check: &mut dyn FnMut(&str, bool, String)) {
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    let look = |d: &mut Driver, w: u32, big: bool, sync: i32, fault| {
        d.size(w, SIZES[0].1);
        for _ in 0..3 {
            set(&d.s(), big, sync, fault);
            let _ = pixels(d);
        }
        let px = pixels(d);
        (pills(&px, w, (0xFD, 0xEC, 0xEC)), pills(&px, w, (0x11, 0x14, 0x18)), on_the_border(d))
    };
    for big in [false, true] {
        for sync in 0..5 {
            for fault in FAULTS {
                // with all the room there is, and in the smallest window
                let (red, _, _) = look(&mut d, 2400, big, sync, fault);
                let (red_small, _, border) = look(&mut d, SIZES[0].0, big, sync, fault);
                // the printer's and the drawer's are the first ones
                let n = usize::from(fault.0 > 0) + usize::from(fault.1);
                let said = red.len() >= n && red[..n].iter().all(|w| *w > 60) && red_small.get(..n) == red.get(..n);
                let values = if big { "the longest" } else { "ordinary" };
                check(
                    &format!("top bar, {values} values, sending {sync}, faults {fault:?}: the faults are said in words"),
                    said && border.is_none(),
                    format!("{red:?} {red_small:?} {border:?}"),
                );
            }
        }
    }
    drop(d);
    the_seller(check);
}

/// The seller's name gives way for what is wrong. It is still there to read, and the bill is theirs.
fn the_seller(check: &mut dyn FnMut(&str, bool, String)) {
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape);
    d.size(SIZES[0].0, SIZES[0].1);
    let now = |d: &Driver, name: &str, bad: bool| {
        {
            let mut t = d.h.till.borrow_mut();
            t.sync_demo = crate::app::SyncDemo::NeedsOwner;
            (t.printer_bad, t.drawer_bad, t.toast) = (bad, bad, None);
            if let Some(c) = &mut t.cashier {
                c.name = name.into();
            }
        }
        d.h.after();
        let _ = pixels(d);
        pixels(d)
    };
    let (name, other) = ("Mohammed Abdul Rahiman Kunju", "Mohammed Abdul Rahiman Kunhi");
    let dark = |px: &[(u8, u8, u8)]| pills(px, SIZES[0].0, (0x11, 0x14, 0x18)).last().copied();
    let (there, gone) = (now(&d, name, false), now(&d, name, true));
    let (wide, small) = (dark(&there), dark(&gone));
    check("top bar: a long name gives way for the printer and the drawer", small < wide && small.is_some_and(|w| w > 60), format!("{wide:?} {small:?}"));
    check("and comes back after it", now(&d, name, false) == there, String::new());
    now(&d, name, true);
    d.ctrl("u");
    let menu = now(&d, name, true);
    check("Ctrl U shows the whole name meanwhile", menu != now(&d, other, true), String::new());
    d.key(SK::Escape);
    // the store writes down who is signed in, not what the bar shows: a bill before and one now
    let sell = |bad: bool| {
        now(&d, name, bad);
        d.add("2*sugar 1");
        d.key(SK::F10);
        d.key(SK::Return);
        let t = d.h.till.borrow();
        let bills: Vec<_> = t.store.shift_bills().iter().map(|b| b.id.clone()).collect();
        bills.iter().map(|id| t.store.bill_receipt(id).map(|r| r.cashier)).collect::<Vec<_>>()
    };
    let (one, two) = (sell(false), sell(true));
    let me = one.last().cloned().flatten();
    check("and the bill is booked under the one who is signed in", two.len() == one.len() + 1 && me.is_some_and(|m| !m.is_empty()) && two.iter().all(|c| *c == one[0]), format!("{one:?} {two:?}"));
}
