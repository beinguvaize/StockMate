//! The daily backup: when a copy is due, where it goes, and what became of it. The till starts
//! it and shows it (`till::backups`).
//!
//! * Each place that copies go to stands alone: its own time of the last copy, its own failure
//!   and next try. A place that fails never keeps the others from their copy.
//! * The plan (the time of day and the places) is a row in the settings of `till.db`:
//!   losing it would stop the backups without a word.
//! * When the last copy was made is in the small file `backup-state` in the data folder, NOT in
//!   `till.db`: a row there would make every day's data "changed" and every closed day a new
//!   copy, and would take the write lock from the cashier. A lost or damaged file costs one
//!   more backup, nothing else.
//! * It runs on its own thread, reads `till.db` through its own connection and never writes to
//!   it. Bills first: it does not begin while a bill is being made, and stops between two
//!   steps of the copy (1 MB), and between two old copies that it reads, while one is.

use crate::backup::{self, BackupFail, Knobs, Moment, Outcome, Step};
use crate::clock::Stamp;
use crate::secure::KeySource;
use crate::store::{StoreError, TillStore};
use crate::usb;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

// ------------------------------------------------------------------------------- the plan

const SETTING: &str = "backup_plan";
/// 9:30 pm, until the owner chooses. A till that is off by then catches up at its next start.
pub const DEFAULT_AT: u32 = 21 * 60 + 30;

/// Where copies go. Google Drive will be a second kind.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Place {
    /// The drive with this mark (`usb::choose`).
    Usb(String),
}

