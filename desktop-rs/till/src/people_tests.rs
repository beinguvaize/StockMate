use super::*;
use crate::app::setup::tests::hand;
use crate::clock::FixedClock;
use crate::money::{GST, INR};
use crate::store::{MemoryStore, SqlStore};
use crate::sync::Phase;
use bookledger_store::staff::{self, Person};

const MEERA: &str = "482913";
const ANIL: &str = "4071";

fn person(id: &str, name: &str, role: &str) -> Person {
    Person { user_id: id.into(), name: name.into(), roles: vec![role.into()], permissions: None, on: true }
}

fn shop() -> Vec<Person> {
    vec![person("u1", "Meera", "OWNER"), person("u2", "Anil", "SALES"), person("u3", "Joseph", "SALES"), person("u4", "Ravi", "INVENTORY")]
}

fn clock() -> Rc<FixedClock> {
    Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 9, 2, 330)))
}

/// A till that is linked to a shop with four people. `pins`: Meera and Anil have one.
fn store(pins: bool) -> SqlStore {
    let mut s = MemoryStore::sample();
    let at = clock().now();
    s.set_setting("link_tenant", "t1").unwrap();
    staff::take_list(&mut s, &shop(), at).unwrap();
    if pins {
        let id = |s: &SqlStore, n: &str| s.people().iter().find(|p| p.name == n).unwrap().id;
        let (meera, anil) = (id(&s, "Meera"), id(&s, "Anil"));
        s.set_pin(meera, MEERA, By::SignedIn(&OnlineSignIn::just_now("u1")), at).unwrap();
        s.set_pin(anil, ANIL, By::Owner { id: meera, pin: MEERA }, at).unwrap();
    }
    s
}

fn till(s: SqlStore) -> Till {
    Till::new(Box::new(s), clock(), INR, GST)
}

fn press(t: &mut Till, k: Key) {
    t.key(k, Mods::default());
}

fn typ(t: &mut Till, s: &str) {
    for c in s.chars() {
        press(t, Key::Char(c.to_string()));
    }
}

fn ctrl(t: &mut Till, c: &str) {
    t.key(Key::Char(c.into()), Mods { ctrl: true, ..Default::default() });
}

/// Anil is at the till, the shift is open.
fn billing() -> Till {
    let mut t = till(store(true));
    assert_eq!(names(&t), ["Anil", "Meera"], "only those with a PIN");
    typ(&mut t, "1");
    typ(&mut t, ANIL);
    press(&mut t, Key::Enter);
    assert_eq!(t.screen, Screen::OpenShift, "{:?}", t.msg);
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::Billing);
    t
}

fn names(t: &Till) -> Vec<String> {
    t.cashiers.iter().map(|c| c.name.clone()).collect()
}

fn at_till(t: &Till) -> &str {
    t.cashier.as_ref().map_or("nobody", |c| &c.name)
}

fn linked() -> NetView {
    NetView { phase: Phase::Linked, online: true, ready: true, linked: true, people: 1, ..Default::default() }
}

#[test]
fn wrong_pins_say_how_many_are_left_and_then_wait() {
    let mut t = till(store(true));
    typ(&mut t, "1");
    typ(&mut t, "9999");
    assert_eq!(t.msg.0, Msg::None, "a fifth digit may come: nothing is tried by itself");
    press(&mut t, Key::Enter);
    assert_eq!(t.msg, (Msg::NotTheirPin, "4".into()), "no sample PIN opens a real shop's till");
    for left in ["3", "2", "1"] {
        typ(&mut t, "8888");
        press(&mut t, Key::Enter);
        assert_eq!(t.msg, (Msg::NotTheirPin, left.into()));
    }
    typ(&mut t, "8888");
    press(&mut t, Key::Enter);
    let wait = t.staff.wait.to_string();
    assert_eq!(t.msg, (Msg::PinWaits, wait.clone()));
    typ(&mut t, ANIL);
    press(&mut t, Key::Enter);
    assert_eq!((t.msg.clone(), t.screen), ((Msg::PinWaits, wait), Screen::SignIn), "the right one waits too");
    // the others go on
    press(&mut t, Key::Down);
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert_eq!((at_till(&t), t.screen), ("Meera", Screen::OpenShift));
}

