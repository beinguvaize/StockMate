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
    t.pick("sync-again", refused[0] as usize);
    assert_eq!(t.retry_one.take(), Some(refused[0]));
    // not on a list where nothing was refused
    press(&mut t, Key::F(2));
    press(&mut t, Key::F(10));
    press(&mut t, Key::F(4));
    press(&mut t, Key::F(10));
    assert_eq!(t.retry_one, None);
}

/// The chosen entry goes to the waiting ones while the page is open. F10 pressed twice then sent the
/// next one, which nobody had chosen.
#[test]
fn a_second_f10_never_sends_the_next_entry() {
    for (gone, n) in [(0, "the first"), (1, "the last")] {
        let mut t = till();
        open_page(&mut t);
        let seqs: Vec<i64> = t.centre().unwrap().rows.iter().map(|r| r.seq).collect();
        if gone == 1 {
            press(&mut t, Key::Down);
        }
        press(&mut t, Key::F(10));
        assert_eq!(t.retry_one.take(), Some(seqs[gone]), "{n}");
        let taken = |seq: i64| {
            let s = shop(true);
            let n = s.conn().execute("UPDATE outbox SET state = 'waiting', code = NULL WHERE seq = ?1", [seq]).unwrap();
            assert_eq!(n, 1);
            Box::new(s)
        };
        t.store = taken(seqs[gone]);
        press(&mut t, Key::F(10));
        t.pick("sync-again", seqs[gone] as usize);
        assert_eq!(t.retry_one, None, "{n}");
        press(&mut t, Key::Down);
        press(&mut t, Key::F(10));
        assert_eq!(t.retry_one.take(), Some(seqs[1 - gone]), "{n}: chosen by hand");
        // another one left: the chosen one stays chosen, wherever it is in the list now
        let mut t = till();
        open_page(&mut t);
        if gone == 0 {
            press(&mut t, Key::Down);
        }
        t.store = taken(seqs[gone]);
        press(&mut t, Key::F(10));
        assert_eq!(t.retry_one.take(), Some(seqs[1 - gone]), "{n} left");
    }
}

/// The box lies over the page: the page under it gets no key.
#[test]
fn the_about_box_has_the_keys_first() {
    let mut t = till();
    open_page(&mut t);
    t.key(Key::Char("A".into()), Mods { ctrl: true, shift: true, ..Default::default() });
    assert_eq!((t.screen, t.dialog), (Screen::SyncCentre, Dialog::About));
    for k in [Key::F(10), Key::F(2), Key::Down] {
        press(&mut t, k);
    }
    assert_eq!((t.retry_one, t.sy_tab), (None, SendTab::Refused));
    press(&mut t, Key::Esc);
    assert_eq!((t.screen, t.dialog), (Screen::SyncCentre, Dialog::None));
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::Billing);
}

/// Ctrl Shift R sends all of them, by the same rule as F10 sends one.
#[test]
fn all_are_sent_again_only_when_somebody_is_signed_in() {
    let all = |t: &mut Till| {
        t.toast = None;
        t.key(Key::Char("R".into()), Mods { ctrl: true, shift: true, ..Default::default() });
        (std::mem::take(&mut t.retry_refused), t.toast.is_some())
    };
    let mut t = till();
    assert_eq!(all(&mut t), (true, true));
    open_page(&mut t);
    assert_eq!(all(&mut t), (true, true));
    press(&mut t, Key::Esc);
    for d in [Dialog::Pay, Dialog::Return, Dialog::About] {
        t.dialog = d;
        assert_eq!(all(&mut t), (false, false), "{d:?}");
    }
    t.dialog = Dialog::None;
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    t.start_qty_edit(0);
    assert!(t.qty_edit.is_some());
    assert_eq!(all(&mut t), (false, false), "a quantity is being typed");
    t.qty_edit = None;
    t.lock();
    assert_eq!((t.screen, all(&mut t)), (Screen::SignIn, (false, false)));
}

/// The server has ended this PC's sign-in: nothing can go, so nothing says that it goes.
#[test]
fn nothing_is_sent_again_while_the_server_has_signed_this_pc_out() {
    let mut t = till();
    open_page(&mut t);
    for (phase, goes) in [(Phase::SignedOut, false), (Phase::LinkRefused, false), (Phase::Linked, true)] {
        t.set_net(NetView { phase, ..linked() });
        t.toast = None;
        press(&mut t, Key::F(10));
        assert_eq!((t.retry_one.take().is_some(), t.toast.is_some()), (goes, goes), "F10 {phase:?}");
        t.pick("sync-again", t.sy_seq.unwrap() as usize);
        assert_eq!(t.retry_one.take().is_some(), goes, "a click {phase:?}");
        t.toast = None;
        t.key(Key::Char("R".into()), Mods { ctrl: true, shift: true, ..Default::default() });
        assert_eq!((std::mem::take(&mut t.retry_refused), t.toast.is_some()), (goes, goes), "Ctrl Shift R {phase:?}");
    }
}

#[test]
fn the_next_try_follows_the_clock_of_the_pc() {
    let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330)));
    let mut t = Till::new(Box::new(shop(true)), clock.clone(), INR, GST);
    t.net = Some(linked());
    assert_eq!(t.next_try_unix(), None);
    let now = std::time::Instant::now();
    t.net = Some(NetView { next_try: Some(now + std::time::Duration::from_secs(600)), ..linked() });
    for at in [Stamp::civil(2026, 12, 24, 10, 52, 330), Stamp::civil(2026, 12, 25, 3, 0, 330), Stamp::civil(2026, 12, 24, 8, 0, 330)] {
        clock.set(at);
        let left = t.next_try_unix().unwrap() - at.unix;
        assert!((590..=600).contains(&left), "{left}");
    }
    // it is due: now, never a time that is past
    t.net = Some(NetView { next_try: Some(now), ..linked() });
    assert_eq!(t.next_try_unix(), Some(t.clock.now().unix));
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
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    assert_eq!(t.bill.lines.len(), 1);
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
