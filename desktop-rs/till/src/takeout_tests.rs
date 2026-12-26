use super::*;
use crate::clock::FixedClock;
use crate::money::{GST, INR};
use crate::store::{MemoryStore, SqlStore};

fn till(step: &str) -> Till {
    let clock = Rc::new(FixedClock::at(crate::clock::Stamp::civil(2026, 12, 24, 9, 2, 330)));
    let mut s: SqlStore = MemoryStore::sample();
    s.save_local_setting("setup_step", step).unwrap();
    let mut t = Till::new(Box::new(s), clock, INR, GST);
    t.net = Some(NetView::default());
    t.resume_setup();
    t.set_net(net(TakeOut::None));
    t
}

fn net(take_out: TakeOut) -> NetView {
    NetView { phase: Phase::Linked, online: true, ready: true, linked: true, people: 1, pulls: 1, take_out, ..Default::default() }
}

fn press(t: &mut Till, k: Key) {
    t.key(k, Mods::default());
}

fn typ(t: &mut Till, s: &str) {
    s.chars().for_each(|c| press(t, Key::Char(c.to_string())));
}

fn at(t: &Till) -> (Screen, Page) {
    (t.screen, t.take_out_page())
}

const KEYS: [Key; 9] = [Key::Esc, Key::Enter, Key::F(1), Key::F(3), Key::F(4), Key::F(8), Key::F(9), Key::F(10), Key::Tab];

#[test]
fn only_from_the_two_pages_and_back() {
    for step in ["data", "ready"] {
        let mut t = till(step);
        assert_eq!(t.screen, Screen::Setup);
        press(&mut t, Key::F(9));
        assert_eq!(at(&t), (Screen::TakeOut, Page::Ask), "{step}");
        // what the network thread says meanwhile does not take the page away
        t.set_net(net(TakeOut::None));
        assert_eq!(at(&t), (Screen::TakeOut, Page::Ask), "{step}");
        typ(&mut t, "a@b.c");
        press(&mut t, Key::Esc);
        assert_eq!((t.screen, t.si_email.as_str(), t.taking_out), (Screen::Setup, "", false), "{step}");
    }
    for step in ["printer", "done"] {
        let mut t = till(step);
        press(&mut t, Key::F(9));
        assert_ne!(t.screen, Screen::TakeOut, "{step}");
    }
}

#[test]
fn from_the_password_on_nothing_else_works_until_the_servers_word() {
    let mut t = till("ready");
    press(&mut t, Key::F(9));
    typ(&mut t, "a@b.c");
    press(&mut t, Key::Enter);
    press(&mut t, Key::Enter);
    assert!(t.to_submit.is_none(), "no password yet");
    typ(&mut t, "pw");
    press(&mut t, Key::Enter);
    assert_eq!(t.to_submit.take(), Some(("a@b.c".into(), "pw".into())));
    assert!(t.si_password.is_empty() && t.si_submit.is_none());
    for going in [TakeOut::Asking, TakeOut::Waiting("no answer".into()), TakeOut::None] {
        t.set_net(net(going.clone()));
        for k in KEYS {
            press(&mut t, k);
            assert_eq!((t.screen, t.taking_out, t.quit), (Screen::TakeOut, true, false), "{going:?}");
        }
        for c in ["b", "p", "r"] {
            t.key(Key::Char(c.into()), Mods { ctrl: true, shift: true, ..Default::default() });
            assert_eq!((t.screen, t.dialog), (Screen::TakeOut, Dialog::None), "{going:?} {c}");
        }
    }
    t.set_net(net(TakeOut::No(NotOut::HasEntries)));
    assert_eq!((at(&t), t.take_out_why().0), ((Screen::TakeOut, Page::Ask), 4));
    press(&mut t, Key::Esc);
    assert_eq!((t.screen, t.setup), (Screen::Setup, Some(setup::Step::Ready)));
}

