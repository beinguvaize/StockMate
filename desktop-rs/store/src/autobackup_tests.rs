use super::*;
use crate::backup::tests::{alone, damage, day, fatten, number, place, sell, Place as Till};
use crate::backup::{check, copies, last_good, MOST};
use crate::secure::open_till_store;
use std::io::{BufRead, BufReader, Write};
use std::sync::atomic::AtomicI64;

// ---- when a copy is due ----

fn at(d: u32, h: u32, m: u32) -> Stamp {
    Stamp::civil(2026, 12, d, h, m, 330)
}

#[test]
fn once_a_day_at_the_chosen_time_and_a_missed_one_at_the_next_start() {
    let ten = 22 * 60;
    let is = |now: Stamp, done: Option<Stamp>| due(&now, ten, done.map(|d| d.unix));
    assert!(is(at(5, 9, 0), None), "never backed up");
    // done at yesterday's time: not before 22:00 today, then until it is done, then not again
    let done = Some(at(4, 22, 0));
    assert!(!is(at(5, 9, 0), done) && !is(at(5, 21, 59), done));
    assert!(is(at(5, 22, 0), done) && is(at(5, 23, 59), done) && is(at(6, 0, 1), done));
    assert!(!is(at(5, 22, 1), Some(at(5, 22, 0))) && !is(at(6, 21, 0), Some(at(5, 22, 0))));
    // off at 22:00 yesterday: at the start this morning, once; and tonight as usual
    let done = Some(at(3, 22, 0));
    assert!(is(at(5, 8, 0), done));
    assert!(!is(at(5, 8, 1), Some(at(5, 8, 0))) && is(at(5, 22, 0), Some(at(5, 8, 0))));
    // off for weeks: one copy, not many
    assert!(is(at(28, 8, 0), done) && !is(at(28, 8, 1), Some(at(28, 8, 0))));
    // begun just before the time: that is the copy of the day before
    assert!(is(at(5, 22, 0), Some(at(5, 21, 59))));
    // the clock ran a year ahead and was put right
    assert!(is(at(5, 9, 0), Some(Stamp::civil(2027, 12, 5, 9, 0, 330))));
    // midnight, and another time zone
    assert!(due(&at(5, 0, 0), 0, Some(at(4, 0, 0).unix)) && !due(&at(5, 23, 59), 0, Some(at(5, 0, 0).unix)));
    let gulf = |h, m| Stamp::civil(2026, 12, 5, h, m, 240);
    assert!(!due(&gulf(21, 59), ten, Some(gulf(0, 0).unix)) && due(&gulf(22, 0), ten, Some(gulf(0, 0).unix)));
    // whatever the time of day: every 10 minutes for 10 days makes 10 copies, and the first
    for t in (0..1440).step_by(77) {
        let (mut done, mut n) = (None, 0);
        for i in 0..1440 {
            let now = Stamp::from_unix(at(5, 0, 0).unix + i * 600, 330);
            if due(&now, t, done) {
                (done, n) = (Some(now.unix), n + 1);
            }
        }
        assert_eq!(n, if t == 0 { 10 } else { 11 }, "at {t}");
    }
}

#[test]
fn a_bill_left_standing_holds_nothing_up() {
    assert!(!going_on(0, 5_000_000));
    assert!(going_on(1_000, 1_000) && going_on(1_000, 1_000 + LEFT_STANDING_MS - 1));
    assert!(!going_on(1_000, 1_000 + LEFT_STANDING_MS));
}

#[test]
fn the_plan_is_kept_in_the_data_and_the_state_beside_it() {
    let (p, mut s) = place("auto-plan");
    assert_eq!(Plan::load(&s), Plan::default());
    let usb = |c: &str| Place::Usb(c.repeat(16));
    let plan = Plan { at: 21 * 60 + 5, places: vec![usb("0f"), usb("a1")] };
    plan.save(&mut s).unwrap();
    assert_eq!(Plan::load(&s), plan);
    let twice = format!("at=5 usb={0} usb={0}", "0f".repeat(16));
    for (text, want) in [
        ("at=1440 usb=../../x", Plan::default()),
        ("later=1 at=60 drive=y usb=", Plan { at: 60, places: vec![] }),
        ("rubbish", Plan::default()),
        (&twice, Plan { at: 5, places: vec![usb("0f")] }),
    ] {
        assert_eq!(Plan::parse(text), want, "{text}");
    }
    assert!(read_state(&p.dir).is_empty());
    let done = |unix, unchanged| Done { unix, file: "x.db".into(), unchanged };
    let state = State::from([("usb-a".to_owned(), done(5, false)), ("usb-b".to_owned(), done(6, true))]);
    write_state(&p.dir, &state).unwrap();
    assert_eq!(read_state(&p.dir), state);
    // damaged: what can be read counts, the rest is due again
    let file = p.dir.join(STATE_FILE);
    let whole = std::fs::read(&file).unwrap();
    for n in 0..whole.len() {
        std::fs::write(&file, &whole[..n]).unwrap();
        assert!(read_state(&p.dir).iter().all(|(t, d)| state[t].unix == d.unix));
    }
    std::fs::write(&file, [0xff; 100]).unwrap();
    assert!(read_state(&p.dir).is_empty());
}

