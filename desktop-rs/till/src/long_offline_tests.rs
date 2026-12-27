//! A long time without internet, against the test server: over the turn of the financial year, and for a week.
//! The till's clock and the server's are set; the network thread keeps the PC's own, so it sees a clock that is
//! months off at the contact and right on the bills.
use super::gst_tests::{pay, press, scan, Shop};
use super::*;
use crate::clock::FixedClock;
use crate::mock::Faults;
use crate::money::{GST, INR};
use crate::store::{Cashier, Role, Shift};
use crate::sync::Phase;

fn at(month: u32, day: u32, h: u32, m: u32) -> Stamp {
    Stamp::civil(2027, month, day, h, m, 330)
}

/// A shop whose server was reached last at this moment, with `days` offline in its plan.
fn shop(name: &str, last: Stamp, days: i64) -> Shop {
    Shop::with(name, |s| {
        s.set_time(last.unix);
        s.offline_days = days;
    })
}

/// The till starts without internet.
fn start(shop: &Shop, clock: &Rc<FixedClock>) -> Till {
    let mut t = Till::new(Box::new(shop.file()), clock.clone(), INR, GST);
    t.screen = Screen::Billing;
    t.set_net(NetView { phase: Phase::Linked, online: false, ready: true, linked: true, ..Default::default() });
    t
}

/// The shift of the test shop was opened by the PC's own clock: a new one by the till's.
fn new_shift(t: &mut Till) {
    let now = t.clock.now();
    if t.store.shift().is_some() {
        t.store.close_shift(0, "", now).unwrap();
    }
    t.store.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 0, count_skipped: false }).unwrap();
}

fn sell(t: &mut Till) -> crate::store::SavedBill {
    scan(t);
    pay(t);
    t.last_saved.clone().unwrap()
}

fn void(t: &mut Till, b: &crate::store::SavedBill) {
    let by = Cashier { id: 1, name: "Meera".into(), role: Role::Owner };
    let now = t.clock.now();
    t.store.void_bill(&b.id, &by, "typed twice", now).unwrap();
}

/// The internet is back at this moment, with answers that get lost: everything is on the server once, as it was
/// made here, in the order it was made.
fn all_is_booked(shop: &Shop, back: Stamp, bills: usize) {
    shop.m.with(|s| {
        s.set_time(back.unix);
        s.faults = Faults { drop_before: 5, drop_after: 10, fail_502_after: 5, duplicate: 5, ..Faults::none() };
    });
    let h = shop.online();
    assert_eq!(shop.booked(), (bills, 0), "bills on the server, and of these with another total");
    h.stop();
    let file = shop.file();
    let v = crate::mock::verify(&shop.m, file.conn());
    assert_eq!((v.problems, v.refused, v.held), (vec![], 0, 0));
    assert_eq!((file.waiting().bills, file.waiting().refused), (0, 0));
    shop.m.with(|s| {
        let flagged: Vec<_> = s.sales.values().filter(|b| !b.flags.is_empty()).map(|b| (b.bill_no.clone(), b.flags.clone())).collect();
        assert!(flagged.is_empty(), "every bill keeps its time: {flagged:?}");
        // the day on the server is the shop's day, also for a bill just after midnight, which is the day before in UTC
        for b in file.recent_bills(10_000) {
            let there = s.table_mut("sales").iter().find(|r| r["id"] == b.id.as_str()).unwrap().clone();
            let day = format!("{:04}-{:02}-{:02}", b.at.year, b.at.month, b.at.day);
            assert_eq!((there["bill_no"].as_str(), there["date"].as_str()), (Some(b.number.as_str()), Some(day.as_str())));
        }
    });
}

