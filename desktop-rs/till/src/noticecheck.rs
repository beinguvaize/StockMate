//! The line over the bill in the smallest window, with the longest values: its words end before
//! what stands at the right end. Words that are too long end in "…", and nothing else says so.
//! Not a `cargo test`: see `fitcheck::clock_words`.

use crate::app::NetView;
use crate::clock::{FixedClock, Stamp};
use crate::drive::{sample_clock, start, Driver};
use crate::fitcheck::{pixels, SIZES};
use crate::store::MemoryStore;
use crate::sync::Phase;
use crate::S;
use slint::platform::Key as SK;
use slint::{ComponentHandle, Model};
use std::rc::Rc;

/// Wide enough for any of them.
const WIDE: u32 = 2400;
/// Where the words begin; and what is kept free at the line's end, and before its right part.
const LEFT: u32 = 67;
const END: u32 = 14;
const GAP: u32 = 10;

/// The line's last pixel, and the stretches of words in it: 40 empty pixels divide two.
fn spans(px: &[(u8, u8, u8)], w: u32) -> (u32, Vec<(u32, u32)>) {
    let at = |x: u32, y: u32| px[(y * w + x) as usize];
    // between the icon and the words
    let colour = at(61, 149);
    let end = (61..w).find(|x| at(*x, 135) != colour).expect("the end of the line");
    let mut found: Vec<(u32, u32)> = vec![];
    for x in (62..end - 2).filter(|x| (138..160).any(|y| at(*x, y) != colour)) {
        match found.last_mut() {
            Some(l) if x - l.1 < 40 => l.1 = x,
            _ => found.push((x, x)),
        }
    }
    (end, found)
}

type Set = Box<dyn Fn(&S)>;

/// How many pixels are free after the last word (less than none: that many are missing).
fn free(d: &mut Driver, set: &Set) -> i64 {
    let mut draw = |w: u32| {
        d.size(w, SIZES[0].1);
        for _ in 0..3 {
            set(&d.s());
            let _ = pixels(d);
        }
        spans(&pixels(d), w)
    };
    let (_, wide) = draw(WIDE);
    let (end, _) = draw(SIZES[0].0);
    let needs = wide[0].1 + 1 - LEFT;
    let right = if wide.len() > 1 { wide[wide.len() - 1].1 - wide[1].0 + 1 + GAP } else { 0 };
    i64::from(end - END - LEFT) - i64::from(right) - i64::from(needs)
}

pub fn run(check: &mut dyn FnMut(&str, bool, String)) {
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    d.add("2*sugar 1");
    let bills = |s: &S| {
        s.set_sync_waiting(99_999);
        s.set_sync_sent(99_999);
        s.set_last_sent("10:58 pm".into());
    };
    // a day and a time as long as they come; a till that may be offline for 30 days
    let days = |s: &S, n: i32| {
        s.set_banner_plan(30);
        s.set_banner_days(n);
        s.set_banner_day(28);
        s.set_banner_mon(11);
        s.set_banner_time("12:58".into());
    };
    // the same lines when most of the days are used: these say them, too
    let near = move |s: &S| {
        days(s, 29);
        s.set_banner_near(true);
    };
    let bill = |s: &S, number: &str| {
        s.set_problem_bill(number.into());
        s.set_problem_ref("99999".into());
    };
    // the longest series there is
    const LONG: &str = "SHOPAB/26-27/99999";
    let lines: Vec<(i32, &str, Set)> = vec![
        (1, "offline", Box::new(bills)),
        (2, "sending", Box::new(bills)),
        (3, "not confirmed", Box::new(move |s| bill(s, LONG))),
        (4, "refused", Box::new(move |s| bill(s, LONG))),
        (5, "no contact", Box::new(move |s| { bills(s); days(s, 29) })),
        (6, "stopped after the days", Box::new(move |s| days(s, 20_000))),
        (7, "clock behind", Box::new(|_| {})),
        (8, "clock too far behind", Box::new(|_| {})),
        (9, "signed out", Box::new(bills)),
        (10, "never a backup", Box::new(|s| s.set_bk_ever(false))),
        (10, "the backup failed", Box::new(|s| { s.set_bk_ever(true); s.set_bk_days(1) })),
        (10, "no backup for days", Box::new(|s| { s.set_bk_ever(true); s.set_bk_days(20_000) })),
        (11, "taken out", Box::new(|s| s.set_taken_left("99999".into()))),
        (12, "GST waits", Box::new(|_| {})),
        (13, "clock wrong, ahead", Box::new(|s| s.set_banner_ahead(20_000 * 86_400))),
        (13, "clock wrong, behind", Box::new(|s| s.set_banner_ahead(-20_000 * 86_400))),
        (14, "many bills, the first day", Box::new(move |s| { bills(s); days(s, 0) })),
        (4, "refused, day 29", Box::new(move |s| { bill(s, LONG); near(s) })),
        (7, "clock behind, day 29", Box::new(near)),
        (9, "signed out, day 29", Box::new(move |s| { bills(s); near(s) })),
        (12, "GST waits, day 29", Box::new(near)),
        (14, "many bills, later", Box::new(move |s| { bills(s); days(s, 29) })),
    ];
    // a new line must come into this list
    let last = crate::app::Banner::ManyWaiting as i32;
    check("notice lines: every kind is measured", (1..=last).all(|k| lines.iter().any(|l| l.0 == k)), format!("{last}"));
    for (kind, name, set) in lines {
        let n = free(&mut d, &(Box::new(move |s: &S| { s.set_banner(kind); s.set_banner_near(false); set(s) }) as Set));
        check(&format!("1280 x 720, line {kind}, {name}: the longest words fit"), n >= 4, format!("{n} px free"));
    }
    let n = free(&mut d, &(Box::new(move |s: &S| { s.set_banner(3); bill(s, &LONG.repeat(3)) }) as Set));
    check("1280 x 720: a line that is too long is seen", n < 0, format!("{n} px free"));
    counts(&d, check);
    drop(d);
    codes(check);
}