// ---- the drive ----

#[test]
fn a_drive_is_known_by_its_mark_not_by_where_it_is() {
    let (p, _s) = place("auto-drive");
    let root = |n: &str| p.root.join(n);
    for n in ["e", "f", "g"] {
        std::fs::create_dir_all(root(n)).unwrap();
    }
    let roots = [root("e"), root("f"), root("g"), root("not-there")];
    let id = usb::choose(&root("f"), &roots).unwrap();
    assert_eq!(usb::find(&id, &roots), Ok(root("f").join(usb::FOLDER)));
    // the second till on the same drive gets the same mark
    assert_eq!(usb::choose(&root("f"), &roots), Ok(id.clone()));
    // the same drive listed twice is one
    assert!(usb::find(&id, &[root("f"), root("f")]).is_ok());
    // another letter
    std::fs::rename(root("f"), root("h")).unwrap();
    assert_eq!(usb::find(&id, &roots), Err(BackupFail::NoDrive));
    assert_eq!(usb::find(&id, &[root("e"), root("h")]), Ok(root("h").join(usb::FOLDER)));
    // another drive that is a backup drive too is not it
    let other = usb::choose(&root("e"), &roots).unwrap();
    assert_ne!(other, id);
    assert_eq!(usb::find(&id, &[root("e")]), Err(BackupFail::NoDrive));
    // copied whole to another drive: neither is taken, until one is chosen again
    std::fs::create_dir(root("g").join(usb::FOLDER)).unwrap();
    std::fs::write(root("g").join(usb::FOLDER).join(format!("drive-{id}.id")), "").unwrap();
    let both = [root("g"), root("h")];
    assert_eq!(usb::find(&id, &both), Err(BackupFail::TwoDrives));
    let new = usb::choose(&root("g"), &both).unwrap();
    assert_ne!(new, id);
    assert_eq!(usb::find(&new, &both), Ok(root("g").join(usb::FOLDER)));
    assert_eq!(usb::choose(&root("not-there"), &both), Err(BackupFail::NoDrive));
    // a mark that is a folder is none, and nothing but an id is ever looked for
    let bad = "ab".repeat(16);
    std::fs::create_dir(root("e").join(usb::FOLDER).join(format!("drive-{bad}.id"))).unwrap();
    assert_eq!(usb::find(&bad, &roots), Err(BackupFail::NoDrive));
    assert_eq!(usb::find("../x", &roots), Err(BackupFail::NoDrive));
    // the disk that holds the till's data is never offered
    let own = crate::folder::identity(&p.dir).unwrap().0;
    assert!(usb::drives(&p.dir).iter().all(|d| crate::folder::identity(d).unwrap().0 != own));
}

// ---- the scheduler ----

/// A folder that stands for the drive, a clock and a sale that the test sets.
struct Rig {
    usb: PathBuf,
    now: Arc<AtomicI64>,
    sale: Arc<AtomicBool>,
    plan: Plan,
}

fn rig(p: &Till) -> Rig {
    let usb = p.root.join("usb");
    std::fs::create_dir_all(&usb).unwrap();
    let id = usb::choose(&usb, &[]).unwrap();
    Rig { usb, now: Arc::new(AtomicI64::new(day(0).unix)), sale: Arc::default(), plan: Plan { at: 11 * 60, places: vec![Place::Usb(id)] } }
}

impl Rig {
    fn host(&self, p: &Till) -> Host {
        let (now, sale, usb) = (self.now.clone(), self.sale.clone(), self.usb.clone());
        Host {
            dir: p.dir.clone(),
            key: p.src.clone(),
            clock: Box::new(move || Stamp::from_unix(now.load(SeqCst), 330)),
            drives: Box::new(move || vec![usb.clone()]),
            sale: Box::new(move || sale.load(SeqCst)),
        }
    }
    fn start(&self, p: &Till) -> AutoBackup {
        AutoBackup::start(self.host(p), self.plan.clone()).unwrap()
    }
    fn next_day(&self) {
        self.now.fetch_add(86_400, SeqCst);
    }
    fn folder(&self) -> PathBuf {
        self.usb.join(usb::FOLDER)
    }
    fn copies(&self) -> Vec<String> {
        names(&self.folder(), ".db")
    }
    fn parts(&self) -> Vec<String> {
        names(&self.folder(), ".part")
    }
}

/// Without the `._` files that macOS puts beside files on an exFAT drive.
fn names(folder: &Path, end: &str) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(folder).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).filter(|n| n.ends_with(end) && !n.starts_with("._")).collect();
    v.sort();
    v
}

