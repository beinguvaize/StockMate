//! The print queue: receipts and drawer kicks are drawn and sent on their own thread,
//! one at a time, in order. Saving a bill never waits for (or fails because of) the
//! printer: the bill is on disk before anything is queued.
//!
//! A job that fails is NOT sent again by itself (a printer that lost the connection
//! part-way may already have printed half the slip; sending again unasked could print
//! it twice). The failure is kept with its real reason for the top bar, and the cashier
//! retries with Ctrl+P (receipt) or Ctrl+D (drawer).
//!
//! A printer can also hold a job for ever. When another printer is chosen then, that one gets a
//! thread of its own and the jobs that wait; the old thread keeps only the job it is in.

use crate::money::Currency;
use crate::printer::{self, Look, Settings, Target};
use crate::raster::Typesetter;
use crate::receipt::{Receipt, Words};
use crate::transport::{self, Fault};
use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};

/// What the screens need to know. `seq` changes on every update.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Status {
    pub seq: u64,
    /// Jobs queued, or being sent to the printer that is set now.
    pub pending: usize,
    /// The receipt printer's last failure (cleared by the next job that gets through).
    pub printer: Option<Fault>,
    /// The latest receipt that did not print: Ctrl+P sends it again.
    pub failed: Option<Receipt>,
    /// Earlier receipts that did not print (numbers), newest last: reprint from F9.
    pub missed: Vec<String>,
    /// The drawer's last kick failure (cleared by a kick that gets through).
    pub drawer: Option<Fault>,
    /// Jobs handed to the printer so far (receipts, kicks).
    pub printed: u64,
    pub kicked: u64,
    /// The number (`Spool::test`) of the last test slip that printed.
    pub tested: u64,
}

enum Job {
    Receipt(Box<Receipt>),
    Kick,
    /// A printer test slip (settings dialog), with its number.
    Test(u64, Vec<crate::receipt::Row>),
    /// Any other slip laid out as rows (the shift summary), with its name for the log.
    Slip(&'static str, Vec<crate::receipt::Row>),
}

struct Shared {
    status: Status,
    settings: Settings,
    words: Words,
    waiting: VecDeque<Job>,
    /// One for each printer that has a thread.
    lanes: Vec<Lane>,
    /// The spool is gone: the threads end once nothing waits.
    closed: bool,
}

struct Lane {
    target: Target,
    /// A job is being sent; of a receipt, its number.
    sending: Option<Option<String>>,
}

impl Shared {
    fn lane(&mut self, target: &Target) -> Option<&mut Lane> {
        self.lanes.iter_mut().find(|l| l.target == *target)
    }

    /// Call after every change: the screens look at `seq` only.
    fn changed(&mut self) {
        let sending = self.lanes.iter().any(|l| l.target == self.settings.target && l.sending.is_some());
        self.status.pending = self.waiting.len() + usize::from(sending);
        self.status.seq += 1;
    }
}

type Both = (Mutex<Shared>, Condvar);

fn lock(shared: &Both) -> MutexGuard<'_, Shared> {
    shared.0.lock().unwrap_or_else(|e| e.into_inner())
}

pub struct Spool {
    shared: Arc<Both>,
    currency: Currency,
    tax_label: String,
    tests: u64,
}

impl Drop for Spool {
    fn drop(&mut self) {
        lock(&self.shared).closed = true;
        self.shared.1.notify_all();
    }
}

impl Spool {
    pub fn new(settings: Settings, currency: Currency, tax_label: &str) -> Spool {
        let shared = Shared { status: Status::default(), settings, words: Words::english(), waiting: VecDeque::new(), lanes: vec![], closed: false };
        Spool { shared: Arc::new((Mutex::new(shared), Condvar::new())), currency, tax_label: tax_label.to_string(), tests: 0 }
    }

