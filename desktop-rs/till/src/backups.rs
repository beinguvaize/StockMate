//! The daily backup in the till: starts the scheduler (`autobackup`), and does what the backup
//! screen asks for on a thread of its own, so that a slow or hanging drive never holds up the
//! screens: it lists the drives, makes one the backup drive, and reads which copies are on it.

use crate::autobackup::{due, AutoBackup, Host, Place, Plan};
use crate::backup::{self, BackupFail, Copy};
use crate::clock::Stamp;
use crate::secure::KeySource;
use crate::usb::{self, Drive};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

/// How the daily backup stands, for the screens.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BackupView {
    /// The scheduler could not be started: why.
    pub broken: Option<String>,
    pub at: u32,
    /// A place is chosen.
    pub chosen: bool,
    pub running: bool,
    /// How often one ended: see [`crate::autobackup::Status`].
    pub ended: u64,
    /// When there was last a good copy that held everything.
    pub done: Option<i64>,
    /// The last try failed.
    pub fail: Option<BackupFail>,
    /// The newest good copy, "2026-12-22 21:30".
    pub good: Option<String>,
    /// The cashier is told too: a copy is due and could not be made, or none was for 2 days.
    pub alarm: bool,
    /// Midnights since `done`.
    pub days: i64,
    /// The drives to choose from. None = being looked for.
    pub drives: Option<Vec<Drive>>,
    /// None = not read yet.
    pub copies: Option<Look>,
}

/// What is on the backup drive.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Look {
    pub drive: Option<Drive>,
    pub copies: Result<Vec<Copy>, BackupFail>,
}

/// Days on the calendar between two moments.
fn midnights(from: i64, to: i64, offset_minutes: i64) -> i64 {
    let day = |unix: i64| (unix + offset_minutes * 60).div_euclid(86_400);
    (day(to) - day(from)).max(0)
}

/// Is it time to tell the cashier? `fail`: the last try failed, and when it began. Not for a
/// failed "Back up now" on a day that has its copy, also not in the evening before the copy that
/// is due then was tried; and not for what passes by itself.
pub fn alarm(now: &Stamp, at: u32, done: Option<i64>, fail: Option<(i64, &BackupFail)>, offset_minutes: i64) -> bool {
    let missed = match fail {
        None | Some((_, BackupFail::Busy | BackupFail::Stopped)) => false,
        Some((tried, _)) => due(&Stamp::from_unix(tried, offset_minutes), at, done) && due(now, at, done),
    };
    missed || done.is_some_and(|d| midnights(d, now.unix, offset_minutes) >= 2)
}

enum Job {
    Drives,
    Choose(PathBuf),
    Look(String),
}

#[derive(Default)]
struct Seen {
    drives: Option<Vec<Drive>>,
    chosen: Option<Result<String, BackupFail>>,
    look: Option<Look>,
}

pub type Drives = Arc<dyn Fn() -> Vec<PathBuf> + Send + Sync>;

pub struct Backups {
    auto: Result<AutoBackup, String>,
    plan: Mutex<Plan>,
    jobs: Sender<Job>,
    seen: Arc<Mutex<Seen>>,
    offset_minutes: i64,
}

impl Backups {
    /// On the drives of this PC.
    pub fn start(dir: &Path, key: KeySource, plan: Plan, offset_minutes: i64) -> Backups {
        let own = dir.to_path_buf();
        Backups::with_drives(dir, key, plan, offset_minutes, Arc::new(move || usb::drives(&own)))
    }

    pub fn with_drives(dir: &Path, key: KeySource, plan: Plan, offset_minutes: i64, drives: Drives) -> Backups {
        let host = Host::new(dir.to_path_buf(), key, offset_minutes);
        Backups::with_host(host, plan, offset_minutes, drives)
    }

    /// `host`: its clock says when a copy is due. Its drives are `drives`, too.
    pub fn with_host(mut host: Host, plan: Plan, offset_minutes: i64, drives: Drives) -> Backups {
        let (dir, key) = (host.dir.clone(), host.key.clone());
        let of_host = drives.clone();
        host.drives = Box::new(move || of_host());
        let (jobs, work) = channel::<Job>();
        let seen: Arc<Mutex<Seen>> = Arc::default();
        let to = seen.clone();
        let helper = std::thread::Builder::new().name("till-backup-drives".into()).spawn(move || {
            for job in work {
                match job {
                    Job::Drives => {
                        let found = drives().into_iter().filter(|r| !usb::inside_the_pc(r)).map(|r| usb::about(&r)).collect();
                        lock(&to).drives = Some(found);
                    }
                    Job::Choose(root) => {
                        let r = usb::choose(&root, &drives());
                        lock(&to).chosen = Some(r);
                    }
                    Job::Look(id) => {
                        let folder = usb::find(&id, &drives());
                        let drive = folder.as_ref().ok().and_then(|f| f.parent()).map(usb::about);
                        let copies = folder.and_then(|f| backup::copies(&dir, &key, &f, false));
                        lock(&to).look = Some(Look { drive, copies });
                    }
                }
            }
        });
        let auto = helper.and_then(|_| AutoBackup::start(host, plan.clone())).map_err(|e| e.to_string());
        Backups { auto, plan: Mutex::new(plan), jobs, seen, offset_minutes }
    }