fn until(what: &str, f: impl Fn() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < Duration::from_secs(60), "never: {what}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// Long enough for it to look again.
fn a_few_looks() {
    std::thread::sleep(LOOK * 3);
}

fn first(a: &AutoBackup) -> Status {
    a.status().remove(0)
}

fn has_made(a: &AutoBackup, now: &Rig) -> bool {
    first(a).done.is_some_and(|d| d.unix == now.now.load(SeqCst))
}

fn ends(a: AutoBackup) {
    assert!(a.stop(Duration::from_secs(5)));
}

#[test]
fn one_copy_a_day_also_over_restarts_and_none_on_a_day_without_changes() {
    let (p, mut s) = place("auto-daily");
    let r = rig(&p);
    sell(&mut s);
    let a = r.start(&p);
    until("the first copy", || has_made(&a, &r));
    sell(&mut s);
    a_few_looks();
    assert_eq!(r.copies().len(), 1, "not due again today");
    ends(a);
    // a restart on the same day, then one that missed three days
    let a = r.start(&p);
    a_few_looks();
    assert_eq!((r.copies().len(), first(&a).last), (1, None));
    let done = first(&a).done.unwrap();
    assert!(done.file == r.copies()[0] && !done.unchanged);
    ends(a);
    (0..3).for_each(|_| r.next_day());
    let a = r.start(&p);
    until("the missed copy", || has_made(&a, &r));
    assert_eq!(r.copies().len(), 2);
    // the shop was closed: the newest copy is up to date, no new one
    r.next_day();
    until("a look at a closed day", || has_made(&a, &r));
    assert!(matches!(first(&a).last, Some(Ok(Outcome::Unchanged { .. }))) && first(&a).done.unwrap().unchanged);
    assert_eq!(r.copies().len(), 2);
    // asked for
    sell(&mut s);
    a.back_up_now();
    until("the copy that was asked for", || r.copies().len() == 3 && !first(&a).running);
    // a lost state file costs one more look, not one more copy
    ends(a);
    std::fs::remove_file(p.dir.join(STATE_FILE)).unwrap();
    let a = r.start(&p);
    until("the look", || has_made(&a, &r));
    assert_eq!(r.copies().len(), 3);
    // no place chosen: nothing
    a.set_plan(Plan::default());
    r.next_day();
    sell(&mut s);
    a_few_looks();
    assert!(r.copies().len() == 3 && a.status().is_empty());
}

#[test]
fn it_does_not_begin_during_a_bill_and_stops_between_two_steps_when_one_begins() {
    let _alone = alone();
    let (p, mut s) = place("auto-sale");
    fatten(&p, 60);
    let r = rig(&p);
    r.sale.store(true, SeqCst);
    let a = r.start(&p);
    a_few_looks();
    assert!(!first(&a).running && r.parts().is_empty());
    r.sale.store(false, SeqCst);
    // catch it halfway
    let part = || r.parts().first().map(|n| r.folder().join(n));
    let size = |f: &Path| std::fs::metadata(f).map_or(0, |m| m.len());
    until("the copy begins", || part().is_some_and(|f| size(&f) > 0) || !r.copies().is_empty());
    r.sale.store(true, SeqCst);
    std::thread::sleep(Duration::from_millis(100));
    if let Some(f) = part().filter(|f| size(f) < 50_000_000) {
        let before = size(&f);
        // bills are saved while it waits
        (0..20).for_each(|_| drop(sell(&mut s)));
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(size(&f), before, "it went on during a bill");
        assert!(first(&a).running && r.copies().is_empty());
        println!("waited at {before} bytes");
    } else {
        println!("the copy was done before the bill began");
    }
    r.sale.store(false, SeqCst);
    until("the copy", || has_made(&a, &r));
    assert_eq!(r.copies().len(), 1);
}

#[test]
fn stopping_during_a_copy_is_quick_and_leaves_no_copy() {
    let _alone = alone();
    let (p, _s) = place("auto-stop");
    fatten(&p, 30);
    let r = rig(&p);
    let asked = AtomicU64::new(0);
    let mut h = r.host(&p);
    // a bill begins right after the start of the copy and never ends
    h.sale = Box::new(move || asked.fetch_add(1, SeqCst) > 0);
    let a = AutoBackup::start(h, r.plan.clone()).unwrap();
    until("it waits in the copy", || !r.parts().is_empty());
    let t = Instant::now();
    assert!(a.stop(Duration::from_secs(5)) && t.elapsed() < Duration::from_secs(2));
    assert_eq!(first(&a).last, Some(Err(BackupFail::Stopped)));
    assert!(r.copies().is_empty() && r.parts().is_empty());
    // still due at the next start
    let a = r.start(&p);
    until("the copy", || has_made(&a, &r));
}

#[test]
fn thirty_good_copies_stay_and_damaged_ones_do_not_count() {
    let _alone = alone();
    let (p, mut s) = place("auto-thirty");
    let r = rig(&p);
    let stop = AtomicBool::new(false);
    let h = r.host(&p);
    let mut go = |n: i64| {
        let bill = sell(&mut s);
        (one(&h, &r.plan.places[0], day(n), &stop).unwrap(), bill)
    };
    let bills: Vec<String> = (0..33).map(|n| go(n).1).collect();
    let all = r.copies();
    assert_eq!(all.len(), MOST);
    // what the list on the screen shows, newest first
    let t = Instant::now();
    let shown = copies(&p.dir, &p.src, &r.folder(), false).unwrap();
    println!("a list of {} copies in {:?}", shown.len(), t.elapsed());
    assert_eq!(shown.len(), MOST);
    for (n, c) in shown.iter().enumerate() {
        let m = c.state.as_ref().unwrap();
        assert_eq!((c.number, &m.last_bill), (33 - n as u64, &Some(bills[32 - n].clone())));
        assert_eq!(c.made, day(32 - n as i64).local_text());
        assert_eq!(c.bytes, std::fs::metadata(&c.file).unwrap().len());
    }
    let good = |n: &String| check(&r.folder().join(n), &p.key()).is_ok();
    // three go bad: they stay, are named, and older good ones are kept in their place
    for n in [3, 10, 29] {
        damage(&r.folder().join(&all[n]));
    }
    let cut = r.folder().join(&all[10]);
    let bytes = std::fs::read(&cut).unwrap();
    std::fs::write(&cut, &bytes[..bytes.len() - 4096]).unwrap();
    let bad = |whole| copies(&p.dir, &p.src, &r.folder(), whole).unwrap().iter().filter(|c| c.state.is_err()).map(|c| c.number).collect::<Vec<_>>();
    // copies 4 to 33 are there. The quick list sees at least the one that is cut off, the slow one all.
    assert!(bad(false).contains(&14));
    assert_eq!(bad(true), [33, 14, 7]);
    for n in 33..36 {
        let Outcome::Made { bad, removed, .. } = go(n).0 else { panic!() };
        assert_eq!(removed, 0, "day {n}: 27 good ones and the new");
        // an old one is only read when one would have to go: each day finds one more
        assert_eq!(bad.len() as i64, n - 32);
    }
    assert_eq!((r.copies().len(), r.copies().iter().filter(|n| good(n)).count()), (33, 30));
    let Outcome::Made { removed: 1, .. } = go(36).0 else { panic!() };
    assert!(!r.copies().contains(&all[0]) && r.copies().iter().filter(|n| good(n)).count() == 30);
}

#[test]
fn a_drive_that_is_missing_is_waited_for_and_one_pulled_out_is_named() {
    let (p, mut s) = place("auto-missing");
    fatten(&p, 4);
    let r = rig(&p);
    let away = p.root.join("away");
    std::fs::rename(&r.usb, &away).unwrap();
    let a = r.start(&p);
    until("it says so", || first(&a).last == Some(Err(BackupFail::NoDrive)));
    assert!(!r.usb.exists(), "no folder is made in the drive's place");
    assert_eq!(first(&a).done, None);
    // back, and the owner presses the button (it would look again within a minute)
    std::fs::rename(&away, &r.usb).unwrap();
    a.back_up_now();
    until("the copy", || has_made(&a, &r));
    ends(a);
    // pulled out during the copy (Windows does not let a folder with open files go)
    if cfg!(unix) {
        sell(&mut s);
        let mut h = r.host(&p);
        let (usb, gone, n) = (r.usb.clone(), away.clone(), AtomicU64::new(0));
        h.sale = Box::new(move || {
            if n.fetch_add(1, SeqCst) == 1 {
                std::fs::rename(&usb, &gone).unwrap();
            }
            false
        });
        let e = one(&h, &r.plan.places[0], day(1), &AtomicBool::new(false));
        assert_eq!(e, Err(BackupFail::NoDrive));
        std::fs::rename(&away, &r.usb).unwrap();
        // the half copy is there and counts for nothing
        assert_eq!((r.parts().len(), r.copies().len()), (1, 1));
        assert!(last_good(&p.dir, &p.src, &r.folder()).unwrap().unwrap().0.ends_with(&r.copies()[0]));
        assert_eq!(copies(&p.dir, &p.src, &r.folder(), false).unwrap().len(), 1);
        one(&r.host(&p), &r.plan.places[0], day(1), &AtomicBool::new(false)).unwrap();
        assert_eq!((r.parts().len(), r.copies().len()), (0, 2));
    }
}

/// Two places in one plan: whichever fails, the other gets its copy every day.
#[test]
fn a_place_that_fails_does_not_keep_the_other_from_its_copy() {
    let (p, mut s) = place("auto-places");
    let r = rig(&p);
    let (second, away) = (p.root.join("second"), p.root.join("away"));
    std::fs::create_dir_all(&second).unwrap();
    let id = usb::choose(&second, &[]).unwrap();
    let plan = Plan { at: 11 * 60, places: vec![r.plan.places[0].clone(), Place::Usb(id)] };
    let both = [r.usb.clone(), second.clone()];
    for missing in 0..2 {
        sell(&mut s);
        r.next_day();
        std::fs::rename(&both[missing], &away).unwrap();
        let mut h = r.host(&p);
        let drives = both.to_vec();
        h.drives = Box::new(move || drives.clone());
        let a = AutoBackup::start(h, plan.clone()).unwrap();
        let today = |n: usize| a.status()[n].done.as_ref().is_some_and(|d| d.unix == r.now.load(SeqCst));
        until("both were tried", || a.status().iter().all(|s| s.last.is_some()));
        assert!(!today(missing) && today(1 - missing));
        assert_eq!(a.status()[missing].last, Some(Err(BackupFail::NoDrive)));
        // each has its own line in the state, and its own next try
        std::fs::rename(&away, &both[missing]).unwrap();
        a.back_up_now();
        until("the other one too", || today(missing));
        ends(a);
    }
    assert_eq!(read_state(&p.dir).len(), 2);
}

#[test]
fn two_tills_share_one_drive() {
    let _alone = alone();
    let (p, mut s) = place("auto-two-a");
    let (q, mut t) = place("auto-two-b");
    let r = rig(&p);
    assert_eq!(Place::Usb(usb::choose(&r.usb, &[]).unwrap()), r.plan.places[0]);
    let (a, b) = (r.start(&p), r.start(&q));
    for _ in 0..MOST + 4 {
        until("both", || has_made(&a, &r) && has_made(&b, &r));
        // the bills first: they must be in the next copy
        sell(&mut s);
        sell(&mut t);
        r.next_day();
    }
    until("both", || has_made(&a, &r) && has_made(&b, &r));
    ends(a);
    ends(b);
    let (mut of_p, mut of_q) = (0, 0);
    for n in r.copies() {
        let n = r.folder().join(n);
        match (check(&n, &p.key()), check(&n, &q.key())) {
            (Ok(_), Err(_)) => of_p += 1,
            (Err(_), Ok(_)) => of_q += 1,
            other => panic!("{n:?}: {other:?}"),
        }
    }
    assert_eq!((of_p, of_q), (MOST, MOST));
    // each till lists its own only
    assert_eq!(copies(&p.dir, &p.src, &r.folder(), true).unwrap().iter().filter(|c| c.state.is_ok()).count(), MOST);
}

/// The Tester's case: the till is closed during the clean-up every evening.
#[test]
fn a_clean_up_that_never_ended_is_done_at_the_next_start() {
    let _alone = alone();
    let (p, mut s) = place("auto-tidy");
    let r = rig(&p);
    let h = r.host(&p);
    for n in 0..45 {
        sell(&mut s);
        // closed as soon as the new copy has its name
        let made = AtomicBool::new(false);
        let see = |step| if step == Step::Renamed { made.store(true, SeqCst) };
        let knobs = Knobs { at: &see, stop: &|| made.load(SeqCst), max_pages: &|| None };
        backup::run(&p.dir, &p.src, &r.folder(), day(n), &knobs).unwrap();
    }
    assert_eq!(r.copies().len(), 45);
    // the next morning: nothing is due, and a bill comes first
    let done = Done { unix: day(44).unix, file: r.copies()[44].clone(), unchanged: false };
    write_state(&p.dir, &State::from([(r.plan.places[0].name(), done)])).unwrap();
    r.now.store(day(44).unix + 60, SeqCst);
    r.sale.store(true, SeqCst);
    let a = AutoBackup::start(h, r.plan.clone()).unwrap();
    a_few_looks();
    assert_eq!(r.copies().len(), 45);
    r.sale.store(false, SeqCst);
    until("the clean-up", || r.copies().len() == MOST && !first(&a).running);
    assert_eq!(first(&a).last, None, "no copy was made");
    ends(a);
    assert_eq!(copies(&p.dir, &p.src, &r.folder(), true).unwrap().iter().map(|c| c.number).collect::<Vec<_>>(), (16..=45).rev().collect::<Vec<_>>());
}

// ---- kills ----

/// What the backup of this process does now, for the child below.
static STEP: Mutex<Option<Step>> = Mutex::new(None);

pub(super) fn note_step(step: Option<Step>) {
    *STEP.lock().unwrap() = step;
}

fn doing() -> String {
    // the name of a step is what was done last
    match *STEP.lock().unwrap() {
        None => "no-backup".into(),
        Some(Step::Copied) => "flushing".into(),
        Some(Step::Flushed) => "reading-back".into(),
        Some(s) => format!("after-{s:?}"),
    }
}

/// Not a test: a till that sells and backs up by its schedule, for the test below to kill.
#[test]
fn child_of_the_autobackup_tests() {
    let Ok(root) = std::env::var("TILL_AUTOBACKUP_DIR").map(PathBuf::from) else { return };
    let from: i64 = std::env::var("TILL_AUTOBACKUP_DAY").unwrap().parse().unwrap();
    let (dir, key) = (root.join("data"), KeySource::TestFile(root.join("data").join("test.key")));
    let mut s = open_till_store(&dir, &key, 0).unwrap();
    let plan = Plan::load(&s);
    let (began, usb) = (Instant::now(), root.join("usb"));
    // a day lasts 20 ms, so a copy is always due
    let clock = move || Stamp::from_unix(day(from).unix + began.elapsed().as_millis() as i64 / 20 * 86_400, 330);
    let host = Host { dir, key, clock: Box::new(clock), drives: Box::new(move || vec![usb.clone()]), sale: Box::new(sale_going_on) };
    let _a = AutoBackup::start(host, plan).unwrap();
    loop {
        note_sale(true);
        std::thread::sleep(Duration::from_millis(1));
        let (t, before) = (Instant::now(), doing());
        let line = format!("\nBILL {} {} at {} ms, backup {before} to {}\n", sell(&mut s), t.elapsed().as_millis(), (t - began).as_millis(), doing());
        note_sale(false);
        let mut o = std::io::stdout();
        let _ = o.write_all(line.as_bytes()).and_then(|()| o.flush());
        std::thread::sleep(Duration::from_millis(8));
    }
}

/// `TILL_KILLS=400` for a long run.
#[test]
fn killed_during_a_scheduled_backup_while_selling() {
    let _alone = alone();
    let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(25usize);
    let (p, mut s) = place("auto-kill");
    let r = rig(&p);
    r.plan.save(&mut s).unwrap();
    fatten(&p, 3);
    // so many that every backup has one to remove
    let mut longest = Duration::from_millis(100);
    for n in 0..MOST as i64 {
        let t = Instant::now();
        sell(&mut s);
        one(&r.host(&p), &r.plan.places[0], day(n - 40), &AtomicBool::new(false)).unwrap();
        longest = longest.max(t.elapsed());
    }
    drop(s);
    let (mut parts, mut over, mut bills, mut before) = (0, 0, 0, MOST);
    let mut saves: Vec<(u64, String)> = Vec::new();
    let mut good = std::collections::HashSet::new();
    for i in 0..kills {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["autobackup::tests::child_of_the_autobackup_tests", "--exact", "--nocapture"])
            .env("TILL_AUTOBACKUP_DIR", &p.root)
            .env("TILL_AUTOBACKUP_DAY", (i * 1000).to_string())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let mut said = Vec::new();
        let mut hear = |line: &str| {
            let mut w = line.trim_end().splitn(4, ' ');
            if let (Some("BILL"), Some(n), Some(ms), Some(what)) = (w.next(), w.next(), w.next(), w.next()) {
                said.push(number(n));
                saves.push((ms.parse().unwrap(), format!("kill {i}, {what}")));
            }
        };
        let mut line = String::new();
        while !line.starts_with("BILL ") {
            line.clear();
            assert!(out.read_line(&mut line).unwrap() > 0, "kill {i}: the till did not start");
        }
        hear(&line);
        // up to four times as long as a backup takes on this disk
        std::thread::sleep(longest * 4 * (i as u32 * 37 % 100) / 100);
        child.kill().unwrap();
        child.wait().unwrap();
        out.lines().map_while(Result::ok).for_each(|l| hear(&l));

        // every bill that was confirmed is there
        let s = open_till_store(&p.dir, &p.src, 0).unwrap_or_else(|e| panic!("kill {i}: {e:?}"));
        let held: i64 = s.conn().query_row("SELECT COUNT(*) FROM bills", [], |r| r.get(0)).unwrap();
        assert!(held >= *said.last().unwrap() && held >= bills, "kill {i}: {held} bills, the till said {:?}", said.last());
        bills = held;
        drop(s);
        // every copy with a real name is whole, never fewer than 30, one more only if killed before the removing
        let there = r.copies();
        for n in &there {
            if good.insert(n.clone()) {
                check(&r.folder().join(n), &p.key()).unwrap_or_else(|e| panic!("kill {i}: {n}: {e:?}"));
            }
        }
        assert!((MOST..=before + 1).contains(&there.len()), "kill {i}: {} copies", there.len());
        before = there.len();
        over += usize::from(there.len() > MOST);
        parts += r.parts().len();
        // the state is whole and never says more than there is
        for d in read_state(&p.dir).values() {
            assert!(d.file <= *there.last().unwrap(), "kill {i}: {d:?}");
        }
    }
    let made: u64 = r.copies().last().unwrap().split('-').nth(3).unwrap().parse().unwrap();
    println!("{kills} kills: {bills} bills, copy number {made}, {} there; {parts} times a .part was left, {over} times more than 30 copies", r.copies().len());
    // the kills did land in backups
    saves.sort();
    println!("saves: median {} ms, 99% {} ms; the slowest:", saves[saves.len() / 2].0, saves[saves.len() * 99 / 100].0);
    saves.iter().rev().take(5).for_each(|(ms, what)| println!("  {ms} ms: {what}"));
    assert!(parts > 0 && made as usize > MOST + kills / 4);
    // and the next start catches up
    r.now.store(day(kills as i64 * 1000 + 100).unix, SeqCst);
    let a = r.start(&p);
    until("the next copy", || has_made(&a, &r));
    assert!(r.parts().is_empty() && r.copies().len() <= MOST);
    assert!(copies(&p.dir, &p.src, &r.folder(), true).unwrap().iter().all(|c| c.state.is_ok()));
}

