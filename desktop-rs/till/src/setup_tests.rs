use super::*;
use crate::autobackup::Place;
use crate::clock::FixedClock;
use crate::money::{GST, INR};
use crate::store::{MemoryStore, SqlStore};
use crate::sync::Phase;
use bookledger_store::staff::{take_list, OnlineSignIn, Person};

fn clock() -> Rc<FixedClock> {
    Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 9, 2, 330)))
}

/// The shop's people are in the data; whether the till is linked is what the network thread says.
fn store() -> SqlStore {
    let someone = |id: &str, name: &str, role: &str| Person { user_id: id.into(), name: name.into(), roles: vec![role.into()], permissions: None, on: true };
    let mut s = MemoryStore::sample();
    s.set_setting("link_tenant", "t1").unwrap();
    take_list(&mut s, &[someone("u1", "Meera", "OWNER"), someone("u2", "Anil", "SALES"), someone("u4", "Ravi", "INVENTORY")], clock().now()).unwrap();
    s
}

fn no_place() -> BackupView {
    BackupView { at: 21 * 60 + 30, ..Default::default() }
}

fn open(s: Box<dyn TillStore>) -> Till {
    let mut t = Till::new(s, clock(), INR, GST);
    t.net = Some(NetView::default());
    t.set_backup(no_place());
    t.resume_setup();
    t
}

/// The till is closed (or the power goes) and started again.
fn again(t: Till) -> Till {
    open(t.store)
}

fn new_pc() -> NetView {
    NetView { phase: Phase::NeedSignIn, ready: true, ..Default::default() }
}

fn linked(pulls: u64) -> NetView {
    NetView { phase: Phase::Linked, online: true, ready: true, linked: true, people: pulls, pulls, ..Default::default() }
}

fn signed_in(who: &str) -> NetView {
    NetView { signed_in: Some(OnlineSignIn::just_now(who)), ..linked(1) }
}

fn press(t: &mut Till, k: Key) {
    t.key(k, Mods::default());
}

fn typ(t: &mut Till, s: &str) {
    for c in s.chars() {
        press(t, Key::Char(c.to_string()));
    }
}

fn set_pin(t: &mut Till, pin: &str) {
    for _ in 0..2 {
        if t.staff.form.is_none() {
            press(t, Key::Enter);
        }
        typ(t, pin);
        press(t, Key::Enter);
    }
}

fn at(t: &Till) -> (Option<Step>, Screen) {
    (t.setup, t.screen)
}

const KEYS: [Key; 7] = [Key::Esc, Key::Enter, Key::F(1), Key::F(3), Key::F(4), Key::F(8), Key::F(10)];