impl Place {
    /// Its name in `backup-state`.
    fn name(&self) -> String {
        match self {
            Place::Usb(id) => format!("usb-{id}"),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plan {
    /// The time of day, in minutes after midnight.
    pub at: u32,
    /// None = no backups.
    pub places: Vec<Place>,
}

impl Default for Plan {
    fn default() -> Self {
        Plan { at: DEFAULT_AT, places: Vec::new() }
    }
}

impl Plan {
    pub fn load(s: &dyn TillStore) -> Plan {
        Plan::parse(&s.local_setting(SETTING).unwrap_or_default())
    }

    pub fn save(&self, s: &mut dyn TillStore) -> Result<(), StoreError> {
        s.save_local_setting(SETTING, &self.text())
    }

    fn text(&self) -> String {
        let mut t = format!("at={}", self.at);
        for Place::Usb(id) in &self.places {
            t += &format!(" usb={id}");
        }
        t
    }

    /// Words it does not know are left out.
    fn parse(text: &str) -> Plan {
        let words = |name: &'static str| text.split(' ').filter_map(move |w| w.strip_prefix(name)?.strip_prefix('='));
        let mut places: Vec<Place> = Vec::new();
        for id in words("usb").filter(|id| usb::is_id(id)) {
            let place = Place::Usb(id.to_owned());
            if !places.contains(&place) {
                places.push(place);
            }
        }
        Plan { at: words("at").next().and_then(|w| w.parse().ok()).filter(|m| *m < 24 * 60).unwrap_or(DEFAULT_AT), places }
    }
}

/// Is a copy due? Yes if none was made since the chosen time last came round: today, or
/// yesterday if it is still to come today. So a till that was off at that time catches up at
/// its next start, once, however many days it was off.
pub fn due(now: &Stamp, at: u32, done: Option<i64>) -> bool {
    let into_the_day = i64::from(now.hour * 3600 + now.minute * 60) + now.unix.rem_euclid(60);
    let mut last_time = now.unix - into_the_day + i64::from(at) * 60;
    if last_time > now.unix {
        last_time -= 86_400;
    }
    // a copy "from the future": the clock ran ahead and was put right
    done.is_none_or(|d| d < last_time || d > now.unix)
}

// ------------------------------------------------------------------------------ the state

pub const STATE_FILE: &str = "backup-state";
pub(crate) const NEW_STATE: &str = "backup-state.new";
const HEADER: &str = "bookledger-backup-state 1";

/// The last time a place held an up-to-date good copy, and that copy's file name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Done {
    pub unix: i64,
    pub file: String,
    /// There was nothing new since `file` was made: no new copy, that one was checked again.
    pub unchanged: bool,
}

/// By place. One that is chosen anew has no line, so a copy is due.
type State = BTreeMap<String, Done>;

/// By place: until when no old copy is given up to make room. An older till ignores these lines.
type Pauses = BTreeMap<String, i64>;

/// Each try to make room may cost one old copy, and in vain if something else takes the room:
/// one a day, also over restarts. The tries themselves go on, so a copy is made as soon as there
/// is room.
const PAUSE: i64 = 24 * 3600;

/// A pause "too far ahead": the clock was set back. It does not count.
fn paused(until: Option<&i64>, now: i64) -> bool {
    until.is_some_and(|u| (1..=PAUSE).contains(&u.saturating_sub(now)))
}

fn read_state(dir: &Path) -> (State, Pauses) {
    let (mut state, mut pauses) = (State::new(), Pauses::new());
    let text = std::fs::read(dir.join(STATE_FILE)).unwrap_or_default();
    let text = String::from_utf8_lossy(&text);
    let mut lines = text.lines();
    if lines.next() != Some(HEADER) {
        return (state, pauses);
    }
    for l in lines {
        match l.split(' ').collect::<Vec<_>>()[..] {
            ["pause", place, until] => drop(until.parse().map(|u| pauses.insert(place.to_owned(), u))),
            [place, unix, what, file] => drop(unix.parse().map(|unix| state.insert(place.to_owned(), Done { unix, file: file.to_owned(), unchanged: what == "unchanged" }))),
            _ => {}
        }
    }
    (state, pauses)
}

fn write_state(dir: &Path, state: &State, pauses: &Pauses) -> std::io::Result<()> {
    use std::io::Write;
    let mut text = format!("{HEADER}\n");
    for (place, d) in state {
        text += &format!("{place} {} {} {}\n", d.unix, if d.unchanged { "unchanged" } else { "made" }, d.file);
    }
    for (place, until) in pauses {
        text += &format!("pause {place} {until}\n");
    }
    let new = dir.join(NEW_STATE);
    let mut f = std::fs::File::create(&new)?;
    f.write_all(text.as_bytes())?;
    f.sync_all()?;
    drop(f);
    std::fs::rename(&new, dir.join(STATE_FILE))
}

// ---------------------------------------------------------------------------- bills first

/// A bill that nobody has touched for this long was left standing: it holds no backup up.
const LEFT_STANDING_MS: u64 = 120_000;

/// When the cashier last touched the bill that is being made. 0 = there is none.
static SALE: AtomicU64 = AtomicU64::new(0);

fn now_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64 + 1
}

/// The screens say after every key whether a bill (or a payment, a return, ...) is going on.
pub fn note_sale(going_on: bool) {
    SALE.store(if going_on { now_ms() } else { 0 }, SeqCst);
}

fn going_on(touched: u64, now: u64) -> bool {
    touched != 0 && now.saturating_sub(touched) < LEFT_STANDING_MS
}

pub fn sale_going_on() -> bool {
    going_on(SALE.load(SeqCst), now_ms())
}

// -------------------------------------------------------------------------- the scheduler

/// How often it looks whether a copy is due.
const LOOK: Duration = Duration::from_millis(200);
/// And whether the bill is done, when a copy waits for that: in a rush the gaps are short.
const GAP: Duration = Duration::from_millis(20);
/// The next try after a failure. A drive that is not there is looked for often: that is cheap.
const SOON: Duration = Duration::from_secs(60);
const LATER: Duration = Duration::from_secs(30 * 60);

fn pause_after(e: &BackupFail) -> Duration {
    match e {
        BackupFail::NoDrive | BackupFail::TwoDrives | BackupFail::Busy => SOON,
        _ => LATER,
    }
}

/// What it needs from the PC.
pub struct Host {
    pub dir: PathBuf,
    pub key: KeySource,
    pub clock: Box<dyn Fn() -> Stamp + Send>,
    pub drives: Box<dyn Fn() -> Vec<PathBuf> + Send>,
    pub sale: Box<dyn Fn() -> bool + Send>,
    /// Makes the drive "full": see `Knobs::max_pages`.
    #[cfg(test)]
    pub full: Box<dyn Fn() -> Option<u32> + Send>,
}

impl Host {
    /// The real clock (minutes east of UTC), drives and sales.
    pub fn new(dir: PathBuf, key: KeySource, offset_minutes: i64) -> Host {
        use crate::clock::{Clock, SystemClock};
        let own = dir.clone();
        Host { dir, key, clock: Box::new(move || SystemClock { offset_minutes }.now()), drives: Box::new(move || usb::drives(&own)), sale: Box::new(sale_going_on), #[cfg(test)] full: Box::new(|| None) }
    }
}

/// The newest copy that is known to be good.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Good {
    pub file: String,
    /// The till's date and time in its name, "2026-12-22 21:30".
    pub made: String,
    /// None: it holds no bill, or it was not read since the till was started.
    pub last_bill: Option<String>,
}

impl Good {
    fn new(file: &str, m: Option<&Moment>) -> Option<Good> {
        Some(Good { file: file.to_owned(), made: backup::made_text(file)?, last_bill: m.and_then(|m| m.last_bill.clone()) })
    }
    fn of(file: &Path, m: &Moment) -> Option<Good> {
        Good::new(file.file_name()?.to_str()?, Some(m))
    }
}

/// How one place stands, for the screens.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Status {
    pub place: Place,
    pub running: bool,
    /// How often something was at the drives and ended. One may begin and end between two looks at
    /// `running`.
    pub ended: u64,
    /// The last good copy, also from before this start.
    pub done: Option<Done>,
    /// The newest good copy there, to show beside a failure ("Full"). Until a try has looked at
    /// the place in this run of the till: the one of `done`. None = there is none.
    pub good: Option<Good>,
    /// How the last try of this run of the till ended.
    pub last: Option<Result<Outcome, BackupFail>>,
    /// When that try began.
    pub tried: Option<i64>,
}