#[test]
fn out_ends_the_till() {
    let mut t = till("data");
    press(&mut t, Key::F(9));
    t.set_net(net(TakeOut::Asking));
    t.set_net(net(TakeOut::Out));
    assert_eq!(at(&t), (Screen::TakeOut, Page::Out));
    for k in KEYS.into_iter().filter(|k| *k != Key::F(10)) {
        press(&mut t, k);
        assert!(t.screen == Screen::TakeOut && !t.quit);
    }
    press(&mut t, Key::F(10));
    assert!(t.quit);
}

/// Started again in the middle: with the network part, with it but signed out, and without it.
#[test]
fn a_start_in_the_middle_stays_on_the_page() {
    let mut t = till("data");
    t.net = Some(NetView::default());
    t.resume_take_out();
    assert_eq!(at(&t), (Screen::TakeOut, Page::Waiting));
    let waiting = |phase| NetView { phase, ..net(TakeOut::Waiting("lost".into())) };
    t.set_net(waiting(Phase::SignedOut));
    assert_eq!(at(&t), (Screen::TakeOut, Page::SignIn));
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::TakeOut);
    typ(&mut t, "a@b.c");
    press(&mut t, Key::Enter);
    typ(&mut t, "pw");
    press(&mut t, Key::Enter);
    assert!(t.to_submit.is_some());
    t.set_net(NetView { phase: Phase::Failed, error: "no keys".into(), ..Default::default() });
    assert_eq!((at(&t), t.take_out_why()), ((Screen::TakeOut, Page::Dead), (0, "no keys".into())));
    // no server settings any more
    t.net = None;
    for k in KEYS {
        press(&mut t, k);
        assert_eq!(at(&t), (Screen::TakeOut, Page::Dead));
    }
}

/// A second look at the page does not show why it was not done the last time.
#[test]
fn an_old_no_is_not_shown_again() {
    let mut t = till("ready");
    press(&mut t, Key::F(9));
    typ(&mut t, "a@b.c");
    press(&mut t, Key::Enter);
    let send = |t: &mut Till| {
        typ(t, "pw");
        press(t, Key::Enter);
        assert!(t.to_submit.take().is_some());
        t.set_net(net(TakeOut::Asking));
        t.set_net(net(TakeOut::No(NotOut::NotOwner)));
        assert_eq!(t.take_out_why().0, 3);
    };
    send(&mut t);
    press(&mut t, Key::Esc);
    press(&mut t, Key::F(9));
    t.set_net(net(TakeOut::No(NotOut::NotOwner)));
    assert_eq!((at(&t), t.take_out_why().0), ((Screen::TakeOut, Page::Ask), 0));
    typ(&mut t, "a@b.c");
    press(&mut t, Key::Enter);
    send(&mut t);
}

/// On the billing page with one cash bill made.
fn after_a_bill() -> Till {
    let mut t = till("done");
    typ(&mut t, "11111");
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    assert_eq!((t.screen, t.store.recent_bills(9).len()), (Screen::Billing, 1));
    t
}

fn noticed(t: &mut Till) {
    t.store.save_local_setting(removal::TAKEN_OUT, "1").unwrap();
}

/// The page to pay out was open when it was noticed: no return, no drawer, the reason.
#[test]
fn a_return_that_is_open_is_not_paid_out() {
    let mut t = after_a_bill();
    press(&mut t, Key::F(9));
    press(&mut t, Key::Enter);
    t.r_ask = None; // no answer about returns on other tills: the wait for it is over
    typ(&mut t, "1");
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnConfirm);
    // a drawer that would open
    let fake = crate::fakeprinter::FakePrinter::start(crate::fakeprinter::Behaviour::Normal);
    t.spool.set_settings(PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port: fake.port() }, ..PrintSettings::default() });
    assert!(t.r_will_kick());
    let (kicks, waiting) = (t.spool.status().kicked, t.store.outbox_mark());
    noticed(&mut t);
    for _ in 0..2 {
        press(&mut t, Key::Enter);
        assert_eq!((t.dialog, t.msg.0), (Dialog::ReturnConfirm, Msg::TakenOut));
    }
    assert!(t.last_return.is_none() && !t.r_kicked);
    std::thread::sleep(std::time::Duration::from_millis(150));
    assert_eq!((t.spool.status().kicked, t.store.outbox_mark(), fake.jobs().len()), (kicks, waiting, 0));
    let b = t.store.recent_bills(1).remove(0);
    assert_eq!(t.store.returned_qty(&b.id).iter().sum::<i64>(), 0);
    // back in the shop, the same key pays it out and opens the drawer, once
    t.store.save_local_setting(removal::TAKEN_OUT, "").unwrap();
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::ReturnDone, "{:?}", t.msg);
    assert!(t.spool.wait_idle(20_000));
    assert_eq!((t.spool.status().kicked, fake.jobs().len()), (kicks + 1, 1));
}

