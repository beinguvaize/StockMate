//! The daily backup: when a copy is due, where it goes, and what became of it. No screens yet:
//! nothing starts it in the till until the settings screen is there.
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

use crate::backup::{self, BackupFail, Knobs, Outcome, Step};
use crate::clock::Stamp;
use crate::secure::KeySource;
use crate::store::{SqlStore, StoreError};
use crate::usb;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

// ------------------------------------------------------------------------------- the plan

const SETTING: &str = "backup_plan";
/// 22:00, until the owner chooses. A till that is off by then catches up at its next start.
pub const DEFAULT_AT: u32 = 22 * 60;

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
    pub fn load(s: &SqlStore) -> Plan {
        Plan::parse(&s.setting(SETTING).unwrap_or_default())
    }

    pub fn save(&self, s: &mut SqlStore) -> Result<(), StoreError> {
        s.set_setting(SETTING, &self.text())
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
const NEW_STATE: &str = "backup-state.new";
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

fn read_state(dir: &Path) -> State {
    let text = std::fs::read(dir.join(STATE_FILE)).unwrap_or_default();
    let text = String::from_utf8_lossy(&text);
    let mut lines = text.lines();
    if lines.next() != Some(HEADER) {
        return State::new();
    }
    lines
        .filter_map(|l| {
            let [place, unix, what, file] = l.split(' ').collect::<Vec<_>>()[..] else { return None };
            Some((place.to_owned(), Done { unix: unix.parse().ok()?, file: file.to_owned(), unchanged: what == "unchanged" }))
        })
        .collect()
}

fn write_state(dir: &Path, state: &State) -> std::io::Result<()> {
    use std::io::Write;
    let mut text = format!("{HEADER}\n");
    for (place, d) in state {
        text += &format!("{place} {} {} {}\n", d.unix, if d.unchanged { "unchanged" } else { "made" }, d.file);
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
/// Each such try may cost one old copy.
const TOMORROW: Duration = Duration::from_secs(24 * 3600);

fn pause_after(e: &BackupFail) -> Duration {
    match e {
        BackupFail::NoDrive | BackupFail::TwoDrives | BackupFail::Busy => SOON,
        BackupFail::StillFull { .. } => TOMORROW,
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
}

impl Host {
    /// The real clock (minutes east of UTC), drives and sales.
    pub fn new(dir: PathBuf, key: KeySource, offset_minutes: i64) -> Host {
        use crate::clock::{Clock, SystemClock};
        let own = dir.clone();
        Host { dir, key, clock: Box::new(move || SystemClock { offset_minutes }.now()), drives: Box::new(move || usb::drives(&own)), sale: Box::new(sale_going_on) }
    }
}

/// How one place stands, for the screens.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Status {
    pub place: Place,
    pub running: bool,
    /// The last good copy, also from before this start.
    pub done: Option<Done>,
    /// How the last try of this run of the till ended.
    pub last: Option<Result<Outcome, BackupFail>>,
}

struct Inner {
    plan: Plan,
    /// "Back up now" was pressed, and these have not begun yet.
    asked: Vec<Place>,
    running: Option<Place>,
    done: State,
    last: BTreeMap<String, Result<Outcome, BackupFail>>,
    ended: bool,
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
        let done = read_state(&host.dir);
        let inner = Inner { plan, asked: Vec::new(), running: None, done, last: BTreeMap::new(), ended: false };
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
        let of = |p: &Place| Status { place: p.clone(), running: i.running.as_ref() == Some(p), done: i.done.get(&p.name()).cloned(), last: i.last.get(&p.name()).cloned() };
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
            let r = on_place(host, &place, &shared.stop, |to, knobs| backup::tidy(&host.dir, &host.key, to, knobs));
            tidy.insert(place.name(), r.err().map(|e| Instant::now() + pause_after(&e)));
            shared.lock().running = None;
            continue;
        }
        let Some(place) = next else {
            let i = shared.lock();
            if !shared.stop.load(SeqCst) {
                drop(shared.wake.wait_timeout(i, LOOK));
            }
            continue;
        };
        let r = one(host, &place, now, &shared.stop);
        let name = place.name();
        wait.remove(&name);
        let mut i = shared.lock();
        match &r {
            Ok(o) => {
                let (file, unchanged) = match o {
                    Outcome::Made { file, .. } => (file, false),
                    Outcome::Unchanged { file, .. } => (file, true),
                };
                let file = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
                i.done.insert(name.clone(), Done { unix: now.unix, file, unchanged });
            }
            Err(e) => {
                wait.insert(name.clone(), Instant::now() + pause_after(e));
            }
        }
        let state = r.is_ok().then(|| i.done.clone());
        i.running = None;
        i.last.insert(name, r);
        drop(i);
        if let Some(state) = state {
            // not kept: the next start looks once more
            let _ = write_state(&host.dir, &state);
        }
    }
}

fn one(host: &Host, place: &Place, now: Stamp, stop: &AtomicBool) -> Result<Outcome, BackupFail> {
    on_place(host, place, stop, |to, knobs| backup::run(&host.dir, &host.key, to, now, knobs))
}

/// Does `job` in the folder of this place, bills first.
fn on_place<T>(host: &Host, place: &Place, stop: &AtomicBool, job: impl FnOnce(&Path, &Knobs) -> Result<T, BackupFail>) -> Result<T, BackupFail> {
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
    let knobs = Knobs { at: &at, stop: &stopping, max_pages: &|| None };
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