#[test]
fn somebody_else_takes_over_and_the_open_bill_stays() {
    let mut t = billing();
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    assert_eq!(t.bill.lines.len(), 1);
    ctrl(&mut t, "l");
    assert_eq!((t.dialog, t.pin_name().as_str()), (Dialog::SwitchPerson, "Meera"), "the other one is chosen");
    typ(&mut t, ANIL);
    press(&mut t, Key::Enter);
    assert_eq!((at_till(&t), t.msg.clone()), ("Anil", (Msg::NotTheirPin, "4".into())));
    press(&mut t, Key::Esc);
    assert_eq!((t.dialog, at_till(&t)), (Dialog::None, "Anil"));
    ctrl(&mut t, "l");
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, at_till(&t), t.bill.lines.len()), (Dialog::None, "Meera", 1));
    // the bill is hers, in the shift that Anil opened
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    let bill = t.store.shift_bills()[0].id.clone();
    assert_eq!(t.store.bill_receipt(&bill).unwrap().cashier, "Meera");

    // not in the middle of a payment
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(10));
    ctrl(&mut t, "l");
    assert_eq!(t.dialog, Dialog::Pay);
    press(&mut t, Key::Esc);

    // locked: only the PIN is asked again
    ctrl(&mut t, "u");
    press(&mut t, Key::Down);
    press(&mut t, Key::Enter);
    assert_eq!((t.screen, at_till(&t), t.pin_name().as_str()), (Screen::SignIn, "nobody", "Meera"));
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert_eq!((t.screen, at_till(&t), t.bill.lines.len()), (Screen::Billing, "Meera", 1));
}

/// Wrong ones count for the person who asks. Another one goes on, and an owner can do it themselves.
#[test]
fn approvals_with_wrong_pins_stop_only_the_one_who_asks() {
    let mut t = billing();
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(9));
    press(&mut t, Key::Delete);
    assert_eq!(t.dialog, Dialog::Void);
    let try_one = |t: &mut Till, pin: &str| {
        typ(t, pin);
        press(t, Key::Tab);
        t.v_reason = "wrong item".into();
        press(t, Key::Enter);
        t.msg.clone()
    };
    assert_eq!(try_one(&mut t, ANIL), (Msg::NotApprover, "4".into()), "his own is none");
    for left in ["3", "2", "1"] {
        assert_eq!(try_one(&mut t, "771133"), (Msg::NotApprover, left.into()));
    }
    let wait = t.staff.wait.to_string();
    assert_eq!(try_one(&mut t, "771133"), (Msg::ApprovalsWait, wait.clone()));
    assert_eq!(try_one(&mut t, MEERA), (Msg::ApprovalsWait, wait));
    press(&mut t, Key::Esc);
    press(&mut t, Key::Esc);
    ctrl(&mut t, "l");
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert_eq!(at_till(&t), "Meera");
    press(&mut t, Key::F(9));
    press(&mut t, Key::Delete);
    try_one(&mut t, MEERA);
    assert!(matches!(t.toast, Some(Toast::Msg(Msg::Voided, _))), "{:?} {:?}", t.toast, t.msg);
}

#[test]
fn the_first_pins_after_the_till_is_linked() {
    let mut t = till(store(false));
    assert!(t.cashiers.is_empty());
    // nobody can sign in, and no key breaks anything
    for k in [Key::Enter, Key::Down, Key::Char("1".into()), Key::Enter, Key::F(8)] {
        press(&mut t, k);
    }
    assert_eq!((t.screen, at_till(&t)), (Screen::SignIn, "nobody"));
    // the owner has just linked the till with their password: the list of PINs comes by itself
    t.screen = Screen::ShopSignIn;
    t.set_net(NetView { signed_in: Some(OnlineSignIn::just_now("u1")), ..linked() });
    assert_eq!(t.screen, Screen::People);
    assert_eq!(t.staff.rows.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["Anil", "Joseph", "Meera"]);
    assert_eq!(t.staff.others, 1, "Ravi may not make sales");

    // Anil's: two that differ, then an easy one, then good
    press(&mut t, Key::Enter);
    typ(&mut t, "4071");
    press(&mut t, Key::Enter);
    typ(&mut t, "4072");
    press(&mut t, Key::Enter);
    assert_eq!(t.msg.0, Msg::PinsDiffer);
    let f = t.staff.form.as_ref().unwrap();
    assert_eq!((f.new.as_str(), f.again.as_str(), f.field), ("4071", "", 2), "only the second one again");
    press(&mut t, Key::Esc);
    let set = |t: &mut Till, pin: &str| {
        press(t, Key::Enter);
        typ(t, pin);
        press(t, Key::Enter);
        typ(t, pin);
        press(t, Key::Enter);
        t.msg.0
    };
    assert_eq!(set(&mut t, "1234"), Msg::PinTooEasy);
    press(&mut t, Key::Esc);
    assert_eq!(set(&mut t, ANIL), Msg::None);
    // the next one without a PIN is chosen
    assert_eq!(t.staff.rows[t.staff.cur].name, "Joseph");
    press(&mut t, Key::Down);
    assert_eq!(set(&mut t, "7315"), Msg::PinDigits, "an owner's has six");
    press(&mut t, Key::Esc);
    assert_eq!(set(&mut t, MEERA), Msg::None);
    press(&mut t, Key::Esc);
    assert_eq!((t.screen, names(&t)), (Screen::SignIn, vec!["Anil".to_string(), "Meera".into()]));
    // the same sign-in opens it only once
    t.set_net(NetView { people: 2, signed_in: t.net.as_ref().unwrap().signed_in.clone(), ..linked() });
    assert_eq!(t.screen, Screen::SignIn);
}