#[test]
fn from_a_clean_folder_to_the_first_bill_closed_at_every_step() {
    let mut t = open(Box::new(store()));
    assert_eq!(at(&t), (None, Screen::SignIn), "nothing before the network thread has looked");
    t.set_net(new_pc());
    assert_eq!(at(&t), (Some(Step::Link), Screen::ShopSignIn));
    for k in KEYS {
        press(&mut t, k);
        assert_eq!(at(&t), (Some(Step::Link), Screen::ShopSignIn), "not skipped");
    }
    let mut t = again(t);
    assert_eq!(at(&t), (Some(Step::Link), Screen::ShopSignIn));

    t.set_net(NetView { signed_in: Some(OnlineSignIn::just_now("u1")), ..linked(0) });
    assert_eq!(at(&t), (Some(Step::Data), Screen::Setup));
    for k in KEYS {
        press(&mut t, k);
        assert_eq!(at(&t), (Some(Step::Data), Screen::Setup), "not skipped");
    }
    press(&mut t, Key::F(5));
    assert!(t.read_now);
    let mut t = again(t);
    t.set_net(NetView { people: 1, ..linked(0) });
    assert_eq!(at(&t), (Some(Step::Data), Screen::Setup), "the people are here, the products are not");

    // it is here: whose shop it is stays on the screen until somebody goes on
    t.set_net(linked(1));
    for k in [Key::Enter, Key::Esc, Key::F(4)] {
        press(&mut t, k);
        assert_eq!(at(&t), (Some(Step::Data), Screen::Setup));
    }
    press(&mut t, Key::F(10));
    // the sign-in was in the run before: the password once more
    assert_eq!(at(&t), (Some(Step::Pins), Screen::ShopSignIn));
    assert!(t.si_confirm);
    press(&mut t, Key::Esc);
    assert_eq!(at(&t), (Some(Step::Pins), Screen::ShopSignIn));
    t.set_net(signed_in("u1"));
    assert_eq!(at(&t), (Some(Step::Pins), Screen::People));
    press(&mut t, Key::Esc);
    press(&mut t, Key::F(10));
    assert_eq!((at(&t), t.msg.0), ((Some(Step::Pins), Screen::People), Msg::OwnerPinFirst));
    set_pin(&mut t, "4071"); // Anil's
    press(&mut t, Key::F(10));
    assert_eq!((at(&t), t.msg.0), ((Some(Step::Pins), Screen::People), Msg::OwnerPinFirst), "his is not enough");
    // closed with one PIN set: the list again, not a till that is open to Anil
    let mut t = again(t);
    t.set_net(linked(1));
    assert_eq!(at(&t), (Some(Step::Pins), Screen::ShopSignIn));
    t.set_net(signed_in("u1"));
    set_pin(&mut t, "482913");
    press(&mut t, Key::F(10));
    assert_eq!(at(&t), (Some(Step::Printer), Screen::Setup), "{:?}", t.msg);

    let mut t = again(t);
    t.set_net(linked(1));
    assert_eq!(at(&t), (Some(Step::Printer), Screen::Setup));
    press(&mut t, Key::F(4));
    assert_eq!(at(&t), (Some(Step::Backup), Screen::Backups));
    let mut t = again(t);
    t.set_net(linked(1));
    // closed since the owner signed in, and an owner has a PIN now: only with it
    assert_eq!((at(&t), t.bk_pick, t.bk_pin.clone()), ((Some(Step::Backup), Screen::Backups), false, Some(String::new())));
    for k in [Key::F(3), Key::F(5), Key::F(10), Key::Esc] {
        press(&mut t, k);
        assert_eq!((t.bk_pick, t.bk_ask.len()), (false, 0));
    }
    typ(&mut t, "4071"); // Anil's
    press(&mut t, Key::Enter);
    assert_eq!((t.bk_pick, t.msg.0), (false, Msg::NotTheirPin));
    typ(&mut t, "482913");
    press(&mut t, Key::Enter);
    assert_eq!((at(&t), t.bk_pick), ((Some(Step::Backup), Screen::Backups), true));
    assert_eq!(std::mem::take(&mut t.bk_ask), [BackupAsk::Drives]);
    press(&mut t, Key::Esc);
    assert_eq!(at(&t), (Some(Step::Backup), Screen::Backups));
    press(&mut t, Key::F(4));
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup));

    let mut t = again(t);
    t.set_net(linked(1));
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup));
    press(&mut t, Key::Enter);
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup), "a scanner sends Enter");
    press(&mut t, Key::F(1));
    assert_eq!(at(&t), (None, Screen::SignIn));

    // the first bill
    typ(&mut t, "1");
    typ(&mut t, "4071");
    press(&mut t, Key::Enter);
    press(&mut t, Key::Esc);
    t.search_edited("sugar 1");
    press(&mut t, Key::Enter);
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    assert_eq!(t.store.shift_bills().len(), 1);

    // it never comes back
    let mut t = again(t);
    t.set_net(linked(1));
    assert_eq!(at(&t), (None, Screen::SignIn));
    t.set_net(NetView { phase: Phase::SignedOut, ready: true, linked: true, ..Default::default() });
    assert_eq!(at(&t), (None, Screen::SignIn));
}

/// The till is linked since before there was a setup.
#[test]
fn a_till_in_use_gets_no_setup() {
    let mut t = open(Box::new(store()));
    t.set_net(linked(1));
    t.set_net(NetView { phase: Phase::SignedOut, ready: true, linked: true, ..Default::default() });
    assert_eq!(at(&t), (None, Screen::SignIn));
    assert_eq!(t.store.local_setting(KEY), None);
}

