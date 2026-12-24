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