/// F8 on the sign-in screen: a password, for a PIN that was forgotten.
#[test]
fn an_online_sign_in_is_good_for_that_person_only() {
    let mut t = till(store(true));
    t.set_net(linked());
    press(&mut t, Key::F(8));
    assert!(t.si_confirm && t.screen == Screen::ShopSignIn);
    press(&mut t, Key::Esc);
    assert!(!t.si_confirm && t.screen == Screen::SignIn);
    press(&mut t, Key::F(8));
    // a word from the network that has nothing to do with it does not close the screen
    t.set_net(NetView { people: 2, ..linked() });
    assert_eq!(t.screen, Screen::ShopSignIn);
    typ(&mut t, "a@b.c");
    press(&mut t, Key::Enter);
    typ(&mut t, "pw");
    press(&mut t, Key::Enter);
    assert_eq!(t.si_submit.take(), Some(("a@b.c".into(), "pw".into())));
    // somebody of another shop
    t.set_net(NetView { signed_in: Some(OnlineSignIn::just_now("x9")), ..linked() });
    assert_eq!((t.screen, t.msg.0), (Screen::ShopSignIn, Msg::NotOfThisShop));
    // Ravi, who may not make sales
    t.set_net(NetView { signed_in: Some(OnlineSignIn::just_now("u4")), ..linked() });
    assert_eq!((t.screen, t.msg.0), (Screen::ShopSignIn, Msg::NotOnThisPc));
    // Anil: his own and nobody else's
    t.set_net(NetView { signed_in: Some(OnlineSignIn::just_now("u2")), ..linked() });
    assert_eq!(t.screen, Screen::People);
    assert_eq!(t.staff.rows.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["Anil"]);
    press(&mut t, Key::Enter);
    typ(&mut t, "5820");
    press(&mut t, Key::Enter);
    typ(&mut t, "5820");
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    typ(&mut t, "1");
    typ(&mut t, "5820");
    press(&mut t, Key::Enter);
    assert_eq!(at_till(&t), "Anil");
}

#[test]
fn an_owner_looks_after_the_pins_from_the_menu() {
    let mut t = billing();
    assert!(!t.menu().contains(&MenuItem::People), "not for Anil");
    ctrl(&mut t, "l");
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    ctrl(&mut t, "u");
    for _ in 0..3 {
        press(&mut t, Key::Down);
    }
    press(&mut t, Key::Enter);
    assert!(t.screen == Screen::People && t.staff.ask.is_some());
    // a click does not get past the question
    t.pick("person-set", 0);
    t.pick("person-del", 0);
    assert!(t.staff.form.is_none() && !t.staff.sure);
    typ(&mut t, ANIL);
    press(&mut t, Key::Enter);
    assert_eq!(t.msg.0, Msg::NotTheirPin);
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert!(t.staff.ask.is_none());

    // her own PIN changes, and the list stays open with the new one
    let row = t.staff.rows.iter().position(|p| p.name == "Meera").unwrap();
    t.pick("person-set", row);
    for _ in 0..2 {
        typ(&mut t, "930518");
        press(&mut t, Key::Enter);
    }
    assert!(matches!(t.toast, Some(Toast::Msg(Msg::PinSaved, _))), "{:?}", t.msg);
    // Anil's goes, after a second Del; any other key between takes the first one back
    let anil = t.staff.rows.iter().position(|p| p.name == "Anil").unwrap();
    t.pick("person", anil);
    press(&mut t, Key::Delete);
    press(&mut t, Key::Up);
    press(&mut t, Key::Delete);
    assert_eq!(names(&t).len(), 2);
    press(&mut t, Key::Delete);
    assert_eq!(names(&t), ["Meera"], "{:?}", t.msg);
    // the last owner's does not go
    t.pick("person", row);
    press(&mut t, Key::Delete);
    press(&mut t, Key::Delete);
    assert_eq!(t.msg.0, Msg::LastOwner);
    press(&mut t, Key::Esc);
    assert_eq!((t.screen, at_till(&t)), (Screen::Billing, "Meera"));

    // and once more it asks
    ctrl(&mut t, "u");
    t.pick("menu", 3);
    assert!(t.staff.ask.is_some());
}