    fn lock(&self) -> MutexGuard<'_, Shared> {
        lock(&self.shared)
    }

    pub fn status(&self) -> Status {
        self.lock().status.clone()
    }

    pub fn settings(&self) -> Settings {
        self.lock().settings.clone()
    }

    /// New settings apply to the next job. A changed printer clears the old fault, and what still
    /// waits goes to it.
    pub fn set_settings(&self, s: Settings) {
        let mut g = self.lock();
        let old = std::mem::replace(&mut g.settings, s);
        if g.settings.target == old.target {
            return;
        }
        g.status.printer = None;
        g.status.drawer = None;
        // nobody waits for the old printer now. Its receipt may never come: listed until it does
        if let Some(n) = g.lane(&old.target).and_then(|l| l.sending.clone()).flatten() {
            if !g.status.missed.contains(&n) {
                g.status.missed.push(n);
            }
        }
        g.changed();
        self.serve(g);
    }

    /// The receipt's words in the till's language (from the screens' translations).
    pub fn set_words(&self, w: Words) {
        self.lock().words = w;
    }

    pub fn words(&self) -> Words {
        self.lock().words.clone()
    }

    /// Sees to it that somebody takes the jobs that wait.
    fn serve(&self, mut g: MutexGuard<'_, Shared>) {
        let target = g.settings.target.clone();
        if !g.waiting.is_empty() && g.lane(&target).is_none() {
            let (shared, currency, label, to) = (self.shared.clone(), self.currency.clone(), self.tax_label.clone(), target.clone());
            let started = std::thread::Builder::new().name("print".into()).spawn(move || work(&shared, &to, &currency, &label));
            match started {
                Ok(_) => g.lanes.push(Lane { target, sending: None }),
                Err(e) => {
                    // tried again with the next job
                    g.status.printer = Some(Fault { kind: transport::FaultKind::Other, detail: format!("print thread did not start: {e}") });
                    g.changed();
                }
            }
        }
        drop(g);
        self.shared.1.notify_all();
    }

    fn queue(&mut self, job: Job) {
        let mut g = self.lock();
        g.waiting.push_back(job);
        g.changed();
        self.serve(g);
    }

    /// Queues a receipt. Nothing happens when no printer is set.
    pub fn print(&mut self, r: Receipt) -> bool {
        if !self.settings().is_set() {
            return false;
        }
        self.queue(Job::Receipt(Box::new(r)));
        true
    }

    /// Queues a drawer kick (through the receipt printer).
    pub fn kick(&mut self) -> bool {
        if !self.settings().is_set() {
            return false;
        }
        self.queue(Job::Kick);
        true
    }

    /// Queues a test slip (the settings dialog's Print test). Its number, for `Status::tested`.
    pub fn test(&mut self, rows: Vec<crate::receipt::Row>) -> Option<u64> {
        if !self.settings().is_set() {
            return None;
        }
        self.tests += 1;
        self.queue(Job::Test(self.tests, rows));
        Some(self.tests)
    }

    /// Queues a slip that is not a bill (the shift summary). Nothing happens when no
    /// printer is set. A failure shows in the top bar like a test slip's.
    pub fn slip(&mut self, name: &'static str, rows: Vec<crate::receipt::Row>) -> bool {
        if !self.settings().is_set() {
            return false;
        }
        self.queue(Job::Slip(name, rows));
        true
    }

    /// Ctrl+P with a failed receipt waiting: send it again (taken off the failed slot;
    /// it comes back if it fails again).
    pub fn retry_failed(&mut self) -> Option<String> {
        let r = {
            let mut g = self.lock();
            let r = g.status.failed.take();
            if r.is_some() {
                g.status.seq += 1;
            }
            r
        }?;
        let n = r.number.clone();
        self.queue(Job::Receipt(Box::new(r)));
        Some(n)
    }

    /// Waits until the queue is empty (tests, self-test, preview). Max `ms`.
    pub fn wait_idle(&self, ms: u64) -> bool {
        let t = std::time::Instant::now();
        while self.status().pending > 0 {
            if t.elapsed().as_millis() as u64 > ms {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        true
    }
}

/// The thread of one printer: sends what waits for as long as that printer is the one that is set.
fn work(shared: &Both, target: &Target, currency: &Currency, label: &str) {
    let mut ts: Option<Typesetter> = None;
    let mut g = lock(shared);
    loop {
        if g.settings.target != *target || (g.closed && g.waiting.is_empty()) {
            g.lanes.retain(|l| l.target != *target);
            return;
        }
        let Some(job) = g.waiting.pop_front() else {
            g = shared.1.wait(g).unwrap_or_else(|e| e.into_inner());
            continue;
        };
        let number = if let Job::Receipt(r) = &job { Some(r.number.clone()) } else { None };
        if let Some(l) = g.lane(target) {
            l.sending = Some(number);
        }
        let (settings, words) = (g.settings.clone(), g.words.clone());
        drop(g);
        let res = send(&job, &settings, &words, currency, label, &mut ts);
        g = lock(shared);
        if let Some(l) = g.lane(target) {
            l.sending = None;
        }
        if g.settings.target == *target {
            note(&mut g.status, job, res);
        } else {
            note_late(&mut g.status, &job, &res);
        }
        g.changed();
    }
}

fn send(job: &Job, settings: &Settings, words: &Words, currency: &Currency, label: &str, ts: &mut Option<Typesetter>) -> Result<(), Fault> {
    let mut t = transport::open(&settings.target);
    match job {
        Job::Kick => t.send("drawer", &printer::kick(settings.pin)),
        Job::Test(_, rows) => {
            let ts = ts.get_or_insert_with(Typesetter::new);
            t.send("test", &printer::rows_job(rows, settings.paper, settings.mode, ts))
        }
        Job::Slip(name, rows) => {
            let ts = ts.get_or_insert_with(Typesetter::new);
            t.send(name, &printer::rows_job(rows, settings.paper, settings.mode, ts))
        }
        Job::Receipt(r) => {
            let look = Look { words, currency, tax_label: label };
            let ts = ts.get_or_insert_with(Typesetter::new);
            let bytes = printer::receipt_job(r, &look, settings.paper, settings.mode, ts);
            if bytes.is_empty() {
                Err(Fault { kind: transport::FaultKind::Other, detail: "receipt could not be encoded".into() })
            } else {
                t.send(&r.number, &bytes)
            }
        }
    }
}

/// Another printer was chosen meanwhile: what this one says is not about that one.
fn note_late(st: &mut Status, job: &Job, res: &Result<(), Fault>) {
    match (job, res) {
        (Job::Receipt(r), Ok(())) => st.missed.retain(|n| n != &r.number),
        (_, Ok(())) => {}
        (_, Err(f)) => eprintln!("bookledger till: the printer before this one: {f}"),
    }
}

fn note(st: &mut Status, job: Job, res: Result<(), Fault>) {
    match (job, res) {
        (Job::Kick, Ok(())) => {
            st.drawer = None;
            st.kicked += 1;
        }
        (Job::Kick, Err(f)) => {
            eprintln!("bookledger till: drawer did not open: {f}");
            st.drawer = Some(f);
        }
        (Job::Receipt(r), Ok(())) => {
            st.printer = None;
            st.printed += 1;
            // the failed one is either this (done) or older: then it is listed as
            // missed (reprint from F9) and Ctrl+P goes back to "reprint the last bill"
            if let Some(old) = st.failed.take() {
                if old.number != r.number && !st.missed.contains(&old.number) {
                    st.missed.push(old.number);
                }
            }
            st.missed.retain(|n| n != &r.number);
        }
        (Job::Test(n, _), Ok(())) => {
            st.printer = None;
            st.tested = n;
            st.printed += 1;
        }
        (Job::Test(..), Err(f)) => {
            eprintln!("bookledger till: test slip did not print: {f}");
            st.printer = Some(f);
        }
        (Job::Slip(..), Ok(())) => {
            st.printer = None;
            st.printed += 1;
        }
        (Job::Slip(name, _), Err(f)) => {
            eprintln!("bookledger till: {name} did not print: {f}");
            st.printer = Some(f);
        }
        (Job::Receipt(r), Err(f)) => {
            eprintln!("bookledger till: receipt {} did not print: {f}", r.number);
            st.printer = Some(f);
            if let Some(old) = st.failed.take() {
                if old.number != r.number && !st.missed.contains(&old.number) {
                    st.missed.push(old.number);
                }
            }
            st.failed = Some(*r);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fakeprinter::{Behaviour, FakePrinter};
    use crate::money::INR;
    use crate::printer::{Mode, Target};

    fn receipt(n: &str) -> Receipt {
        let mut r = crate::receipt::tests_support::sample();
        r.number = n.into();
        r
    }

    fn spool_to(port: u16, mode: Mode) -> Spool {
        Spool::new(Settings { target: Target::Tcp { host: "127.0.0.1".into(), port }, mode, ..Settings::default() }, INR, "GST")
    }

    #[test]
    fn prints_in_order_and_kicks() {
        let fake = FakePrinter::start(Behaviour::Normal);
        let mut s = spool_to(fake.port(), Mode::Text);
        assert!(s.kick());
        assert!(s.print(receipt("C1/26-27/1")));
        assert!(s.wait_idle(10_000));
        let jobs = fake.wait_jobs(2);
        assert_eq!(jobs.len(), 2);
        assert!(jobs.contains(&printer::DRAWER_KICK_PIN2.to_vec()));
        let slip = jobs.iter().find(|j| j.len() > 5).unwrap();
        assert!(slip.windows(11).any(|w| w == b"C1/26-27/1 "), "bill number printed");
        let st = s.status();
        assert_eq!((st.printed, st.kicked, st.printer.is_none(), st.failed.is_none()), (1, 1, true, true));
    }

    #[test]
    fn a_slip_prints_and_a_failed_one_shows_in_the_top_bar_only() {
        let fake = FakePrinter::start(Behaviour::Normal);
        let mut s = spool_to(fake.port(), Mode::Text);
        let rows = vec![crate::receipt::Row::Center { text: "SHIFT SUMMARY".into(), bold: true, size: crate::receipt::Size::Normal }];
        assert!(s.slip("shift-summary", rows.clone()));
        assert!(s.wait_idle(10_000));
        let jobs = fake.wait_jobs(1);
        assert!(jobs[0].windows(13).any(|w| w == b"SHIFT SUMMARY"), "slip printed");
        assert_eq!((s.status().printed, s.status().printer.is_none()), (1, true));
        // printer gone: the fault shows, but nothing waits for Ctrl+P (it is not a bill)
        let mut down = spool_to(FakePrinter::closed_port(), Mode::Text);
        assert!(down.slip("shift-summary", rows));
        assert!(down.wait_idle(10_000));
        let st = down.status();
        assert!(st.printer.is_some() && st.failed.is_none() && st.missed.is_empty());
        // no printer set: nothing queued
        let mut none = Spool::new(Settings::default(), INR, "GST");
        assert!(!none.slip("shift-summary", vec![]));
    }

    #[test]
    fn printer_down_keeps_the_job_for_ctrl_p_and_never_resends_alone() {
        let port = FakePrinter::closed_port();
        let mut s = spool_to(port, Mode::Raster);
        s.print(receipt("C1/26-27/7"));
        s.kick();
        assert!(s.wait_idle(10_000));
        let st = s.status();
        assert_eq!(st.printer.as_ref().map(|f| f.kind), Some(transport::FaultKind::Unreachable));
        assert_eq!(st.drawer.as_ref().map(|f| f.kind), Some(transport::FaultKind::Unreachable));
        assert_eq!(st.failed.as_ref().map(|r| r.number.as_str()), Some("C1/26-27/7"));
        // the printer comes back on the same port: nothing arrives until asked
        let fake = FakePrinter::start_on(port, Behaviour::Normal).expect("rebind");
        std::thread::sleep(std::time::Duration::from_millis(300));
        assert!(fake.jobs().is_empty(), "no automatic resend");
        assert_eq!(s.retry_failed().as_deref(), Some("C1/26-27/7"));
        assert!(s.wait_idle(10_000));
        let jobs = fake.wait_jobs(1);
        assert_eq!(jobs.len(), 1, "printed once");
        assert_eq!(&jobs[0][..2], &[0x1B, 0x40]);
        assert_eq!(&jobs[0][2..5], &[0x1D, 0x76, 0x30], "raster");
        let st = s.status();
        assert!(st.printer.is_none() && st.failed.is_none(), "{st:?}");
        assert!(s.retry_failed().is_none(), "nothing left to retry");
    }

    #[test]
    fn second_failure_lists_the_first_as_missed() {
        let mut s = spool_to(FakePrinter::closed_port(), Mode::Text);
        s.print(receipt("C1/26-27/1"));
        s.print(receipt("C1/26-27/2"));
        assert!(s.wait_idle(10_000));
        let st = s.status();
        assert_eq!(st.failed.map(|r| r.number), Some("C1/26-27/2".into()));
        assert_eq!(st.missed, vec!["C1/26-27/1".to_string()]);
    }

    #[test]
    fn mid_job_disconnect_is_a_fault_and_retriable() {
        let fake = FakePrinter::start(Behaviour::DropAfter { bytes: 1000 });
        let mut s = spool_to(fake.port(), Mode::Raster);
        let mut r = receipt("C1/26-27/9");
        // a long bill: a big picture, so the hang-up lands mid-job
        for i in 0..400 {
            r.lines.push(crate::receipt::DocLine { name: format!("Item {i}"), qty: 1000, rate: 100, amount: 100 });
        }
        s.print(r);
        assert!(s.wait_idle(20_000));
        let st = s.status();
        assert!(st.printer.is_some(), "{st:?}");
        assert_eq!(st.failed.map(|r| r.number), Some("C1/26-27/9".into()));
    }

    #[test]
    fn a_later_bill_that_prints_lists_the_failed_one_as_missed() {
        let port = FakePrinter::closed_port();
        let mut s = spool_to(port, Mode::Text);
        s.print(receipt("C1/26-27/1"));
        assert!(s.wait_idle(10_000));
        let fake = FakePrinter::start_on(port, Behaviour::Normal).expect("rebind");
        s.print(receipt("C1/26-27/2"));
        assert!(s.wait_idle(10_000));
        let st = s.status();
        assert!(st.printer.is_none() && st.failed.is_none());
        assert_eq!(st.missed, vec!["C1/26-27/1".to_string()]);
        // reprinting it (F9) takes it off the list
        s.print(receipt("C1/26-27/1"));
        assert!(s.wait_idle(10_000));
        assert!(s.status().missed.is_empty());
        assert_eq!(fake.wait_jobs(2).len(), 2);
    }

    #[test]
    fn no_printer_set_queues_nothing() {
        let mut s = Spool::new(Settings::default(), INR, "GST");
        assert!(!s.print(receipt("C1/26-27/1")));
        assert!(!s.kick());
        assert_eq!(s.status().pending, 0);
    }

    /// Takes nothing: the job hangs until the write gives up, after 10 s.
    fn hung(s: &mut Spool) {
        let mut r = receipt("C1/26-27/1");
        for i in 0..400 {
            r.lines.push(crate::receipt::DocLine { name: format!("Item {i}"), qty: 1000, rate: 100, amount: 100 });
        }
        s.print(r);
        let from = std::time::Instant::now();
        while !s.lock().lanes.iter().any(|l| l.sending.is_some()) {
            assert!(from.elapsed().as_secs() < 10, "never sent");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }

    fn rows() -> Vec<crate::receipt::Row> {
        vec![crate::receipt::Row::Center { text: "TEST".into(), bold: true, size: crate::receipt::Size::Normal }]
    }

    #[test]
    fn a_printer_that_hangs_does_not_hold_up_another_one() {
        let jammed = FakePrinter::start(Behaviour::Stall);
        let good = FakePrinter::start(Behaviour::Normal);
        let mut s = spool_to(jammed.port(), Mode::Raster);
        let old = s.settings();
        hung(&mut s);
        s.print(receipt("C1/26-27/2"));
        assert_eq!(s.status().pending, 2);
        let from = std::time::Instant::now();
        s.set_settings(Settings { target: Target::Tcp { host: "127.0.0.1".into(), port: good.port() }, mode: Mode::Text, ..Settings::default() });
        // the one that hangs may never come: listed. The one behind it goes to the new printer
        assert_eq!(s.status().missed, ["C1/26-27/1"]);
        let n = s.test(rows()).unwrap();
        assert!(s.wait_idle(5_000), "held up");
        assert!(from.elapsed().as_secs() < 9, "the jammed one gave up first: nothing is shown by this run");
        let st = s.status();
        assert_eq!((st.tested, st.printed, st.printer.is_none(), st.failed.is_none()), (n, 2, true, true), "{st:?}");
        assert_eq!(good.wait_jobs(2).len(), 2);

        // back to the jammed one: one job at a time there, as before
        s.set_settings(old);
        assert_eq!(s.status().pending, 1);
        s.print(receipt("C1/26-27/3"));
        assert_eq!(s.lock().lanes.iter().filter(|l| l.target == Target::Tcp { host: "127.0.0.1".into(), port: jammed.port() }).count(), 1);
        assert_eq!(s.status().pending, 2);
    }

    #[test]
    fn a_late_answer_of_the_old_printer_is_not_about_the_new_one() {
        let jammed = FakePrinter::start(Behaviour::Stall);
        let good = FakePrinter::start(Behaviour::Normal);
        let mut s = spool_to(jammed.port(), Mode::Raster);
        hung(&mut s);
        s.set_settings(Settings { target: Target::Tcp { host: "127.0.0.1".into(), port: good.port() }, mode: Mode::Text, ..Settings::default() });
        let from = std::time::Instant::now();
        while s.lock().lanes.iter().any(|l| l.sending.is_some()) {
            assert!(from.elapsed().as_secs() < 30, "never gave up");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let st = s.status();
        assert!(st.printer.is_none() && st.failed.is_none(), "{st:?}");
        assert_eq!((st.pending, st.missed), (0, vec!["C1/26-27/1".to_string()]));
    }
}
