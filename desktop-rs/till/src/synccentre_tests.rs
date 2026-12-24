use super::*;
use crate::clock::FixedClock;
use crate::money::{GST, INR};
use crate::store::MemoryStore;
use crate::synclook::shop;

fn linked() -> NetView {
    NetView { phase: Phase::Linked, online: true, ready: true, linked: true, ..Default::default() }
}

fn press(t: &mut Till, k: Key) {
    t.key(k, Mods::default());
}

fn open_page(t: &mut Till) {
    t.key(Key::Char("S".into()), Mods { ctrl: true, shift: true, ..Default::default() });
}

/// Signed in, with the shop of the pictures: two entries refused, some waiting, one sent.
fn till() -> Till {
    let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330)));
    let mut t = Till::new(Box::new(shop(true)), clock, INR, GST);
    t.net = Some(linked());
    sign_in(&mut t);
    assert_eq!(t.screen, Screen::Billing);
    t
}

fn sign_in(t: &mut Till) {
    for c in "11111".chars() {
        press(t, Key::Char(c.to_string()));
    }
    press(t, Key::Enter);
}

#[test]
fn it_opens_only_when_somebody_is_signed_in() {
    let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 12, 9, 2, 330)));
    let mut t = Till::new(Box::new(MemoryStore::sample()), clock, INR, GST);
    t.net = Some(linked());
    open_page(&mut t);
    t.pick("sync", 0);
    assert_eq!(t.screen, Screen::SignIn);

    let mut t = till();
    t.net = None;
    open_page(&mut t);
    assert_eq!(t.screen, Screen::Billing, "a till with no server has nothing to send to");
    t.net = Some(linked());
    t.dialog = Dialog::Pay;
    open_page(&mut t);
    assert_eq!(t.screen, Screen::Billing, "not over a payment");
    t.dialog = Dialog::None;
    t.pick("sync", 0);
    assert_eq!(t.screen, Screen::SyncCentre);
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::Billing);
}

#[test]
fn one_refused_entry_is_sent_again_and_no_other() {
    let mut t = till();
    open_page(&mut t);
    assert_eq!(t.sy_tab, SendTab::Refused, "what needs the owner comes first");
    let refused: Vec<i64> = t.centre().unwrap().rows.iter().map(|r| r.seq).collect();
    assert_eq!(refused.len(), 2);
    press(&mut t, Key::Enter);
    assert_eq!(t.retry_one, None, "a scanner's Enter sends nothing");
    press(&mut t, Key::Down);
    press(&mut t, Key::Down);
    press(&mut t, Key::F(10));
    assert_eq!((t.retry_one.take(), t.retry_refused), (Some(refused[1]), false));
    t.pick("sync-again", 0);
    assert_eq!(t.retry_one.take(), Some(refused[0]));
    // not on a list where nothing was refused
    press(&mut t, Key::F(2));
    press(&mut t, Key::F(10));
    press(&mut t, Key::F(4));
    press(&mut t, Key::F(10));
    assert_eq!(t.retry_one, None);
}

#[test]
fn f5_asks_the_server_now() {
    let mut t = till();
    open_page(&mut t);
    (t.wake, t.read_now) = (false, false);
    press(&mut t, Key::F(5));
    assert!(t.wake && t.read_now);
}

#[test]
fn signed_out_f8_signs_in_and_the_bill_stays() {
    let mut t = till();
    for c in "sugar 1".chars() {
        press(&mut t, Key::Char(c.to_string()));
    }
    press(&mut t, Key::Enter);
    open_page(&mut t);
    press(&mut t, Key::F(8));
    assert_eq!(t.screen, Screen::SyncCentre, "nothing to sign in to while the line is good");
    t.set_net(NetView { phase: Phase::SignedOut, ..linked() });
    press(&mut t, Key::F(8));
    assert_eq!((t.screen, t.si_confirm, t.cashier.is_none()), (Screen::ShopSignIn, false, true));
    t.set_net(linked());
    assert_eq!(t.screen, Screen::SignIn);
    press(&mut t, Key::Esc);
    sign_in(&mut t);
    assert_eq!((t.screen, t.bill.lines.len()), (Screen::Billing, 1));
}

#[test]
fn the_backups_opened_from_here_come_back_here() {
    let mut t = till();
    t.set_backup(BackupView::default());
    open_page(&mut t);
    t.key(Key::Char("B".into()), Mods { ctrl: true, shift: true, ..Default::default() });
    assert_eq!(t.screen, Screen::Backups);
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::SyncCentre);
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::Billing);
}

#[test]
fn how_the_line_is() {
    let line = |f: fn(&mut NetView)| {
        let mut v = linked();
        f(&mut v);
        v.line()
    };
    assert_eq!(line(|_| ()), Line::Good);
    assert_eq!(line(|v| v.online = false), Line::NoContact);
    assert_eq!(line(|v| v.error = "HTTP 503".into()), Line::Busy);
    assert_eq!(line(|v| (v.error, v.stopped) = ("x".into(), "x".into())), Line::Stopped);
    assert_eq!(line(|v| (v.phase, v.online) = (Phase::SignedOut, false)), Line::SignedOut);
    // another shop's owner signed in: the right one has to
    assert_eq!(line(|v| (v.phase, v.online) = (Phase::LinkRefused, false)), Line::SignedOut);
    assert_eq!(line(|v| (v.phase, v.online) = (Phase::Starting, false)), Line::Good);
    assert_eq!(line(|v| v.phase = Phase::Failed), Line::Stopped);
}