#[test]
fn my_own_pin() {
    let mut t = billing();
    ctrl(&mut t, "u");
    t.pick("menu", 2);
    assert_eq!(t.dialog, Dialog::ChangePin);
    let change = |t: &mut Till, old: &str, new: &str, again: &str| {
        for (i, p) in [old, new, again].into_iter().enumerate() {
            if t.staff.form.as_ref().is_some_and(|f| f.field == i) {
                typ(t, p);
                press(t, Key::Enter);
            }
        }
        t.msg.clone()
    };
    assert_eq!(change(&mut t, "1111", "5820", "5820"), (Msg::NotTheirPin, "4".into()));
    assert_eq!(t.staff.form.as_ref().unwrap().field, 0, "all three again");
    assert_eq!(change(&mut t, ANIL, "1212", "1212").0, Msg::PinTooEasy);
    assert_eq!(t.staff.form.as_ref().unwrap().field, 1, "the old one was right");
    change(&mut t, "", "5820", "5820");
    assert_eq!((t.dialog, t.msg.0), (Dialog::None, Msg::None));
    let now = t.clock.now();
    let id = t.cashier.as_ref().unwrap().id;
    assert!(t.store.check_person(id, "5820", now).is_ok());
}

/// The shop switches somebody off while they are at the till.
#[test]
fn who_is_switched_off_leaves_after_the_bill() {
    let dir = std::env::temp_dir().join(format!("till-people-off-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let open = || crate::secure::open_till_store(&dir, &crate::secure::KeySource::TestFile(dir.join("test.key")), 0).unwrap();
    let (mut other, at) = (open(), clock().now());
    other.set_setting("link_tenant", "t1").unwrap();
    staff::take_list(&mut other, &shop(), at).unwrap();
    for (user, pin) in [("u1", MEERA), ("u2", ANIL)] {
        let id = other.people().iter().find(|p| p.user_id == user).unwrap().id;
        other.set_pin(id, pin, By::SignedIn(&OnlineSignIn::just_now(user)), at).unwrap();
    }
    let mut t = till(open());
    typ(&mut t, "1");
    typ(&mut t, ANIL);
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    t.set_net(linked());
    ctrl(&mut t, "u");
    // from the network thread, on its own connection
    let mut list = shop();
    list[1].on = false;
    staff::take_list(&mut other, &list, at).unwrap();
    t.set_net(NetView { people: 2, ..linked() });
    assert_eq!((t.screen, at_till(&t)), (Screen::Billing, "Anil"), "not while something is open");
    press(&mut t, Key::Esc);
    assert_eq!((t.screen, at_till(&t), names(&t)), (Screen::SignIn, "nobody", vec!["Meera".to_string()]));
    drop((t, other));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn many_people_come_in_pages() {
    let mut s = store(true);
    let at = clock().now();
    let mut list = shop();
    list.extend((0..9).map(|i| person(&format!("p{i}"), &format!("Person {i}"), "SALES")));
    staff::take_list(&mut s, &list, at).unwrap();
    for p in s.people().iter().filter(|p| p.name.starts_with("Person")) {
        s.set_pin(p.id, "5820", By::SignedIn(&OnlineSignIn::just_now(&p.user_id)), at).unwrap();
    }
    let mut t = till(s);
    assert_eq!((t.cashiers.len(), t.columns()), (11, 2));
    for _ in 0..4 {
        press(&mut t, Key::Down);
    }
    assert_eq!(t.cashier_sel, 8);
    // the numbers are those of the page on the screen: 7 to 11 are 1 to 5
    typ(&mut t, "6");
    assert!(!t.pin_step);
    typ(&mut t, "5");
    assert_eq!((t.cashier_sel, t.pin_step), (10, true));
}

/// Not linked: as it always was.
#[test]
fn the_sample_shop_keeps_its_cashiers() {
    let mut t = till(MemoryStore::sample());
    typ(&mut t, "1");
    typ(&mut t, "1111");
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    assert_eq!(t.menu(), [MenuItem::Switch, MenuItem::Lock]);
    ctrl(&mut t, "l");
    typ(&mut t, "2222");
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, at_till(&t)), (Dialog::None, t.cashiers[1].name.clone().as_str()));
}

#[test]
fn another_backup_drive_needs_the_owners_pin() {
    let drives = |t: &mut Till, chosen: bool| {
        let d = crate::usb::Drive { root: "E:/".into(), name: "NEW".into(), free: None };
        t.set_backup(BackupView { chosen, drives: Some(vec![d]), ..Default::default() });
        t.key(Key::Char("B".into()), Mods { ctrl: true, shift: true, ..Default::default() });
        assert_eq!(t.screen, Screen::Backups);
        press(t, Key::F(3));
    };
    // the first one: a shop with no backup is worse off
    let mut t = billing();
    drives(&mut t, false);
    assert!(t.bk_pick && t.bk_pin.is_none());
    // Anil, a cashier
    let mut t = billing();
    drives(&mut t, true);
    assert_eq!((t.bk_pick, t.bk_pin.is_some(), t.msg.0), (false, false, Msg::OwnersDrive));
    press(&mut t, Key::F(10));
    assert!(!t.bk_ask.iter().any(|a| matches!(a, BackupAsk::Choose(_))));
    // nobody signed in
    let mut t = till(store(true));
    drives(&mut t, true);
    assert_eq!((t.bk_pick, t.msg.0), (false, Msg::OwnersDrive));
    // Meera, the owner
    let mut t = till(store(true));
    typ(&mut t, "2");
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    drives(&mut t, true);
    assert_eq!((t.bk_pick, t.bk_pin.clone()), (false, Some(String::new())));
    typ(&mut t, ANIL);
    press(&mut t, Key::Enter);
    assert_eq!((t.bk_pick, t.msg.clone()), (false, (Msg::NotTheirPin, "4".into())));
    assert_eq!(t.pin_name(), "Meera");
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert!(t.bk_pick && t.bk_pin.is_none());
    press(&mut t, Key::F(10));
    assert!(t.bk_ask.iter().any(|a| matches!(a, BackupAsk::Choose(_))));
    // left and come back: the PIN again
    t.bk_busy = false;
    press(&mut t, Key::Esc);
    press(&mut t, Key::Esc);
    drives(&mut t, true);
    assert_eq!((t.bk_pick, t.bk_pin.is_some()), (false, true));
}

/// Something is scanned while a PIN is asked for: no wrong try, or five of them lock a person out.
#[test]
fn a_scanned_barcode_is_no_wrong_pin() {
    let mut t = till(store(true));
    t.key_time = Some(Box::new(|| std::time::Duration::from_secs(9)));
    typ(&mut t, "2");
    for _ in 0..7 {
        typ(&mut t, "96385074");
        press(&mut t, Key::Enter);
        assert_eq!((t.msg.0, t.cashier.is_none(), t.pin.as_str()), (Msg::PinScanned, true, ""));
    }
    t.key_time = None;
    typ(&mut t, MEERA);
    press(&mut t, Key::Enter);
    assert!(t.cashier.is_some(), "{:?}", t.msg);
}

/// The till's time, in ms, for the tests of a scanner.
fn timed(t: &mut Till) -> Rc<std::cell::Cell<u64>> {
    let now = Rc::new(std::cell::Cell::new(10_000));
    let c = now.clone();
    t.key_time = Some(Box::new(move || Duration::from_millis(c.get())));
    now
}

/// The screen's timer runs until `ms` have gone by, and nothing is typed.
fn idle(t: &mut Till, now: &std::cell::Cell<u64>, ms: u64) {
    let end = now.get() + ms;
    while now.get() < end {
        now.set((now.get() + 300).min(end));
        t.alive();
    }
}

fn scan(t: &mut Till, now: &std::cell::Cell<u64>, code: &str, gap: u64) {
    idle(t, now, 900);
    for c in code.chars() {
        typ(t, &c.to_string());
        now.set(now.get() + gap);
    }
}

/// A void whose bill is this PC's own, at the PIN box. The tries that are left are read with a wrong PIN.
fn at_a_void() -> Till {
    let mut t = billing();
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(9));
    press(&mut t, Key::Delete);
    assert_eq!(t.dialog, Dialog::Void);
    t
}

