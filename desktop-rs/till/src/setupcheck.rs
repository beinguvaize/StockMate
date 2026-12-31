//! The first start through the real window: a clean data folder, the mock server on this PC, a folder
//! for a printer and one for a USB drive. The till is closed and started again at every step.
//! And a look at each step in every size.

use crate::app::setup::Step;
use crate::app::{takeout, NetView, Till};
use crate::autobackup::{Plan, DEFAULT_AT};
use crate::backups::{BackupView, Backups};
use crate::clock::{Clock, FixedClock, Stamp};
use crate::drive::{start, start_with, Driver};
use crate::fitcheck::{on_the_border, pixels, SIZES};
use crate::mock::{Mock, EMAIL, PASSWORD};
use crate::money::{GST, INR};
use crate::secure::open_till_store;
use crate::store::{MemoryStore, Shift};
use crate::sync::{NotOut, Phase, SignInNo, TakeOut};
use crate::synccheck::{fast_knobs, key_source, test_spec};
use bookledger_store::removal::{self, Removal};
use bookledger_store::staff::{take_list, OnlineSignIn, Person};
use slint::platform::Key as SK;
use slint::Model;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant};

type Check<'a> = &'a mut dyn FnMut(&str, bool, String);

/// The user the mock server signs in.
const OWNER: &str = "aaaaaaaa-0000-4000-8000-000000000001";
const ANIL: &str = "aaaaaaaa-0000-4000-8000-000000000002";

pub fn run(shots: Option<&Path>, check: Check) {
    flow(check);
    out_again(check);
    looks(shots, check);
}

/// The page is cut off above its buttons: is the last line there empty?
fn at_the_footer(d: &Driver) -> Option<String> {
    // the gap, the pane's border, 14 + 40 + 14 for the buttons, the line above them
    let y = d.h_px - 10 - 1 - 68 - 1 - 2;
    let px = pixels(d);
    let row: Vec<_> = (300..d.w - 40).map(|x| px[(y * d.w + x) as usize]).collect();
    row.iter().position(|p| *p != row[0]).map(|x| format!("something is drawn at {},{y}, on the buttons' line", x + 300))
}

/// One run of the till on `dir`.
pub(crate) struct Run {
    pub(crate) d: Driver,
    backups: Rc<Backups>,
}

impl Run {
    fn open(dir: &Path, usb: &Path, url: &str) -> Run {
        let unix = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64);
        let clock = Rc::new(FixedClock::at(Stamp::from_unix(unix, 330)));
        let store = open_till_store(dir, &key_source(dir), unix).expect("open");
        let root: PathBuf = usb.to_path_buf();
        let drives = std::sync::Arc::new(move || if root.is_dir() { vec![root.clone()] } else { vec![] });
        let backups = Rc::new(Backups::with_drives(dir, key_source(dir), Plan::load(&store), 330, drives));
        let sync = crate::sync::start(test_spec(dir, url, fast_knobs()).expect("settings")).expect("the network thread");
        Run { d: start_with(Box::new(store), clock, Some(sync), Some(backups.clone())), backups }
    }

    fn at(&self) -> (i32, i32) {
        (self.d.s().get_setup(), self.d.s().get_screen())
    }

    pub(crate) fn until(&self, ok: impl Fn(&Run) -> bool) -> bool {
        let t = Instant::now();
        // asked once more after a yes, it could be a no: files come and go meanwhile
        while !ok(self) {
            if t.elapsed() > Duration::from_secs(60) {
                return false;
            }
            std::thread::sleep(Duration::from_millis(20));
            self.d.h.poll_sync();
            self.d.h.poll_backup();
            self.d.h.poll_print();
        }
        true
    }

    fn sign_in(&self) {
        if self.d.s().get_si_field() == 0 {
            self.d.typ(EMAIL);
            self.d.key(SK::Return);
        }
        self.d.typ(PASSWORD);
        self.d.key(SK::Return);
    }

    fn close(self) -> bool {
        if let Some(h) = &self.d.h.sync {
            h.shutdown(Duration::from_secs(10));
        }
        let ended = self.backups.stop(Duration::from_secs(20));
        // as main.rs: Windows keeps a file that is open
        self.d.h.till.borrow_mut().close_data();
        ended
    }
}