    pub fn view(&self, now: &Stamp) -> BackupView {
        let plan = lock(&self.plan).clone();
        let seen = lock(&self.seen);
        let mut v = BackupView { at: plan.at, chosen: !plan.places.is_empty(), drives: seen.drives.clone(), copies: seen.look.clone(), ..Default::default() };
        drop(seen);
        match &self.auto {
            Err(why) => {
                v.broken = Some(why.clone());
                v.alarm = true;
            }
            // one place: choosing another drive takes the place of the first
            Ok(a) => if let Some(s) = a.status().into_iter().next() {
                (v.running, v.ended) = (s.running, s.ended);
                v.done = s.done.map(|d| d.unix);
                v.fail = s.last.and_then(Result::err);
                v.good = s.good.map(|g| g.made);
                v.days = v.done.map_or(0, |d| midnights(d, now.unix, self.offset_minutes));
                v.alarm = alarm(now, plan.at, v.done, s.tried.zip(v.fail.as_ref()), self.offset_minutes);
            },
        }
        v
    }

    pub fn back_up_now(&self) {
        if let Ok(a) = &self.auto {
            a.back_up_now();
        }
    }

    /// Looks for the drives (again).
    pub fn list_drives(&self) {
        lock(&self.seen).drives = None;
        let _ = self.jobs.send(Job::Drives);
    }

    /// Makes the drive at `root` the backup drive; the answer comes in [`Self::chosen`].
    pub fn choose(&self, root: PathBuf) {
        let _ = self.jobs.send(Job::Choose(root));
    }

    /// The plan with the drive that was chosen, once; or why it cannot be used.
    pub fn chosen(&self) -> Option<Result<Plan, BackupFail>> {
        let r = lock(&self.seen).chosen.take()?;
        Some(r.map(|id| Plan { at: lock(&self.plan).at, places: vec![Place::Usb(id)] }))
    }

    /// After the plan was saved. A copy is made at once.
    pub fn set_plan(&self, plan: Plan) {
        *lock(&self.plan) = plan.clone();
        lock(&self.seen).look = None;
        if let Ok(a) = &self.auto {
            a.set_plan(plan);
            a.back_up_now();
        }
    }

    /// Reads (again) which copies are on the drive.
    pub fn look(&self) {
        if let Some(Place::Usb(id)) = lock(&self.plan).places.first() {
            let _ = self.jobs.send(Job::Look(id.clone()));
        }
    }

    /// For the end of the program: see [`AutoBackup::stop`].
    pub fn stop(&self, limit: Duration) -> bool {
        self.auto.as_ref().map_or(true, |a| a.stop(limit))
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;

    const AT: u32 = 21 * 60 + 30;

    fn on(day: u32, hour: u32, minute: u32) -> Stamp {
        Stamp::civil(2026, 12, day, hour, minute, 330)
    }

    #[test]
    fn the_cashier_is_told_when_a_due_copy_fails() {
        let done = Some(on(20, 21, 30).unix);
        let gone = |tried: Stamp| Some((tried.unix, &BackupFail::NoDrive));
        // the evening's copy is there: a failed "Back up now" the next noon is not alarming
        assert!(!alarm(&on(21, 12, 0), AT, done, gone(on(21, 12, 0)), 330));
        assert!(alarm(&on(21, 21, 30), AT, done, gone(on(21, 21, 30)), 330));
        // never a copy, and the first one fails
        assert!(alarm(&on(21, 12, 0), AT, None, gone(on(21, 12, 0)), 330));
        // what passes by itself, and what has not failed yet
        let now = on(21, 21, 30);
        assert!(!alarm(&now, AT, done, Some((now.unix, &BackupFail::Busy)), 330));
        assert!(!alarm(&now, AT, done, Some((now.unix, &BackupFail::Stopped)), 330));
        assert!(!alarm(&now, AT, done, None, 330));
    }

    #[test]
    fn what_failed_before_a_copy_was_due_is_no_alarm_once_it_is() {
        let done = Some(on(20, 21, 30).unix);
        let gone = |tried: Stamp| Some((tried.unix, &BackupFail::NoDrive));
        for tried in [on(21, 12, 0), on(21, 21, 29)] {
            for now in [on(21, 21, 30), on(21, 21, 45), on(21, 23, 59)] {
                assert!(!alarm(&now, AT, done, gone(tried), 330));
            }
            // but two days without a copy are never silent
            assert!(alarm(&on(22, 0, 0), AT, done, gone(tried), 330));
        }
        // missed since the evening: the next evening it does not stop until the next try
        assert!(alarm(&on(21, 21, 30), AT, Some(on(20, 8, 0).unix), gone(on(21, 21, 29)), 330));
        assert!(alarm(&on(21, 21, 30), AT, None, gone(on(21, 21, 29)), 330));
        // the clock ran ahead, the evening's try failed, and the clock was put right
        assert!(!alarm(&on(21, 12, 0), AT, done, gone(on(21, 21, 30)), 330));
    }

    #[test]
    fn two_days_without_a_copy_are_never_silent() {
        let done = Some(on(20, 21, 30).unix);
        assert!(!alarm(&on(21, 23, 59), AT, done, None, 330));
        for fail in [None, Some(&BackupFail::Busy), Some(&BackupFail::Full)] {
            assert!(alarm(&on(22, 0, 0), AT, done, fail.map(|f| (on(21, 21, 30).unix, f)), 330));
        }
    }

    #[test]
    fn days_go_by_the_shops_calendar() {
        // 00:10 in India is still the day before in UTC
        assert_eq!(midnights(on(20, 23, 50).unix, on(21, 0, 10).unix, 330), 1);
        assert_eq!(midnights(on(20, 0, 10).unix, on(20, 23, 50).unix, 330), 0);
        // the clock was set back
        assert_eq!(midnights(on(22, 9, 0).unix, on(20, 9, 0).unix, 330), 0);
    }
}