/// Scanned into the PIN box, then Tab, a click or Enter, then a reason with a number in it.
#[test]
fn a_scan_into_the_voids_pin_box_is_seen_when_the_box_is_left() {
    let mut t = at_a_void();
    let now = timed(&mut t);
    for _ in 0..6 {
        for (code, leave) in [("96385074", 0), ("40718", 1), ("8901234567894", 2)] {
            scan(&mut t, &now, code, 8);
            match leave {
                0 => press(&mut t, Key::Tab),
                1 => t.pick("void-field", 1),
                _ => press(&mut t, Key::Enter),
            }
            assert_eq!((t.msg.0, t.v_field, t.v_pin.as_str()), (Msg::PinScanned, 0, ""), "{code}");
            idle(&mut t, &now, 900);
        }
    }
    // no try was counted: the first wrong one leaves four
    let reason = |t: &mut Till, now: &std::cell::Cell<u64>| {
        press(t, Key::Tab);
        assert_eq!(t.v_field, 1);
        hand(t, now, "bill 12");
        press(t, Key::Enter);
    };
    hand(&mut t, &now, "771133");
    reason(&mut t, &now);
    assert_eq!(t.msg, (Msg::NotApprover, "4".into()));
    hand(&mut t, &now, MEERA);
    t.v_reason.clear();
    reason(&mut t, &now);
    assert!(t.store.recent_bills(1)[0].voided, "{:?}", t.msg);
}