/// The same for the page that cancels a bill, from an empty one and with everything typed.
#[test]
fn a_bill_is_not_cancelled_on_a_page_that_is_open() {
    let mut t = after_a_bill();
    press(&mut t, Key::F(9));
    press(&mut t, Key::Delete);
    assert_eq!(t.dialog, Dialog::Void);
    let waiting = t.store.outbox_mark();
    noticed(&mut t);
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Void, Msg::TakenOut));
    typ(&mut t, "9999");
    typ(&mut t, "wrong item");
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0), (Dialog::Void, Msg::TakenOut));
    assert!(!t.store.recent_bills(1)[0].voided);
    assert_eq!(t.store.outbox_mark(), waiting);
}

/// A new customer would only wait here too. What was typed stays.
#[test]
fn a_new_customer_is_not_saved_on_a_page_that_is_open() {
    let mut t = after_a_bill();
    press(&mut t, Key::F(3));
    t.key(Key::Char("n".into()), Mods { ctrl: true, ..Default::default() });
    typ(&mut t, "Rahim");
    let waiting = t.store.outbox_mark();
    noticed(&mut t);
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0, t.qa[0].as_str()), (Dialog::Customer, Msg::TakenOut, "Rahim"));
    assert_eq!(t.store.outbox_mark(), waiting);
}

/// The server has taken it out, and there is an open shift with a bill: said, no new bill, no return, no
/// cancelled bill, nothing deleted.
#[test]
fn out_with_a_shift_open_stops_new_bills_and_keeps_the_rest() {
    let mut t = till("done");
    for c in "11111".chars() {
        press(&mut t, Key::Char(c.to_string()));
    }
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::Billing);
    let bill = |t: &mut Till| {
        t.search_edited("sugar 1");
        press(t, Key::Enter);
        press(t, Key::F(10));
    };
    bill(&mut t);
    press(&mut t, Key::Enter);
    let made = t.store.recent_bills(9).len();
    assert_eq!(made, 1);
    // while the money for the next one is being taken
    bill(&mut t);
    assert_eq!(t.dialog, Dialog::Pay);
    t.store.save_local_setting(removal::TAKEN_OUT, "1").unwrap();
    press(&mut t, Key::Enter);
    let left = t.taken_out().unwrap();
    assert_eq!((t.msg.0, t.msg.1.as_str(), t.dialog), (Msg::TakenOut, left.to_string().as_str(), Dialog::Pay));
    assert!(left >= 2, "the shift and the bill: {left}");
    press(&mut t, Key::Esc);
    press(&mut t, Key::F(10));
    assert_eq!((t.dialog, t.offline_view().banner), (Dialog::None, Banner::TakenOut));
    t.b_rows = t.store.recent_bills(9);
    t.b_cur = 0;
    t.open_return();
    assert_eq!((t.dialog, t.msg.0), (Dialog::None, Msg::TakenOut));
    t.clear_msg();
    t.open_void();
    assert_eq!((t.dialog, t.msg.0), (Dialog::None, Msg::TakenOut));
    assert_eq!((t.store.recent_bills(9).len(), t.bill.lines.len()), (made, 1), "the bill on the screen stays too");
    // and no new shift
    let mut t = till("done");
    t.store.save_local_setting(removal::TAKEN_OUT, "1").unwrap();
    t.screen = Screen::OpenShift;
    press(&mut t, Key::Enter);
    assert!(t.screen == Screen::OpenShift && t.msg.0 == Msg::TakenOut && t.store.shift().is_none());
}