/// One bill is not "1 bills", and none is said without a figure.
fn counts(d: &Driver, check: &mut dyn FnMut(&str, bool, String)) {
    let w = d.ui.global::<crate::Words>();
    let since = |n| w.invoke_no_contact(n, "12 Dec, 08:00".into());
    let end = "The owner signs in again with F8 on the cashier screen.";
    let said: Vec<(&str, String, String)> = vec![
        ("signed out, 0", w.invoke_signed_out(0).into(), format!("Signed out of the shop — no bills are waiting here. {end}")),
        ("signed out, 1", w.invoke_signed_out(1).into(), format!("Signed out of the shop — 1 bill is waiting here, safe. {end}")),
        ("signed out, 2", w.invoke_signed_out(2).into(), format!("Signed out of the shop — 2 bills are waiting here, safe. {end}")),
        ("signed out near the limit, 0", w.invoke_signed_out_near(0).into(), format!("Signed out — no bills wait here. {end}")),
        ("signed out near the limit, 1", w.invoke_signed_out_near(1).into(), format!("Signed out — 1 bill waits here, safe. {end}")),
        ("signed out near the limit, 2", w.invoke_signed_out_near(2).into(), format!("Signed out — 2 bills wait here, safe. {end}")),
        ("offline, 1", w.invoke_offline(1).into(), "Working offline. Billing carries on. 1 bill will send by itself when the internet is back.".into()),
        ("offline, 2", w.invoke_offline(2).into(), "Working offline. Billing carries on. 2 bills will send by themselves when the internet is back.".into()),
        ("no contact, 0", since(0).into(), "No contact with the server since 12 Dec, 08:00. Billing carries on.".into()),
        ("no contact, 1", since(1).into(), "No contact with the server since 12 Dec, 08:00. Billing carries on; 1 bill is safe on this PC.".into()),
        ("no contact, 2", since(2).into(), "No contact with the server since 12 Dec, 08:00. Billing carries on; 2 bills are safe on this PC.".into()),
    ];
    for (what, is, wanted) in said {
        check(&format!("the words for {what}"), is == wanted, is);
    }
}

/// The line about a refused bill has only its Ref. The code, for support, is where the line points.
fn codes(check: &mut dyn FnMut(&str, bool, String)) {
    for code in ["BILL_NO_TAKEN", "P0001", "TILL_UNPAID_NEEDS_CUSTOMER"] {
        let shop = crate::synclook::shop(true);
        // only the bill is refused, not the customer as well
        shop.conn().execute("UPDATE outbox SET state = 'waiting', code = NULL WHERE code = 'SERVER_REFUSED'", []).expect("customer");
        let n = shop.conn().execute("UPDATE outbox SET code = ?1, last_error = ?1 || ': as the server said it' WHERE code = 'BILL_NO_TAKEN'", [code]).expect("code");
        assert_eq!(n, 1);
        let d = start(Box::new(shop), Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330))));
        d.h.till.borrow_mut().set_net(NetView { phase: Phase::Linked, online: true, ready: true, linked: true, ..Default::default() });
        d.text("1");
        d.typ("1111");
        d.key(SK::Return);
        let s = d.s();
        let (line, at) = (s.get_banner(), s.get_problem_ref());
        d.ctrl_shift("S");
        let row = (0..s.get_sy_rows().row_count()).filter_map(|i| s.get_sy_rows().row_data(i)).find(|r| r.seq.to_string() == at.as_str());
        let said = row.map(|r| r.detail.to_string());
        check(
            &format!("a bill refused with {code}: Ctrl Shift S has the code and the server's words under its Ref"),
            line == 4 && s.get_screen() == 9 && said.as_deref() == Some(format!("{code}: as the server said it").as_str()),
            format!("line={line} screen={} ref={at} {said:?}", s.get_screen()),
        );
    }
}