// ---- a real drive ----

/// A disk image, mounted and taken out like a USB drive.
#[cfg(any(target_os = "macos", windows))]
struct Disk {
    image: PathBuf,
    at: PathBuf,
}

#[cfg(target_os = "macos")]
impl Disk {
    fn hdiutil(args: &[&str]) {
        let o = std::process::Command::new("hdiutil").args(args).output().unwrap();
        assert!(o.status.success(), "{args:?}: {}", String::from_utf8_lossy(&o.stderr));
    }
    fn new(root: &Path, mb: u32) -> Disk {
        let image = root.join("disk.dmg");
        Disk::hdiutil(&["create", "-size", &format!("{mb}m"), "-fs", "ExFAT", "-volname", "TILLTEST", image.to_str().unwrap()]);
        Disk { image, at: PathBuf::new() }
    }
    fn plug_in(&mut self, place: usize, read_only: bool) {
        self.at = self.image.with_file_name(format!("mount{place}"));
        std::fs::create_dir_all(&self.at).unwrap();
        let mut args = vec!["attach", "-nobrowse", "-mountpoint", self.at.to_str().unwrap(), self.image.to_str().unwrap()];
        if read_only {
            args.push("-readonly");
        }
        Disk::hdiutil(&args);
    }
    fn pull_out(&self) {
        Disk::hdiutil(&["detach", "-force", self.at.to_str().unwrap()]);
    }
}