struct Inner {
    plan: Plan,
    /// "Back up now" was pressed, and these have not begun yet.
    asked: Vec<Place>,
    running: Option<Place>,
    runs: u64,
    done: State,
    pauses: Pauses,
    /// As the last try that got that far found it.
    good: BTreeMap<String, Option<Good>>,
    last: BTreeMap<String, (i64, Result<Outcome, BackupFail>)>,
    ended: bool,
}

impl Inner {
    fn end(&mut self) {
        self.running = None;
        self.runs += 1;
    }
}

struct Shared {
    inner: Mutex<Inner>,
    wake: Condvar,
    stop: AtomicBool,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// The running scheduler. Dropping it stops it without waiting.
pub struct AutoBackup(Arc<Shared>);

impl AutoBackup {
    pub fn start(host: Host, plan: Plan) -> std::io::Result<AutoBackup> {
        let (done, pauses) = read_state(&host.dir);
        let inner = Inner { plan, asked: Vec::new(), running: None, runs: 0, done, pauses, good: BTreeMap::new(), last: BTreeMap::new(), ended: false };
        let shared = Arc::new(Shared { inner: Mutex::new(inner), wake: Condvar::new(), stop: AtomicBool::new(false) });
        let mine = shared.clone();
        std::thread::Builder::new().name("till-daily-backup".into()).spawn(move || {
            work(&host, &mine);
            mine.lock().ended = true;
            mine.wake.notify_all();
        })?;
        Ok(AutoBackup(shared))
    }

    /// After the owner changed it (and `Plan::save` kept it).
    pub fn set_plan(&self, plan: Plan) {
        self.0.lock().plan = plan;
        self.0.wake.notify_all();
    }

    /// "Back up now", to every place: due or not, but still not during a bill.
    pub fn back_up_now(&self) {
        let mut i = self.0.lock();
        i.asked = i.plan.places.clone();
        drop(i);
        self.0.wake.notify_all();
    }

    /// One for each place of the plan, in its order.
    pub fn status(&self) -> Vec<Status> {
        let i = self.0.lock();
        let of = |p: &Place| {
            let name = p.name();
            let done = i.done.get(&name).cloned();
            let good = i.good.get(&name).cloned().unwrap_or_else(|| Good::new(&done.as_ref()?.file, None));
            let (tried, last) = i.last.get(&name).cloned().unzip();
            Status { place: p.clone(), running: i.running.as_ref() == Some(p), ended: i.runs, done, good, last, tried }
        };
        i.plan.places.iter().map(of).collect()
    }