/// "No sale" has the same two boxes.
#[test]
fn a_scan_into_the_pin_box_of_no_sale_too() {
    let mut t = billing();
    // the key asks for a printer first; nothing is sent to this one
    t.spool.set_settings(PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port: 9 }, ..PrintSettings::default() });
    let now = timed(&mut t);
    ctrl(&mut t, "d");
    assert_eq!(t.dialog, Dialog::NoSale);
    scan(&mut t, &now, "96385074", 8);
    press(&mut t, Key::Tab);
    assert_eq!((t.msg.0, t.ns_field, t.ns_pin.as_str()), (Msg::PinScanned, 0, ""));
    scan(&mut t, &now, "96385074", 8);
    t.pick("ns-field", 1);
    assert_eq!((t.msg.0, t.ns_field, t.ns_pin.as_str()), (Msg::PinScanned, 0, ""));
}

/// Short codes, slow scanners, codes that are longer than a PIN: none is a wrong try.
#[test]
fn short_codes_and_slow_scanners_are_no_wrong_pins() {
    let mut t = till(store(true));
    let now = timed(&mut t);
    typ(&mut t, "2");
    for _ in 0..3 {
        for (code, gap, said) in [
            ("40718", 2, Msg::PinScanned),
            ("40718", 15, Msg::PinScanned),
            ("123456", 45, Msg::PinScanned),
            ("96385074", 60, Msg::PinScanned),
            ("96385074", 75, Msg::PinScanned),
            ("8901234567894", 60, Msg::PinScanned),
            // as slow as this it is only too long
            ("8901234567894", 95, Msg::PinTooLong),
            ("890123456", 200, Msg::PinTooLong),
        ] {
            scan(&mut t, &now, code, gap);
            press(&mut t, Key::Enter);
            assert_eq!((t.msg.0, t.cashier.is_none(), t.pin.as_str()), (said, true, ""), "{code} {gap}");
        }
    }
    hand(&mut t, &now, "771133");
    press(&mut t, Key::Enter);
    assert_eq!(t.msg, (Msg::NotTheirPin, "4".into()), "the first try that counts");
    hand(&mut t, &now, MEERA);
    press(&mut t, Key::Enter);
    assert!(t.cashier.is_some(), "{:?}", t.msg);
}