/// Bills of 31 March wait while the till sells on 1 April: each keeps the number and the year of its own day,
/// also what is voided or comes back in the new year, and after a restart.
#[test]
fn the_financial_year_turns_while_bills_wait() {
    let shop = shop("year", at(3, 29, 18, 0), 30);
    let clock = Rc::new(FixedClock::at(at(3, 31, 23, 50)));
    let mut t = start(&shop, &clock);
    new_shift(&mut t);
    let old: Vec<_> = (0..3).map(|_| sell(&mut t)).collect();
    clock.set(at(3, 31, 23, 59));
    scan(&mut t); // this one is paid in the new year
    clock.set(at(4, 1, 0, 1));
    pay(&mut t);
    let first = t.last_saved.clone().unwrap();
    let numbers: Vec<&str> = old.iter().chain([&first]).map(|b| b.number.as_str()).collect();
    assert_eq!(numbers, ["C1/26-27/1", "C1/26-27/2", "C1/26-27/3", "C1/27-28/1"]);
    // in the new year a bill of the old one is voided, and goods of another come back
    void(&mut t, &old[1]);
    let now = t.clock.now();
    let back = t.store.save_return(now, &old[0].id, &[MILLI], Method::Cash).unwrap();
    assert_eq!(back.amount, 11_800);
    drop(t);
    let mut t = start(&shop, &clock);
    assert_eq!(sell(&mut t).number, "C1/27-28/2");
    assert_eq!(t.store.waiting().bills, 7, "5 bills, a void and a return");
    drop(t);
    all_is_booked(&shop, at(4, 3, 10, 0), 5);
    shop.m.with(|s| {
        assert!(s.sales[&old[1].id].voided);
        assert_eq!(s.returns.len(), 1);
    });
    // and the numbers go on after the contact
    clock.set(at(4, 3, 10, 5));
    let mut t = start(&shop, &clock);
    assert_eq!((t.offline_view().banner, sell(&mut t).number.as_str()), (Banner::None, "C1/27-28/3"));
}

/// Seven days of selling without internet, the till started anew every morning, with voids, returns and a shift a day.
/// A plan of 30 days sells on; a plan of 7 stops new bills on the minute, and loses none of those that wait.
#[test]
fn a_week_without_internet() {
    for days in [7, 30] {
        let last = at(3, 28, 9, 0);
        let shop = shop(&format!("week{days}"), last, days);
        let clock = Rc::new(FixedClock::at(last));
        let mut made = Vec::new();
        for day in 0..7 {
            let morning = Stamp::from_unix(last.unix + day * 86_400 + 600, 330);
            clock.set(morning);
            let mut t = start(&shop, &clock);
            new_shift(&mut t);
            assert_eq!((t.offline_view().days, t.bill_stop()), (day, None), "{days}, day {day}");
            for n in 0..12 {
                clock.advance_minutes(45);
                made.push(sell(&mut t));
                let b = made[made.len() - 1].clone();
                match n {
                    3 => void(&mut t, &b),
                    // of the day before, when there is one
                    7 => {
                        let of = made[made.len().saturating_sub(13)].id.clone();
                        let now = t.clock.now();
                        t.store.save_return(now, &of, &[MILLI], Method::Cash).unwrap();
                    }
                    _ => {}
                }
            }
            if day > 0 {
                assert_eq!(t.offline_view().banner, Banner::Offline24, "{days}, day {day}");
            }
        }
        // no number twice and none left out, in each of the two years
        let mut next = std::collections::HashMap::new();
        for b in &made {
            let (series, n) = b.number.rsplit_once('/').unwrap();
            let want = next.entry(series.to_string()).or_insert(0);
            *want += 1;
            assert_eq!(n, want.to_string(), "{}", b.number);
        }
        assert_eq!((made.len(), next.len()), (84, 2));

        clock.set(Stamp::from_unix(last.unix + 7 * 86_400 - 60, 330));
        let mut t = start(&shop, &clock);
        assert_eq!(t.bill_stop(), None, "{days}: a minute before");
        clock.set(Stamp::from_unix(last.unix + 7 * 86_400 + 60, 330));
        let stopped = (days == 7).then(|| (Msg::OfflineTooLong, "7".to_string()));
        assert_eq!(t.bill_stop(), stopped, "{days}: a minute after");
        scan(&mut t);
        press(&mut t, Key::F(10));
        assert_eq!(t.dialog, if days == 7 { Dialog::None } else { Dialog::Pay });
        assert_eq!(t.store.waiting().bills, 84 + 7 + 7);
        drop(t);

        all_is_booked(&shop, Stamp::from_unix(last.unix + 7 * 86_400 + 3_600, 330), 84);
        clock.set(Stamp::from_unix(last.unix + 7 * 86_400 + 3_900, 330));
        let t = start(&shop, &clock);
        assert_eq!((t.bill_stop(), t.offline_view().days), (None, 0), "{days}: one contact is enough");
    }
}