#[cfg(windows)]
impl Disk {
    fn run(script: &Path, text: &str) {
        std::fs::write(script, text).unwrap();
        let o = std::process::Command::new("diskpart").arg("/s").arg(script).output().unwrap();
        assert!(o.status.success(), "{text}: {}", String::from_utf8_lossy(&o.stdout));
    }
    fn diskpart(&self, text: &str) {
        Disk::run(&self.image.with_extension("txt"), &format!("select vdisk file=\"{}\"\r\n{text}\r\n", self.image.display()));
    }
    fn new(root: &Path, mb: u32) -> Disk {
        let d = Disk { image: root.join("disk.vhd"), at: PathBuf::new() };
        Disk::run(&root.join("create.txt"), &format!("create vdisk file=\"{}\" maximum={mb} type=fixed\r\n", d.image.display()));
        d.diskpart("attach vdisk\r\ncreate partition primary\r\nformat fs=exfat quick label=TILLTEST\r\ndetach vdisk");
        d
    }
    /// Not diskpart: a new one can still believe that a disk just attached is not.
    fn powershell(&self, text: &str) -> String {
        let text = format!("$ErrorActionPreference = 'Stop'; $image = '{}'; {text}", self.image.display());
        let o = std::process::Command::new("powershell").args(["-NoProfile", "-Command", &text]).output().unwrap();
        assert!(o.status.success(), "{text}: {}{}", String::from_utf8_lossy(&o.stdout), String::from_utf8_lossy(&o.stderr));
        String::from_utf8_lossy(&o.stdout).trim().to_owned()
    }
    /// Under the letter R, S or T; write-protected, under the one that Windows gives it.
    fn plug_in(&mut self, place: usize, read_only: bool) {
        let part = "$part = Get-DiskImage $image | Get-Disk | Get-Partition | Where-Object Type -ne 'Reserved' | Select-Object -First 1;";
        let letter = if read_only {
            self.powershell(&format!("Mount-DiskImage $image -Access ReadOnly | Out-Null; {part} $part.DriveLetter"))
        } else {
            let letter = ["R", "S", "T"][place];
            self.powershell(&format!("Mount-DiskImage $image -Access ReadWrite | Out-Null; {part} if ($part.DriveLetter -ne '{letter}') {{ $part | Set-Partition -NewDriveLetter {letter} }}"));
            letter.to_owned()
        };
        self.at = PathBuf::from(format!("{letter}:\\"));
        until("the drive", || self.at.is_dir());
    }
    fn pull_out(&self) {
        self.powershell("Dismount-DiskImage $image | Out-Null");
    }
}