/// The server ends the sign-in, or the list stays open too long, in the middle.
#[test]
fn the_password_is_asked_again_and_it_goes_on() {
    let mut t = open(Box::new(store()));
    t.set_net(new_pc());
    t.set_net(linked(0));
    t.set_net(NetView { phase: Phase::SignedOut, ready: true, linked: true, ..Default::default() });
    assert_eq!(at(&t), (Some(Step::Data), Screen::ShopSignIn));
    t.set_net(NetView { signed_in: Some(OnlineSignIn::just_now("u4")), ..linked(0) });
    assert_eq!(at(&t), (Some(Step::Data), Screen::Setup));
    // Ravi may not make sales and is no owner
    t.set_net(NetView { pulls: 1, signed_in: t.net.as_ref().unwrap().signed_in.clone(), ..linked(1) });
    press(&mut t, Key::F(10));
    assert_eq!((at(&t), t.msg.0), ((Some(Step::Pins), Screen::ShopSignIn), Msg::NotOnThisPc));
    // Anil sets his own; without an owner here that is enough to bill
    t.set_net(signed_in("u2"));
    assert_eq!(at(&t), (Some(Step::Pins), Screen::People));
    press(&mut t, Key::F(10));
    assert_eq!(t.msg.0, Msg::OnePinFirst);
    set_pin(&mut t, "4071");
    press(&mut t, Key::F(10));
    assert_eq!(at(&t), (Some(Step::Printer), Screen::Setup));
}

/// The till was closed on the page with the data; then somebody of another shop signs in.
#[test]
fn another_shops_sign_in_is_no_dead_end() {
    let refused = || NetView { phase: Phase::LinkRefused, ready: true, linked: true, online: true, link_error: "This PC belongs to another shop.".into(), ..Default::default() };
    let mut t = open(Box::new(store()));
    t.set_net(new_pc());
    t.set_net(linked(0));
    let mut t = again(t);
    t.set_net(NetView { phase: Phase::SigningIn, ..linked(0) });
    t.set_net(refused());
    assert_eq!(at(&t), (Some(Step::Data), Screen::ShopSignIn));
    // what is typed stays while the network thread goes on talking
    typ(&mut t, "asha@example.com");
    t.set_net(refused());
    assert_eq!((t.si_email.as_str(), t.si_confirm), ("asha@example.com", false));
    press(&mut t, Key::Enter);
    typ(&mut t, "secret");
    press(&mut t, Key::Enter);
    assert!(t.si_submit.is_some());
    t.set_net(linked(1));
    assert_eq!(at(&t), (Some(Step::Data), Screen::Setup));

    // a till that is in use: the strip says so, F8 works, and Esc goes back
    let mut t = open(Box::new(store()));
    t.set_net(linked(1));
    t.set_net(refused());
    assert_eq!(at(&t), (None, Screen::SignIn));
    assert_eq!(t.offline_view().banner, Banner::SignedOut);
    press(&mut t, Key::F(8));
    assert_eq!((t.screen, t.si_confirm), (Screen::ShopSignIn, false));
    t.set_net(refused());
    assert_eq!(t.screen, Screen::ShopSignIn);
    press(&mut t, Key::Esc);
    assert_eq!(t.screen, Screen::SignIn);
}

/// The network thread cannot start (its file, the credential store).
#[test]
fn never_linked_and_no_network_part_makes_no_bills() {
    let failed = || NetView { phase: Phase::Failed, error: "the credential store failed: no".into(), ..Default::default() };
    let mut never = MemoryStore::sample();
    never.save_local_setting("shop_name", "Sample").unwrap();
    // the first start, and the next one
    let mut t = open(Box::new(never));
    for _ in 0..2 {
        t.set_net(failed());
        assert_eq!(at(&t), (Some(Step::Link), Screen::ShopSignIn));
        assert!(t.toast.is_none(), "the page says it already");
        for k in KEYS {
            press(&mut t, k);
        }
        typ(&mut t, "1111");
        press(&mut t, Key::Enter);
        assert_eq!((at(&t), t.never_linked_and_dead()), ((Some(Step::Link), Screen::ShopSignIn), true));
        assert!(t.si_submit.is_none() && t.cashier.is_none() && t.store.shift().is_none());
        t = again(t);
    }
    // it starts again: as if nothing had been
    t.set_net(new_pc());
    assert_eq!((at(&t), t.never_linked_and_dead()), ((Some(Step::Link), Screen::ShopSignIn), false));

    // a till that is linked goes on billing
    let mut t = open(Box::new(store()));
    t.set_net(failed());
    assert_eq!((at(&t), t.never_linked_and_dead()), ((None, Screen::SignIn), false));
    assert!(t.toast.is_some());
}