    /// For the end of the program. true = it has ended. If not (a drive that hangs), the
    /// program may just end: a copy that is cut off anywhere is never taken for a good one.
    pub fn stop(&self, limit: Duration) -> bool {
        self.0.stop.store(true, SeqCst);
        self.0.wake.notify_all();
        let (inner, _) = self.0.wake.wait_timeout_while(self.0.lock(), limit, |i| !i.ended).unwrap_or_else(|e| e.into_inner());
        inner.ended
    }
}

impl Drop for AutoBackup {
    fn drop(&mut self) {
        self.0.stop.store(true, SeqCst);
        self.0.wake.notify_all();
    }
}

fn work(host: &Host, shared: &Shared) {
    // after a failure: when to try again
    let mut wait: BTreeMap<String, Instant> = BTreeMap::new();
    // the clean-up at the start (`backup::tidy`), by place: None = done, or when to try again
    let mut tidy: BTreeMap<String, Option<Instant>> = BTreeMap::new();
    while !shared.stop.load(SeqCst) {
        let now = (host.clock)();
        let sale = (host.sale)();
        let (next, untidy) = {
            let mut i = shared.lock();
            let turn = |p: &&Place| {
                let held_off = wait.get(&p.name()).is_some_and(|until| Instant::now() < *until);
                i.asked.contains(p) || (!held_off && due(&now, i.plan.at, i.done.get(&p.name()).map(|d| d.unix)))
            };
            let next = i.plan.places.iter().find(turn).cloned();
            if sale && next.is_some() {
                drop(i);
                std::thread::sleep(GAP);
                continue;
            }
            if let Some(p) = &next {
                i.asked.retain(|a| a != p);
                i.running = next.clone();
            }
            // a copy that is due comes first
            let untidy = i.plan.places.iter().find(|p| tidy.get(&p.name()).is_none_or(|t| t.is_some_and(|t| Instant::now() >= t)));
            let untidy = untidy.filter(|_| next.is_none() && !sale).cloned();
            if untidy.is_some() {
                i.running = untidy.clone();
            }
            (next, untidy)
        };
        if let Some(place) = untidy {
            let r = on_place(host, &place, &shared.stop, &Knobs::NONE, |to, knobs| backup::tidy(&host.dir, &host.key, to, (host.clock)(), knobs));
            tidy.insert(place.name(), r.err().map(|e| Instant::now() + pause_after(&e)));
            shared.lock().end();
            continue;
        }
        let Some(place) = next else {
            let i = shared.lock();
            if !shared.stop.load(SeqCst) {
                drop(shared.wake.wait_timeout(i, LOOK));
            }
            continue;
        };
        let name = place.name();
        // kept before the copy goes: a till that is killed right after it must know, too
        let may_give_up = || {
            let (done, mut pauses) = {
                let i = shared.lock();
                (i.done.clone(), i.pauses.clone())
            };
            if paused(pauses.get(&name), now.unix) {
                return false;
            }
            pauses.insert(name.clone(), now.unix + PAUSE);
            let kept = write_state(&host.dir, &done, &pauses).is_ok();
            if kept {
                shared.lock().pauses = pauses;
            }
            kept
        };
        let newest_good = |found: Option<(&Path, &Moment)>| {
            shared.lock().good.insert(name.clone(), found.and_then(|(f, m)| Good::of(f, m)));
        };
        let r = one(host, &place, now, &shared.stop, &Knobs { may_give_up: &may_give_up, newest_good: &newest_good, ..Knobs::NONE });
        wait.remove(&name);
        let mut i = shared.lock();
        match &r {
            Ok(o) => {
                let (file, moment, unchanged) = match o {
                    Outcome::Made { file, moment, .. } => (file, moment, false),
                    Outcome::Unchanged { file, moment } => (file, moment, true),
                };
                i.good.insert(name.clone(), Good::of(file, moment));
                i.pauses.remove(&name);
                let file = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
                i.done.insert(name.clone(), Done { unix: now.unix, file, unchanged });
            }
            // one asked for before the daily time does not hold the daily one back
            Err(e) if due(&now, i.plan.at, i.done.get(&name).map(|d| d.unix)) => {
                wait.insert(name.clone(), Instant::now() + pause_after(e));
            }
            Err(_) => {}
        }
        let state = r.is_ok().then(|| (i.done.clone(), i.pauses.clone()));
        i.end();
        i.last.insert(name, (now.unix, r));
        drop(i);
        if let Some((done, pauses)) = state {
            // not kept: the next start looks once more
            let _ = write_state(&host.dir, &done, &pauses);
        }
    }
}

fn one(host: &Host, place: &Place, now: Stamp, stop: &AtomicBool, asks: &Knobs) -> Result<Outcome, BackupFail> {
    on_place(host, place, stop, asks, |to, knobs| backup::run(&host.dir, &host.key, to, now, knobs))
}

/// Does `job` in the folder of this place, bills first. Of `asks`, what is about old copies.
fn on_place<T>(host: &Host, place: &Place, stop: &AtomicBool, asks: &Knobs, job: impl FnOnce(&Path, &Knobs) -> Result<T, BackupFail>) -> Result<T, BackupFail> {
    let Place::Usb(id) = place;
    let to = usb::find(id, &(host.drives)())?;
    let stopping = || stop.load(SeqCst);
    let at = |step| {
        #[cfg(test)]
        tests::note_step(Some(step));
        while matches!(step, Step::Copying | Step::Looking) && (host.sale)() && !stopping() {
            std::thread::sleep(GAP);
        }
    };
    #[cfg(not(test))]
    let max_pages = || None;
    #[cfg(test)]
    let max_pages = &host.full;
    let knobs = Knobs { at: &at, stop: &stopping, max_pages: &max_pages, may_give_up: asks.may_give_up, newest_good: asks.newest_good };
    // a fault in here must not end the daily backups without a word
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| job(&to, &knobs)))
        .unwrap_or_else(|_| Err(BackupFail::Io("the backup stopped unexpectedly".into())));
    #[cfg(test)]
    tests::note_step(None);
    match r {
        Err(BackupFail::Stopped | BackupFail::Busy | BackupFail::Key(_) | BackupFail::NoTill(_)) | Ok(_) => r,
        // whatever the system called it
        Err(e) => Err(match usb::find(id, &(host.drives)()) {
            Err(BackupFail::NoDrive) => BackupFail::NoDrive,
            _ => e,
        }),
    }
}

#[cfg(test)]
#[path = "autobackup_tests.rs"]
mod tests;