/// The screen stood still while a PIN was typed: its digits come all at once.
#[test]
fn a_pin_that_a_busy_screen_gets_at_once_is_a_pin() {
    // how long the screen stood still, and whether its timer or the keys come first after that
    for (stood, timer_first) in [(420, true), (420, false), (900, true), (900, false), (5_000, true)] {
        let mut t = till(store(true));
        let now = timed(&mut t);
        typ(&mut t, "2");
        idle(&mut t, &now, 900);
        now.set(now.get() + stood);
        if timer_first {
            t.alive();
        }
        typ(&mut t, MEERA);
        press(&mut t, Key::Enter);
        assert!(t.cashier.is_some(), "{stood} {timer_first} {:?}", t.msg);
    }
    // the first two digits were there before it stood still
    let mut t = till(store(true));
    let now = timed(&mut t);
    typ(&mut t, "2");
    idle(&mut t, &now, 900);
    typ(&mut t, &MEERA[..2]);
    now.set(now.get() + 600);
    typ(&mut t, &MEERA[2..]);
    press(&mut t, Key::Enter);
    assert!(t.cashier.is_some(), "{:?}", t.msg);
    // it stood still before, not now: a scan
    let mut t = till(store(true));
    let now = timed(&mut t);
    typ(&mut t, "2");
    now.set(now.get() + 5_000);
    t.alive();
    scan(&mut t, &now, MEERA, 5);
    press(&mut t, Key::Enter);
    assert_eq!((t.msg.0, t.cashier.is_none()), (Msg::PinScanned, true));
}

/// Only the PIN box is judged: a reason may come as fast and as evenly as it likes.
#[test]
fn a_reason_is_never_taken_for_a_scan() {
    for (text, gap) in [("wrong item sold", 70), ("wrong item sold", 60), ("xxxxxxxxxx", 33), ("bill 8901234567894", 8), ("wrong item", 130)] {
        let mut t = at_a_void();
        let now = timed(&mut t);
        hand(&mut t, &now, MEERA);
        press(&mut t, Key::Tab);
        scan(&mut t, &now, text, gap);
        press(&mut t, Key::Enter);
        assert!(t.store.recent_bills(1)[0].voided, "{text} {gap}: {:?}", t.msg);

        let mut t = billing();
        t.spool.set_settings(PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port: 9 }, ..PrintSettings::default() });
        let now = timed(&mut t);
        ctrl(&mut t, "d");
        hand(&mut t, &now, MEERA);
        press(&mut t, Key::Tab);
        scan(&mut t, &now, text, gap);
        // back to the PIN and on again: the PIN is still the one that was typed
        t.pick("ns-field", 0);
        press(&mut t, Key::Tab);
        assert_eq!((t.ns_field, t.ns_pin.as_str()), (1, MEERA), "{text} {gap}: {:?}", t.msg);
        press(&mut t, Key::Enter);
        assert!(matches!(t.toast, Some(Toast::Msg(Msg::NoSaleDone, _))), "{text} {gap}: {:?}", t.msg);
    }
}

/// A product is scanned, and later a page with a PIN box opens: the scan has nothing to do with it.
#[test]
fn a_scan_from_before_the_page_is_forgotten() {
    let old = |t: &mut Till, now: &std::cell::Cell<u64>| {
        scan(t, now, "8901234567894", 8);
        press(t, Key::Enter);
        t.search_edited("");
        assert!(t.run.keys > 0, "the test scans");
        idle(t, now, 60_000);
        press(t, Key::Esc);
    };
    let mut t = billing();
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    let now = timed(&mut t);
    old(&mut t, &now);
    press(&mut t, Key::F(9));
    press(&mut t, Key::Delete);
    assert_eq!(t.dialog, Dialog::Void);
    press(&mut t, Key::Tab);
    assert_eq!((t.v_field, t.msg.0), (1, Msg::None));

    let mut t = billing();
    t.spool.set_settings(PrintSettings { target: Target::Tcp { host: "127.0.0.1".into(), port: 9 }, ..PrintSettings::default() });
    let now = timed(&mut t);
    old(&mut t, &now);
    ctrl(&mut t, "d");
    assert_eq!(t.dialog, Dialog::NoSale);
    press(&mut t, Key::Tab);
    assert_eq!((t.ns_field, t.msg.0), (1, Msg::None));

    // and a changed PIN
    press(&mut t, Key::Esc);
    old(&mut t, &now);
    t.staff.form = Some(PinForm::blank(Some(String::new())));
    t.dialog = Dialog::ChangePin;
    press(&mut t, Key::Tab);
    assert_eq!((t.staff.form.as_ref().unwrap().field, t.msg.0), (1, Msg::None));
}