/// A barcode is longer than a PIN, and the scanner sends Enter after it.
#[test]
fn a_scanned_barcode_is_no_pin() {
    let mut t = open(Box::new(store()));
    t.set_net(new_pc());
    t.set_net(signed_in("u1"));
    press(&mut t, Key::F(10));
    assert_eq!(at(&t), (Some(Step::Pins), Screen::People));
    press(&mut t, Key::Enter);
    for _ in 0..3 {
        typ(&mut t, "8901030865275");
        press(&mut t, Key::Enter);
        assert_eq!(t.msg.0, Msg::PinTooLong);
    }
    let f = t.staff.form.as_ref().unwrap();
    assert_eq!((f.new.as_str(), f.again.as_str(), t.cashiers.len()), ("", "", 0));
    // nine digits by hand; Backspace does not make eight of them either
    typ(&mut t, "123456789");
    press(&mut t, Key::Backspace);
    assert_eq!(t.staff.form.as_ref().unwrap().new, "");
    set_pin(&mut t, "40715826");
    assert_eq!(t.cashiers.len(), 1);
}

/// Closed after both PINs were set, before F10: it goes on with F10, nobody types a PIN again.
#[test]
fn all_pins_set_and_then_closed() {
    let mut t = open(Box::new(store()));
    t.set_net(new_pc());
    t.set_net(signed_in("u1"));
    press(&mut t, Key::F(10));
    set_pin(&mut t, "4071");
    set_pin(&mut t, "482913");
    let mut t = again(t);
    t.set_net(linked(1));
    t.set_net(signed_in("u1"));
    assert_eq!(at(&t), (Some(Step::Pins), Screen::People));
    press(&mut t, Key::F(10));
    assert_eq!(at(&t), (Some(Step::Printer), Screen::Setup));
    // the same run as the owner's sign-in: no PIN for the drive
    press(&mut t, Key::F(4));
    assert_eq!((at(&t), t.bk_pick, t.bk_pin.is_some()), ((Some(Step::Backup), Screen::Backups), true, false));
}

/// The printer has said something: the test receipt is out, or it is not.
fn printer_done(t: &mut Till) {
    let from = std::time::Instant::now();
    while t.spool.status().pending > 0 && from.elapsed().as_secs() < 60 {
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    t.poll_print();
}

/// Nobody listens at this address: the till knows that nothing was printed.
#[test]
fn a_printer_that_failed_is_not_kept() {
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let mut s = store();
    s.save_local_setting(KEY, "printer").unwrap();
    let mut t = open(Box::new(s));
    t.pform.kind = 2;
    (t.pform.host, t.pform.port) = ("127.0.0.1".into(), port.to_string());
    press(&mut t, Key::F(5));
    press(&mut t, Key::F(10));
    assert_eq!(at(&t), (Some(Step::Printer), Screen::Setup), "at once: nothing is known yet");
    printer_done(&mut t);
    assert!(t.printer_bad);
    for _ in 0..2 {
        press(&mut t, Key::F(10));
        assert_eq!((at(&t), t.msg.0), ((Some(Step::Printer), Screen::Setup), Msg::TestFirst));
    }
    assert!(!t.store.print_settings().is_set());
    press(&mut t, Key::F(4));
    assert!(!t.store.print_settings().is_set() && !t.printer_set());
}

#[test]
fn a_printer_is_kept_only_after_a_test_and_what_was_left_can_be_chosen_at_the_end() {
    let dir = std::env::temp_dir().join(format!("till-setup-print-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut s = store();
    s.save_local_setting(KEY, "printer").unwrap();
    let mut t = open(Box::new(s));
    t.pform.kind = 0;
    press(&mut t, Key::F(10));
    assert_eq!(t.msg.0, Msg::ChooseOrLater);
    press(&mut t, Key::F(4));
    press(&mut t, Key::F(4));
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup));

    press(&mut t, Key::F(6));
    assert_eq!(at(&t), (Some(Step::Printer), Screen::Setup));
    t.pform.kind = 3;
    t.pform.folder = dir.to_string_lossy().into_owned();
    press(&mut t, Key::F(10));
    assert_eq!((t.msg.0, t.printer_set()), (Msg::TestFirst, false));
    press(&mut t, Key::F(5));
    assert_eq!(t.msg.0, Msg::TestSent);
    printer_done(&mut t);
    press(&mut t, Key::F(6));
    assert_eq!(t.msg.0, Msg::DrawerTest);
    // another place than the one that was tried
    t.pform.folder.push('x');
    press(&mut t, Key::F(10));
    assert_eq!(t.msg.0, Msg::TestFirst);
    t.pform.folder.pop();
    // every choice on the screen can be reached, and none that is not there
    for k in [Key::Tab, Key::BackTab] {
        for _ in 0..12 {
            press(&mut t, k.clone());
            assert_ne!(t.pform.field, pf::MOTION);
        }
    }
    press(&mut t, Key::F(10));
    assert!(t.printer_set());
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup), "the backup was asked already");

    press(&mut t, Key::F(3));
    assert_eq!(at(&t), (Some(Step::Backup), Screen::Backups));
    let plan = Plan { at: 21 * 60 + 30, places: vec![Place::Usb("0f".repeat(16))] };
    // left while the drive is made ready: it is not kept afterwards
    t.bk_busy = true;
    press(&mut t, Key::F(4));
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup));
    assert_eq!(t.backup_chosen(Ok(plan.clone())), None);
    assert!(Plan::load(&*t.store).places.is_empty());
    press(&mut t, Key::F(3));
    assert_eq!(t.backup_chosen(Err(BackupFail::ReadOnly)), None);
    assert_eq!(at(&t), (Some(Step::Backup), Screen::Backups), "said there");
    assert!(t.backup_chosen(Ok(plan)).is_some());
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup));
    // nothing is left: the keys for it do nothing
    t.set_backup(BackupView { chosen: true, ..no_place() });
    press(&mut t, Key::F(3));
    press(&mut t, Key::F(6));
    assert_eq!(at(&t), (Some(Step::Ready), Screen::Setup));
    drop(t);
    let _ = std::fs::remove_dir_all(&dir);
}