/// `cargo test --release -p bookledger-store a_real_drive -- --ignored --nocapture`. On
/// Windows as administrator; uses the letters R, S and T.
#[cfg(any(target_os = "macos", windows))]
#[test]
#[ignore = "mounts a disk image"]
fn a_real_drive_moves_fills_up_is_pulled_out_and_is_write_protected() {
    let (p, mut s) = place("auto-disk");
    fatten(&p, 8);
    let mut d = Disk::new(&p.root, 60);
    d.plug_in(0, false);
    // Windows finds the drive by itself; on macOS only what is under /Volumes is looked at
    let roots = |at: &Path| if cfg!(windows) { usb::drives(&p.dir) } else { vec![at.to_path_buf()] };
    assert!(roots(&d.at).contains(&d.at), "{:?}", roots(&d.at));
    let system = Path::new("C:\\");
    if cfg!(windows) {
        println!("C: is inside the PC: {}; the test drive: {}", usb::inside_the_pc(system), usb::inside_the_pc(&d.at));
    }
    let id = usb::choose(&d.at, &roots(&d.at)).unwrap();
    let to = Place::Usb(id);
    let host = |at: &Path, sale: Box<dyn Fn() -> bool + Send>| {
        let v = roots(at);
        Host { dir: p.dir.clone(), key: p.src.clone(), clock: Box::new(|| day(0)), drives: Box::new(move || v.clone()), sale }
    };
    let go = |at: &Path, n: i64| one(&host(at, Box::new(|| false)), &to, day(n), &AtomicBool::new(false));
    let on = |at: &Path, end: &str| names(&at.join(usb::FOLDER), end);
    go(&d.at, 0).unwrap();

    // out, and in again somewhere else
    d.pull_out();
    let old = d.at.clone();
    assert_eq!(go(&old, 1), Err(BackupFail::NoDrive));
    d.plug_in(1, false);
    sell(&mut s);
    go(&d.at, 1).unwrap();
    assert_eq!(on(&d.at, ".db").len(), 2);

    // write-protected
    d.pull_out();
    d.plug_in(2, true);
    sell(&mut s);
    let e = go(&d.at, 2);
    println!("write-protected: {e:?}, choosing it: {:?}", usb::choose(&d.at, &roots(&d.at)));
    assert_eq!(e, Err(BackupFail::ReadOnly));
    assert_eq!(usb::choose(&d.at, &roots(&d.at)), Err(BackupFail::ReadOnly));
    assert_eq!(on(&d.at, ".db").len(), 2);
    d.pull_out();

    // too small for 30: the oldest goes for the new one
    d.plug_in(0, false);
    let mut gave = 0;
    for n in 3..12 {
        sell(&mut s);
        let Ok(Outcome::Made { made_room, .. }) = go(&d.at, n) else { panic!("day {n}") };
        gave += made_room;
    }
    let kept = on(&d.at, ".db");
    println!("a full drive keeps {} copies, {gave} were given up", kept.len());
    assert!(gave > 2 && kept.len() > 3 && kept.len() + gave == 11 && on(&d.at, ".part").is_empty());
    let whole = |at: &Path, names: &[String]| names.iter().for_each(|n| drop(check(&at.join(usb::FOLDER).join(n), &p.key()).unwrap()));
    whole(&d.at, &kept);

    // room again, and pulled out in the middle of a copy
    sell(&mut s);
    for n in &kept[..2] {
        std::fs::remove_file(d.at.join(usb::FOLDER).join(n)).unwrap();
    }
    let (image, at, looks) = (d.image.clone(), d.at.clone(), AtomicU64::new(0));
    let pull = Box::new(move || {
        if looks.fetch_add(1, SeqCst) == 4 {
            Disk { image: image.clone(), at: at.clone() }.pull_out();
        }
        false
    });
    let e = one(&host(&d.at, pull), &to, day(40), &AtomicBool::new(false));
    println!("pulled out during the copy: {e:?}");
    assert_eq!(e, Err(BackupFail::NoDrive));
    sell(&mut s);
    d.plug_in(1, false);
    println!("plugged in again: {} copies, left over: {:?}", on(&d.at, ".db").len(), on(&d.at, ".part"));
    assert_eq!(on(&d.at, ".db"), kept[2..]);
    whole(&d.at, &kept[2..]);
    go(&d.at, 41).unwrap();
    assert_eq!((on(&d.at, ".db").len(), on(&d.at, ".part").len()), (kept.len() - 1, 0));

    // one copy left and other files on all the rest: that one stays
    let all = on(&d.at, ".db");
    for n in &all[..all.len() - 1] {
        std::fs::remove_file(d.at.join(usb::FOLDER).join(n)).unwrap();
    }
    let mut other = std::fs::File::create(d.at.join("other files")).unwrap();
    while other.write_all(&[1; 65_536]).is_ok() {}
    drop(other);
    sell(&mut s);
    assert_eq!(go(&d.at, 42), Err(BackupFail::Full));
    assert_eq!(on(&d.at, ".db"), all[all.len() - 1..]);
    whole(&d.at, &all[all.len() - 1..]);
    d.pull_out();
}