fn flow(check: Check) {
    let base = std::env::temp_dir().join(format!("bookledger-till-setup-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let (dir, usb, paper) = (base.join("till"), base.join("SHOP BACKUP"), base.join("paper"));
    for p in [&usb, &paper] {
        std::fs::create_dir_all(p).expect("folder");
    }
    let m = Mock::start(9);
    m.seed_catalogue(5);
    m.seed_people(&[(OWNER, "Meera", "OWNER"), (ANIL, "Anil", "SALES")]);
    let open = || Run::open(&dir, &usb, &m.url);
    // a job that is still being written is a .part
    let printed = || std::fs::read_dir(&paper).map_or(0, |d| d.flatten().filter(|f| f.path().extension().is_some_and(|e| e == "bin")).count());
    // that many, and once nothing waits for the printer any more, still that many; a job done twice
    // writes the same file again, so the printer's own counts are asked too: (test, jobs on paper, drawer)
    let counts = |r: &Run| {
        let st = r.d.h.till.borrow().spool.status();
        (st.tested, st.printed, st.kicked)
    };
    let exactly = |r: &Run, n: usize| r.until(|_| printed() >= n) && r.until(|r| r.d.h.till.borrow().spool.status().pending == 0) && printed() == n;

    let r = open();
    check("a clean data folder begins with the sign-in", r.until(|r| r.at() == (1, 5)), format!("{:?}", r.at()));
    r.close();
    let r = open();
    check("closed there: the sign-in again", r.until(|r| r.at() == (1, 5)), format!("{:?}", r.at()));
    // what is said when it does not work
    let why = |r: &Run| (r.d.s().get_si_why(), r.d.s().get_si_error().to_string());
    for (answer, no, words) in [
        (None, 1, "Invalid login credentials"),
        (Some((503, r#"{"msg":"upstream"}"#.to_string())), 3, "HTTP 503"),
        (Some((429, r#"{"error_code":"over_request_rate_limit","msg":"rate limit"}"#.to_string())), 4, "HTTP 429"),
        (Some((403, r#"{"error_code":"something_new","msg":"no"}"#.to_string())), 0, "something_new"),
    ] {
        let wrong = answer.is_none();
        m.with(|s| s.sign_in_answer = answer);
        if r.d.s().get_si_field() == 0 {
            r.d.typ(EMAIL);
            r.d.key(SK::Return);
        }
        r.d.typ(if wrong { "not-it" } else { PASSWORD });
        r.d.key(SK::Return);
        let said = r.until(|r| !r.d.s().get_si_busy() && why(r).0 == no && why(r).1.contains(words));
        check("a sign-in that does not work: the right words", said && r.at() == (1, 5), format!("{no} {:?}", why(&r)));
    }
    m.with(|s| s.sign_in_answer = None);
    r.sign_in();
    let here = |r: &Run| r.at() == (2, 8) && r.d.s().get_su_items() && r.d.s().get_su_people();
    check("signed in, linked, and the shop's data is here, with its name", r.until(here) && !r.d.s().get_shop_name().is_empty(), format!("{:?} {:?} {:?}", r.at(), r.d.s().get_shop_name(), r.d.h.till.borrow().net));
    r.d.key(SK::F10);
    check("F10: the PINs, with no second password", r.until(|r| r.at() == (3, 7)), format!("{:?}", r.at()));
    r.close();

    let r = open();
    check("closed there: the password once more", r.until(|r| r.at() == (3, 5) && r.d.s().get_si_confirm()), format!("{:?}", r.at()));
    r.sign_in();
    check("and the PINs", r.until(|r| r.at() == (3, 7)), format!("{:?} {}", r.at(), r.d.s().get_si_error()));
    r.d.key(SK::F10);
    check("without a PIN it does not go on", r.at() == (3, 7) && r.d.s().get_msg() != 0, format!("{:?}", r.at()));
    for pin in ["4071", "482913"] {
        for _ in 0..2 {
            if !r.d.s().get_pf_open() {
                r.d.key(SK::Return);
            }
            r.d.typ(pin);
            r.d.key(SK::Return);
        }
    }
    r.d.key(SK::F10);
    check("two PINs, then the printer", r.at() == (4, 8), format!("{:?} msg={}", r.at(), r.d.s().get_msg()));
    r.close();

    let r = open();
    check("closed there: the printer, and no password", r.until(|r| r.at() == (4, 8)), format!("{:?}", r.at()));
    r.d.s().invoke_pick("pf-choice".into(), 3);
    r.d.s().invoke_pick("pf-field".into(), 4);
    r.d.typ(&paper.to_string_lossy());
    r.d.key(SK::F5);
    check("F5 prints a test", exactly(&r, 1) && counts(&r) == (1, 1, 0), format!("{} {:?} msg={}", printed(), counts(&r), r.d.s().get_msg()));
    r.d.key(SK::F6);
    check("F6 opens the drawer", exactly(&r, 2) && counts(&r) == (1, 1, 1), format!("{} {:?}", printed(), counts(&r)));
    let on = r.until(|r| {
        if r.at().0 == 4 {
            r.d.key(SK::F10);
        }
        r.at() == (5, 6)
    });
    check("then the backup", on, format!("{:?} msg={}", r.at(), r.d.s().get_msg()));
    r.close();

    let r = open();
    check("closed there: the backup, for an owner's PIN", r.until(|r| r.at() == (5, 6)) && r.d.s().get_bk_pin() == 0 && !r.d.s().get_bk_pick(), format!("{:?} {}", r.at(), r.d.s().get_bk_pin()));
    r.d.typ("482913");
    r.d.key(SK::Return);
    check("and it looks for drives", r.until(|r| r.d.s().get_bk_pick() && r.d.s().get_bk_drives().row_count() == 1), format!("{:?} msg={}", r.at(), r.d.s().get_msg()));
    r.d.key(SK::F10);
    // the copy is made after the clock of this run stood still
    let now = r.d.clock.now().unix;
    r.d.clock.set(Stamp::from_unix(now + 120, 330));
    check("F10 keeps the drive: this PC is ready", r.until(|r| r.at() == (6, 8) && r.d.s().get_bk_chosen()), format!("{:?} error={}", r.at(), r.d.s().get_bk_error()));
    check("with the shop's products and the two people", r.d.s().get_su_products() == 5 && r.d.s().get_su_names() == "Anil, Meera", format!("{} {}", r.d.s().get_su_products(), r.d.s().get_su_names()));
    check("and the first copy is made", r.until(|r| r.d.s().get_bk_state() == 1), format!("state={}", r.d.s().get_bk_state()));
    r.close();

    let r = open();
    check("closed there: the same", r.until(|r| r.at() == (6, 8)), format!("{:?}", r.at()));
    r.d.key(SK::F1);
    check("F1: the till's own sign-in", r.at() == (0, 0), format!("{:?}", r.at()));
    r.d.text("1");
    r.d.typ("4071");
    r.d.key(SK::Return);
    r.d.key(SK::Escape);
    r.d.add("item 1");
    r.d.key(SK::F10);
    r.d.key(SK::Return);
    let bills = r.d.h.till.borrow().store.shift_bills().len();
    check("the first bill is saved", bills == 1, format!("{bills} {:?}", r.at()));
    check("its receipt and the drawer", r.until(|_| printed() >= 3), format!("{}", printed()));
    check("and it reaches the server", r.until(|_| m.with(|s| s.sales.len()) == 1), String::new());
    crate::synclook::live(&r, &m, check);
    r.close();

    let r = open();
    r.until(|r| r.d.h.till.borrow().net.as_ref().is_some_and(|n| n.linked));
    check("the setup is over for good", r.at() == (0, 0), format!("{:?}", r.at()));
    check("the backup thread ends with the till", r.close(), String::new());
    drop(m);
    let _ = std::fs::remove_dir_all(&base);
}

/// Linked to the wrong shop: out again with F9, once with the till killed before the server was asked,
/// and then a new link from the start.
fn out_again(check: Check) {
    let base = std::env::temp_dir().join(format!("bookledger-till-takeout-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let (dir, usb) = (base.join("till"), base.join("USB"));
    std::fs::create_dir_all(&usb).expect("folder");
    let m = Mock::start(10);
    m.seed_catalogue(5);
    m.seed_people(&[(OWNER, "Meera", "OWNER")]);
    // as main.rs
    let open = || {
        let begun = removal::read(&dir).is_some();
        let r = Run::open(&dir, &usb, &m.url);
        if begun {
            r.d.h.till.borrow_mut().resume_take_out();
            r.d.h.after();
        }
        r
    };
    let secrets = || test_spec(&dir, &m.url, fast_knobs()).expect("settings").secrets;
    let end = || takeout::finish(&dir, &key_source(&dir), &secrets(), 1_798_000_000);
    let here = |r: &Run| r.at() == (2, 8) && r.d.s().get_su_items() && r.d.s().get_su_people();
    let page = |r: &Run| (r.at(), r.d.s().get_to_page(), r.d.s().get_to_why());

    let r = open();
    r.until(|r| r.at() == (1, 5));
    r.sign_in();
    r.until(here);
    r.d.key(SK::F9);
    check("F9 on the page with the shop's name: the page to take this PC out", page(&r) == ((2, 10), 0, 0), format!("{:?}", page(&r)));
    r.d.key(SK::Escape);
    check("Esc: back", here(&r), format!("{:?}", page(&r)));
    r.d.key(SK::F9);
    r.d.typ(EMAIL);
    r.d.key(SK::Return);
    r.d.typ("wrong");
    r.d.key(SK::Return);
    check("a wrong password changes nothing", r.until(|r| page(r) == ((2, 10), 0, 1)) && removal::read(&dir).is_none(), format!("{:?}", page(&r)));
    r.close();

    removal::write(&dir, Removal::Begun).expect("the file");
    m.with(|s| s.unregister_busy());
    let r = open();
    check("killed after it began: no way past it", page(&r) == ((2, 10), 2, 0), format!("{:?}", page(&r)));
    for k in [SK::Escape, SK::F1, SK::F10, SK::Return] {
        r.d.key(k);
    }
    check("not with a key either", r.at() == (2, 10), format!("{:?}", page(&r)));
    check("until the server says that nothing has changed", r.until(|r| page(r) == ((2, 10), 0, 5)), format!("{:?} {}", page(&r), r.d.s().get_to_words()));
    r.d.key(SK::Escape);
    check("then the setup is where it was", r.until(here), format!("{:?}", page(&r)));
    r.d.key(SK::F9);
    m.with(|s| s.lose_unregister = 2);
    r.sign_in();
    check("the owner signs in, two answers are lost, and it is out", r.until(|r| page(r) == ((2, 10), 5, 0)), format!("{:?} {}", page(&r), r.d.s().get_to_words()));
    r.close();
    check("the data are gone", end() == Ok(true) && !dir.join("till.db").exists() && removal::read(&dir).is_none(), format!("{:?}", end()));

    let r = open();
    check("and it begins as new", r.until(|r| r.at() == (1, 5)), format!("{:?}", r.at()));
    r.sign_in();
    let prefix = |r: &Run| r.d.h.till.borrow().store.peek_bill_number(&r.d.clock.now());
    check("it can be linked again, with bill numbers of its own", r.until(here) && prefix(&r).starts_with("C2/"), format!("{:?} {}", r.at(), prefix(&r)));
    r.close();
    drop(m);
    let _ = std::fs::remove_dir_all(&base);
}

fn looks(shots: Option<&Path>, check: Check) {
    let clock = Rc::new(FixedClock::at(Stamp::civil(2026, 12, 24, 10, 52, 330)));
    let someone = |id: &str, name: &str, role: &str| Person { user_id: id.into(), name: name.into(), roles: vec![role.into()], permissions: None, on: true };
    let mut s = MemoryStore::sample();
    s.set_setting("link_tenant", "t1").expect("setting");
    take_list(&mut s, &[someone("u1", "Meera", "OWNER"), someone("u2", "Anil", "SALES"), someone("u3", "Fathima", "SALES")], clock.now()).expect("people");
    let mut d = start(Box::new(MemoryStore::sample()), clock.clone());
    let mut t = Till::new(Box::new(s), clock, INR, GST);
    t.net = Some(NetView::default());
    let none = BackupView { at: DEFAULT_AT, ..Default::default() };
    t.set_backup(none.clone());
    *d.h.till.borrow_mut() = t;

    let mut cut: Vec<String> = Vec::new();
    let mut look = |d: &mut Driver, name: &str| {
        d.h.after();
        for (w, h) in SIZES {
            d.size(w, h);
            cut.extend(on_the_border(d).map(|why| format!("{w} x {h}, {name}: {why}")));
            if d.s().get_screen() == 8 {
                cut.extend(at_the_footer(d).map(|why| format!("{w} x {h}, {name}: {why}")));
            }
            if let (Some(dir), true) = (shots, w != 1920) {
                d.shot(dir, &format!("80-{name}-{w}"));
            }
        }
    };
    let net = |d: &Driver, v: NetView| d.h.till.borrow_mut().set_net(v);
    let linked = NetView { phase: Phase::Linked, online: true, ready: true, linked: true, ..Default::default() };
    net(&d, NetView { phase: Phase::NeedSignIn, ready: true, ..Default::default() });
    look(&mut d, "01-sign-in");
    for (name, no, error) in [
        ("wrong", SignInNo::Wrong, "sign-in refused: HTTP 400: Invalid login credentials"),
        ("no-answer", SignInNo::NoAnswer, "no answer from the server: no connection to the server: tcp connect error: Connection refused (os error 61)"),
        ("busy", SignInNo::Busy, "no answer from the server: HTTP 503: an HTML page (proxy or gateway)"),
        ("too-many", SignInNo::TooMany, "no answer from the server: HTTP 429: Request rate limit reached"),
        ("not-confirmed", SignInNo::NotConfirmed, "sign-in refused: HTTP 400: Email not confirmed (email_not_confirmed)"),
        ("off", SignInNo::SwitchedOff, "sign-in refused: HTTP 400: User is banned (user_banned)"),
        ("not-kept", SignInNo::NotKept, "the credential store failed: Windows ERROR_NO_SUCH_LOGON_SESSION"),
        ("other", SignInNo::Other, "sign-in refused: HTTP 422: something new (something_new)"),
    ] {
        net(&d, NetView { phase: Phase::NeedSignIn, ready: true, sign_in_error: error.into(), sign_in_no: no, ..Default::default() });
        look(&mut d, &format!("02-sign-in-{name}"));
    }
    net(&d, NetView { phase: Phase::Failed, error: "the credential store failed: Windows ERROR_NO_SUCH_LOGON_SESSION".into(), ..Default::default() });
    look(&mut d, "02-no-network-part");
    net(&d, NetView { phase: Phase::NeedSignIn, ready: true, ..Default::default() });
    net(&d, NetView { people: 1, signed_in: Some(OnlineSignIn::just_now("u1")), ..linked.clone() });
    look(&mut d, "03-data");
    net(&d, NetView { people: 1, online: false, error: "reading the shop's data: connection refused".into(), ..linked.clone() });
    look(&mut d, "04-data-no-answer");
    net(&d, NetView { people: 2, pulls: 1, ..linked.clone() });
    d.h.till.borrow_mut().store.save_local_setting("shop_name", "Sample Provision Store & Coffee Works, Market Road, Perinthalmanna").expect("setting");
    look(&mut d, "05-data-here");
    d.key(SK::F9);
    d.typ("owner@example.com");
    look(&mut d, "17-take-out");
    let no = |w: NotOut| NetView { people: 2, pulls: 1, take_out: TakeOut::No(w), ..linked.clone() };
    let refused = "sign-in refused: HTTP 400: Invalid login credentials".to_string();
    for (name, w) in [("sign-in", NotOut::SignIn(refused)), ("other-shop", NotOut::OtherShop), ("not-owner", NotOut::NotOwner), ("has-entries", NotOut::HasEntries), ("ask-again", NotOut::AskAgain),
        ("no-contact", NotOut::NoContact("no connection to the server: connection refused (os error 61)".into())), ("other", NotOut::Other("device_unknown".into()))] {
        net(&d, no(w));
        look(&mut d, &format!("17-take-out-no-{name}"));
    }
    let going = |t: TakeOut, phase: Phase| NetView { people: 2, pulls: 1, take_out: t, phase, ..linked.clone() };
    let lost = || TakeOut::Waiting("no answer from the server: operation timed out".into());
    for (name, v) in [("asking", going(TakeOut::Asking, Phase::Linked)), ("waiting", going(lost(), Phase::Linked)), ("signed-out", going(lost(), Phase::SignedOut)),
        ("no-network-part", NetView { error: "the credential store failed: Windows ERROR_NO_SUCH_LOGON_SESSION".into(), ..going(TakeOut::None, Phase::Failed) }), ("out", going(TakeOut::Out, Phase::Linked))] {
        net(&d, v);
        look(&mut d, &format!("18-take-out-{name}"));
    }
    net(&d, no(NotOut::AskAgain));
    d.key(SK::Escape);
    net(&d, NetView { people: 2, pulls: 1, ..linked.clone() });
    d.key(SK::F10);
    look(&mut d, "05-pins");
    d.key(SK::F10);
    look(&mut d, "06-pins-owner-first");
    d.h.till.borrow_mut().key_time = Some(Box::new(|| Duration::ZERO));
    d.key(SK::Return);
    d.typ("96385074");
    d.key(SK::Return);
    look(&mut d, "06-pins-scanned");
    d.h.till.borrow_mut().key_time = None;
    for pin in ["4071", "5820", "482913"] {
        for _ in 0..2 {
            if !d.s().get_pf_open() {
                d.key(SK::Return);
            }
            d.typ(pin);
            d.key(SK::Return);
        }
    }
    d.h.till.borrow_mut().hide_toast();
    look(&mut d, "07-pins-set");
    d.key(SK::F10);
    {
        let mut t = d.h.till.borrow_mut();
        t.pform.kind = 0;
    }
    look(&mut d, "08-printer-none");
    {
        let mut t = d.h.till.borrow_mut();
        t.pform.kind = 1;
        t.pform.printers = ["EPSON TM-T82", "Kitchen printer", "HP LaserJet M126", "Microsoft Print to PDF", "Fax", "OneNote", "A seventh printer"].map(String::from).to_vec();
        t.pform.pick = 5;
        t.pform.drawer = true;
    }
    look(&mut d, "09-printer-seven");
    d.key(SK::F10);
    look(&mut d, "10-printer-test-first");
    (d.h.till.borrow_mut().printer_bad, d.h.till.borrow_mut().drawer_bad) = (true, false);
    look(&mut d, "11-printer-fault");
    d.h.till.borrow_mut().printer_bad = false;
    // held a moment too long
    let f4 = || slint::SharedString::from(SK::F4);
    d.ev(f4(), true);
    for _ in 0..5 {
        d.win.dispatch_event(slint::platform::WindowEvent::KeyPressRepeated { text: f4() });
    }
    d.ev(f4(), false);
    let step = d.h.till.borrow().setup;
    check("a held F4 goes one page on, not two", step == Some(Step::Backup), format!("{step:?}"));
    look(&mut d, "12-backup-looking");
    d.h.till.borrow_mut().set_backup(BackupView { drives: Some(vec![]), ..none.clone() });
    look(&mut d, "13-backup-no-drive");
    let drive = |name: &str, root: &str| crate::usb::Drive { root: root.into(), name: name.into(), free: Some(25_100_000_000) };
    d.h.till.borrow_mut().set_backup(BackupView { drives: Some(vec![drive("SHOP BACKUP", "E:\\"), drive("", "F:\\")]), ..none.clone() });
    d.h.till.borrow_mut().bk_error = Some(crate::backup::BackupFail::ReadOnly);
    look(&mut d, "14-backup-refused");
    (d.h.till.borrow_mut().bk_pick, d.h.till.borrow_mut().bk_pin) = (false, Some("48".into()));
    look(&mut d, "14-backup-owners-pin");
    d.key(SK::F4);
    look(&mut d, "15-ready-two-left");
    let end = d.h.till.borrow().setup;
    check("every step was looked at", end == Some(Step::Ready), format!("{end:?}"));
    {
        let mut t = d.h.till.borrow_mut();
        (t.setup, t.screen) = (Some(Step::Pins), crate::app::Screen::ShopSignIn);
    }
    net(&d, NetView { phase: Phase::Failed, error: "the credential store failed: Windows ERROR_NO_SUCH_LOGON_SESSION".into(), ..Default::default() });
    look(&mut d, "16-pins-no-network-part");
    // taken out of the shop although something was made here
    {
        let mut t = d.h.till.borrow_mut();
        t.store.save_local_setting(removal::TAKEN_OUT, "1").expect("setting");
        t.store.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: Stamp::civil(2026, 12, 24, 10, 0, 330), opening_cash: 0, count_skipped: true }).expect("shift");
        (t.setup, t.screen) = (None, crate::app::Screen::Billing);
    }
    net(&d, linked.clone());
    look(&mut d, "19-taken-out-billing");
    check("taken out with a shift open: said on the billing page", d.s().get_banner() == 11, d.s().get_banner().to_string());
    // pages that were open when it was noticed
    let out = |d: &Driver, v: &str| d.h.till.borrow_mut().store.save_local_setting(removal::TAKEN_OUT, v).expect("setting");
    out(&d, "");
    d.typ("sugar 1");
    d.key(SK::Return);
    d.key(SK::F10);
    d.key(SK::Return);
    d.key(SK::F9);
    d.key(SK::Delete);
    out(&d, "1");
    d.key(SK::Return);
    look(&mut d, "19-taken-out-void");
    let said = (d.s().get_dialog(), d.s().get_msg());
    check("a bill that is being cancelled stays", said == (8, 96), format!("{said:?}"));
    out(&d, "");
    d.key(SK::Escape);
    d.key(SK::Return);
    // the shop has nothing to say about this bill: the pay-out key works
    d.h.till.borrow_mut().to_ask = None;
    let bill_id = d.h.till.borrow().store.recent_bills(1)[0].id.clone();
    net(&d, NetView { returned: Some(crate::returned::Returned { bill_id, others: None, ended: true }), ..linked.clone() });
    d.typ("1");
    d.key(SK::Return);
    out(&d, "1");
    d.key(SK::Return);
    look(&mut d, "19-taken-out-return");
    let said = (d.s().get_dialog(), d.s().get_msg());
    check("a return that is being paid out is not", said == (12, 96), format!("{said:?}"));
    d.key(SK::Escape);
    d.key(SK::Escape);
    d.h.till.borrow_mut().screen = crate::app::Screen::OpenShift;
    d.key(SK::Return);
    look(&mut d, "19-taken-out-open-shift");
    let said = (d.s().get_screen(), d.s().get_msg());
    check("and no new shift, with the reason", said.1 == 96, format!("{said:?}"));
    check("the first start fits in every size", cut.is_empty(), format!("{cut:?}"));
}

/// Killed while the choice of the printer or of the drive is written: `TILL_SETUP_KILLS` for more.
#[cfg(test)]
mod kills {
    use super::*;
    use crate::store::TillStore;
    use std::cell::Cell;
    use std::io::{BufRead, BufReader, Write};
    use std::process::{Command, Stdio};

    fn pins(r: &Run) {
        for pin in ["4071", "482913"] {
            for _ in 0..2 {
                if !r.d.s().get_pf_open() {
                    r.d.key(SK::Return);
                }
                r.d.typ(pin);
                r.d.key(SK::Return);
            }
        }
        r.d.key(SK::F10);
    }

    /// Goes on with the setup until it is over, and says what it does next.
    #[test]
    fn child() {
        let Ok(b) = std::env::var("TILL_SETUP_CHILD") else { return };
        let b = PathBuf::from(b);
        let r = Run::open(&b.join("till"), &b.join("SHOP BACKUP"), &std::env::var("TILL_SETUP_URL").unwrap());
        let tested = Cell::new(false);
        let over = r.until(|r| {
            match r.at() {
                (4, 8) if !tested.get() => {
                    r.d.s().invoke_pick("pf-choice".into(), 3);
                    r.d.s().invoke_pick("pf-field".into(), 4);
                    // killed after the printer was kept and before the step was: the folder is
                    // filled in already, and typing goes on behind what is there
                    let paper = b.join("paper").to_string_lossy().to_string();
                    if r.d.h.till.borrow().pform.folder != paper {
                        r.d.typ(&paper);
                    }
                    r.d.key(SK::F5);
                    tested.set(true);
                }
                (4, 8) if r.d.h.till.borrow().print_status.printed > 0 => {
                    println!("\nNOW printer");
                    r.d.key(SK::F10);
                }
                // it did not print: said, and tried again, as a person would
                (4, 8) if r.d.h.till.borrow().print_status.printer.is_some() && r.d.h.till.borrow().print_status.pending == 0 => {
                    println!("\nFAULT {:?}", r.d.h.till.borrow().print_status.printer);
                    std::thread::sleep(Duration::from_millis(500));
                    r.d.key(SK::F5);
                }
                (5, 6) if r.d.s().get_bk_pin() >= 0 => {
                    r.d.typ("482913");
                    r.d.key(SK::Return);
                }
                (5, 6) if r.d.s().get_bk_drives().row_count() == 1 && !r.d.s().get_bk_busy() => {
                    println!("\nNOW backup");
                    r.d.key(SK::F10);
                }
                (6, 8) => {
                    println!("\nNOW ready");
                    r.d.key(SK::F1);
                }
                _ => {}
            }
            r.at() == (0, 0) && r.d.h.till.borrow().net.as_ref().is_some_and(|n| n.linked)
        });
        println!("\n{}", if over { "OVER".to_string() } else { format!("STUCK {:?} msg={} print={:?} net={:?}", r.at(), r.d.s().get_msg(), r.d.h.till.borrow().print_status, r.d.h.till.borrow().net) });
    }

    fn copy(from: &Path, to: &Path) {
        std::fs::create_dir_all(to).unwrap();
        for f in std::fs::read_dir(from).unwrap().flatten() {
            if f.path().is_dir() {
                copy(&f.path(), &to.join(f.file_name()));
            } else {
                std::fs::copy(f.path(), to.join(f.file_name())).unwrap();
            }
        }
    }

    #[test]
    fn killed_while_the_printer_and_the_drive_are_written() {
        if std::env::var("TILL_SETUP_CHILD").is_ok() {
            return;
        }
        let rounds: u64 = std::env::var("TILL_SETUP_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(16);
        let base = std::env::temp_dir().join(format!("till-setup-kills-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let m = Mock::start(9);
        m.seed_catalogue(5);
        m.seed_people(&[(OWNER, "Meera", "OWNER"), (ANIL, "Anil", "SALES")]);
        let first = base.join("first");
        let r = Run::open(&first.join("till"), &base, &m.url);
        assert!(r.until(|r| r.at() == (1, 5)));
        r.sign_in();
        assert!(r.until(|r| r.at() == (2, 8) && r.d.s().get_su_items() && r.d.s().get_su_people()));
        r.d.key(SK::F10);
        assert!(r.until(|r| r.at() == (3, 7)));
        pins(&r);
        assert_eq!(r.at(), (4, 8));
        r.close();

        let mut left = std::collections::BTreeMap::<String, u32>::new();
        let mut x = 0x2545_F491_4F6C_DD1Du64;
        for round in 0..rounds {
            let b = base.join(format!("{round}"));
            copy(&first.join("till"), &b.join("till"));
            for p in ["SHOP BACKUP", "paper"] {
                std::fs::create_dir_all(b.join(p)).unwrap();
            }
            let aim = ["NOW printer", "NOW backup"][round as usize % 2];
            let run = |kill: Option<Duration>| {
                let mut c = Command::new(std::env::current_exe().unwrap())
                    .args(["--exact", "setupcheck::kills::child", "--nocapture", "--test-threads", "1"])
                    .env("TILL_SETUP_CHILD", &b)
                    .env("TILL_SETUP_URL", &m.url)
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                    .unwrap();
                let mut last = String::new();
                for line in BufReader::new(c.stdout.take().unwrap()).lines().map_while(Result::ok) {
                    if let (Some(after), true) = (kill, line == aim) {
                        let t = Instant::now();
                        while t.elapsed() < after {
                            std::hint::spin_loop();
                        }
                        let _ = c.kill();
                    }
                    if line.starts_with("FAULT") {
                        // straight to the log: a test that passes keeps its own output to itself
                        let _ = writeln!(std::io::stderr(), "round {round}, killed: {}: {line}", kill.is_some());
                    }
                    if line == "OVER" || line.starts_with("STUCK") {
                        last = line;
                    }
                }
                let _ = c.wait();
                last
            };
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            // the write of a debug build takes some milliseconds; the drive is made ready first
            run(Some(Duration::from_micros(x % if round % 2 == 0 { 25_000 } else { 120_000 })));
            let dir = b.join("till");
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
            let s = open_till_store(&dir, &key_source(&dir), now).unwrap_or_else(|e| panic!("round {round}: {e:?}"));
            let step = s.local_setting("setup_step").unwrap_or_default();
            let (printer, drive) = (s.print_settings().is_set(), !Plan::load(&s).places.is_empty());
            *left.entry(format!("{aim}: step {step}, printer {printer}, drive {drive}")).or_default() += 1;
            match step.as_str() {
                "printer" => assert!(!drive, "round {round}"),
                "backup" => assert!(printer, "round {round}: gone past the printer, and it is not kept"),
                // "done": the kill came late, after the last F1
                "ready" | "done" => assert!(printer && drive, "round {round}: {printer} {drive}"),
                other => panic!("round {round}: {other:?}"),
            }
            drop(s);
            assert_eq!(run(None), "OVER", "round {round}, killed at {step}: {}", b.display());
            let s = open_till_store(&dir, &key_source(&dir), now + 60).unwrap();
            let paper = crate::printer::Target::Folder(b.join("paper").to_string_lossy().to_string());
            assert_eq!(s.print_settings().target, paper, "round {round}, killed at {step}");
            assert_eq!(Plan::load(&s).places.len(), 1, "round {round}");
        }
        println!("{rounds} kills: {left:#?}");
        // a run that went well leaves nothing; one that did not keeps its folder
        drop(m);
        let _ = std::fs::remove_dir_all(&base);
    }
}