/// "The PIN you have now", scanned, and then a click on the next box: seen as with Tab, no try.
#[test]
fn a_click_leaves_the_boxes_of_a_changed_pin_like_a_key() {
    let mut t = billing();
    let now = timed(&mut t);
    t.staff.form = Some(PinForm::blank(Some(String::new())));
    t.dialog = Dialog::ChangePin;
    let at = |t: &Till| (t.staff.form.as_ref().unwrap().field, t.staff.form.as_ref().unwrap().old.clone().unwrap(), t.msg.0);
    for _ in 0..6 {
        for (code, gap, said) in [("96385074", 8, Msg::PinScanned), ("40718", 8, Msg::PinScanned), ("8901234567894", 150, Msg::PinTooLong)] {
            scan(&mut t, &now, code, gap);
            t.pick("pin-field", 1);
            assert_eq!(at(&t), (0, String::new(), said), "{code}");
        }
    }
    // a click on the box one is in leaves nothing
    hand(&mut t, &now, &ANIL[..2]);
    t.pick("pin-field", 0);
    assert_eq!((at(&t).0, at(&t).1.len()), (0, 2));
    hand(&mut t, &now, &ANIL[2..]);
    t.pick("pin-field", 1);
    assert_eq!(at(&t).0, 1);
    for _ in 0..2 {
        hand(&mut t, &now, "582047");
        press(&mut t, Key::Enter);
    }
    assert!(matches!(t.toast, Some(Toast::Msg(Msg::PinSaved, _))), "no try was counted: {:?}", t.msg);
}

/// Delete held a moment too long does not answer its own question.
#[test]
fn a_held_delete_takes_no_pin_away() {
    use slint::platform::{Key as SK, WindowEvent};
    let d = crate::drive::start(Box::new(store(true)), clock());
    {
        let mut t = d.h.till.borrow_mut();
        typ(&mut t, "2");
        typ(&mut t, MEERA);
        press(&mut t, Key::Enter);
        press(&mut t, Key::Esc);
        ctrl(&mut t, "u");
        t.pick("menu", 3);
        typ(&mut t, MEERA);
        press(&mut t, Key::Enter);
        assert!(t.screen == Screen::People && t.staff.ask.is_none(), "{:?}", t.msg);
        let anil = t.staff.rows.iter().position(|p| p.name == "Anil").unwrap();
        t.pick("person", anil);
    }
    d.h.after();
    d.ev(SK::Delete.into(), true);
    for _ in 0..5 {
        d.win.dispatch_event(WindowEvent::KeyPressRepeated { text: SK::Delete.into() });
    }
    d.ev(SK::Delete.into(), false);
    assert_eq!((names(&d.h.till.borrow()).len(), d.h.till.borrow().staff.sure), (2, true));
    d.key(SK::Delete);
    assert_eq!(names(&d.h.till.borrow()), ["Meera"]);
}

/// The list was open too long: Delete there only closes it, and its repeats do not empty the bill behind it.
#[test]
fn a_held_delete_on_a_list_that_closes_leaves_the_bill_alone() {
    use slint::platform::Key as SK;
    let d = crate::drive::start(Box::new(store(true)), clock());
    {
        let mut t = d.h.till.borrow_mut();
        typ(&mut t, "2");
        typ(&mut t, MEERA);
        press(&mut t, Key::Enter);
        press(&mut t, Key::Esc);
    }
    d.h.after();
    d.add("sugar 1");
    d.add("tea");
    let had = d.h.till.borrow().bill.lines.len();
    assert!(had > 1);
    {
        let mut t = d.h.till.borrow_mut();
        ctrl(&mut t, "u");
        t.pick("menu", 3);
        typ(&mut t, MEERA);
        press(&mut t, Key::Enter);
        assert!(t.screen == Screen::People && t.staff.ask.is_none(), "{:?}", t.msg);
        t.staff.opened = None;
    }
    d.h.after();
    super::super::held_tests::hold(&d, SK::Delete);
    let t = d.h.till.borrow();
    assert_eq!((t.screen, t.msg.0, t.bill.lines.len(), names(&t).len()), (Screen::Billing, Msg::None, had, 2));
}