/// The setup was closed on the PINs' page, and the network part does not start: the page for the
/// password says so. It took the password before, and nothing came of it.
#[test]
fn no_password_is_asked_for_that_nobody_can_check() {
    let mut t = open(Box::new(store()));
    t.set_net(new_pc());
    t.set_net(signed_in("u1"));
    press(&mut t, Key::F(10));
    assert_eq!(at(&t), (Some(Step::Pins), Screen::People));
    let mut t = again(t);
    t.set_net(NetView { phase: Phase::Failed, error: "no credential store".into(), ..Default::default() });
    assert_eq!((at(&t), t.sign_in_dead(), t.never_linked_and_dead()), ((Some(Step::Pins), Screen::ShopSignIn), true, false));
    assert!(t.toast.is_none(), "the page says it already");
    typ(&mut t, "a@b.example");
    press(&mut t, Key::Enter);
    typ(&mut t, "secret");
    press(&mut t, Key::Enter);
    assert!(t.si_email.is_empty() && t.si_password.is_empty() && t.si_submit.is_none());
    // it starts again: the password as always
    let mut t = again(t);
    t.set_net(linked(1));
    assert_eq!((at(&t), t.sign_in_dead()), ((Some(Step::Pins), Screen::ShopSignIn), false));
}

/// A quick hand: 73 ms from key to key on average, and never even.
pub(crate) fn hand(t: &mut Till, now: &std::cell::Cell<u64>, digits: &str) {
    now.set(now.get() + 1000);
    for (c, gap) in digits.chars().zip([62, 88, 71, 59, 90, 66, 75, 73].iter().cycle()) {
        typ(t, &c.to_string());
        now.set(now.get() + gap);
    }
}

/// Like a scanner: `gap` ms from one key to the next, Enter too.
fn scan(t: &mut Till, now: &std::rc::Rc<std::cell::Cell<u64>>, code: &str, gap: u64) {
    now.set(now.get() + 1000);
    for c in code.chars() {
        typ(t, &c.to_string());
        now.set(now.get() + gap);
    }
    press(t, Key::Enter);
}

#[test]
fn a_barcode_as_short_as_a_pin_sets_none() {
    let mut t = open(Box::new(store()));
    let now = std::rc::Rc::new(std::cell::Cell::new(0));
    let c = now.clone();
    t.key_time = Some(Box::new(move || std::time::Duration::from_millis(c.get())));
    t.set_net(new_pc());
    t.set_net(signed_in("u1"));
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    for gap in [0, 8, 30] {
        for _ in 0..2 {
            scan(&mut t, &now, "96385074", gap);
            assert_eq!(t.msg.0, Msg::PinScanned);
            let f = t.staff.form.as_ref().unwrap();
            assert_eq!((f.new.as_str(), f.field, t.cashiers.len()), ("", 1, 0));
        }
    }
    // a quick hand is not even
    for _ in 0..2 {
        hand(&mut t, &now, "96385074");
        press(&mut t, Key::Enter);
    }
    assert_eq!(t.cashiers.len(), 1, "{:?}", t.msg);
}
