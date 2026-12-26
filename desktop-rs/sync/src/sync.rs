//! The part of the till that talks to the server, on its own thread.
//!
//! The screens never wait for the network: they save to the local file and call
//! [`SyncHandle::wake`]. This thread has its own connection to the same encrypted file
//! (WAL: the cashier's saves and the sender's marks interleave safely) and its own
//! single-threaded async runtime. Everything it does is one sequence, so there is only
//! ever one request in flight and one token renewal at a time.
//!
//! Round:
//!   1. not signed in -> wait for the sign-in screen;
//!   2. `till_status` (read only: which shop is this login?) -> refuse another shop's
//!      login for this file -> `till_register` (first time) -> keep plan, offline days,
//!      tax mode, server time;
//!   3. send the waiting list, oldest first, one at a time (`outbox`, `wire`, `api`);
//!   4. provisional shift closes again once the list is empty;
//!   5. the spare copy of the database key (`keycopy`), once per program start, when
//!      due; never shown to the cashier and never in the way of the waiting list;
//!   6. pull what changed (`pull`) when due (after linking, then every few minutes);
//!   7. sleep: until woken (new bill, sign-in, "send again"), the next retry (backoff
//!      with jitter after a failure, up to 5 minutes), or the network coming back (a
//!      5-second reachability check of the server while it cannot be reached).
//!
//! What the screens see is [`SyncStatus`], polled twice a second.

use crate::api::{classify, Api, Outcome};
pub use crate::auth::SignInNo;
use crate::auth::{Auth, AuthError, FileSecret, KeyringSecret, SecretStore};
use crate::config::Config;
use crate::link::{self, LinkError};
use crate::faults;
use crate::keycopy;
use crate::outbox;
use crate::people;
use crate::pull::{self, PullError};
use crate::returned::{self, Returned};
use crate::shopcopy::{ShopCopy, Slice};
use crate::secure::{self, KeySource};
use crate::store::SqlStore;
use bookledger_store::sending::LAST_READ;
use bookledger_store::staff::OnlineSignIn;
use crate::wire::{self, parse_ts, Link};
use serde_json::Value;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver, UnboundedSender};

#[path = "takeout.rs"]
mod takeout;
pub use takeout::{NotOut, TakeOut};

/// Where the refresh token lives.
#[derive(Clone, Debug)]
pub enum Secrets {
    /// The OS credential store (the till).
    Os,
    /// TEST ONLY: a file (self-test, chaos test).
    File(PathBuf),
}

/// Timing knobs. The till uses [`Knobs::till`]; tests shrink them.
#[derive(Clone, Debug)]
pub struct Knobs {
    pub timeout: Duration,
    pub backoff_min: Duration,
    pub backoff_max: Duration,
    /// Check in this often when nothing is waiting.
    pub idle: Duration,
    pub pull_every: Duration,
    /// While the server cannot be reached: try to open a connection this often.
    pub reach_every: Duration,
    pub page: usize,
    pub auth_margin: Duration,
    /// Spare key copy: wait this long between tries while the server is not ready.
    pub key_slow: Duration,
    /// Keep a copy of the whole shop on this PC (`shop`). Off in the till: only the full app
    /// has screens for it.
    pub shop_copy: bool,
}

impl Knobs {
    pub fn till() -> Knobs {
        Knobs {
            timeout: Duration::from_secs(20),
            backoff_min: Duration::from_secs(2),
            backoff_max: Duration::from_secs(300),
            idle: Duration::from_secs(60),
            pull_every: Duration::from_secs(300),
            reach_every: Duration::from_secs(5),
            page: 1000,
            auth_margin: Duration::from_secs(60),
            key_slow: Duration::from_secs(30 * 60),
            shop_copy: false,
        }
    }
}

#[derive(Clone, Debug)]
pub struct Spec {
    pub cfg: Config,
    pub dir: PathBuf,
    pub key: KeySource,
    pub secrets: Secrets,
    pub knobs: Knobs,
    /// Minutes east of UTC for the shop's dates.
    pub offset_minutes: i64,
}

pub enum Cmd {
    Wake,
    /// The password lives only in this message and the one request it is sent with.
    SignIn { email: String, password: String },
    /// The owner asks for one refused item (its `seq`), or all of them, to be sent again.
    RetryRefused(Option<i64>),
    /// Read the shop's lists now, not only when they are due.
    ReadNow,
    /// The owner takes this PC out of the shop (`takeout`).
    TakeOut { email: String, password: String },
    /// What has come back on this bill elsewhere (`returned`).
    AskReturned(String),
    Quit,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Phase {
    /// Starting: reading the local file.
    #[default]
    Starting,
    /// No sign-in on this PC: the shop sign-in screen.
    NeedSignIn,
    SigningIn,
    /// Signed in and linked: sending and pulling.
    Linked,
    /// The server ended the sign-in: bills wait until the shop signs in again.
    SignedOut,
    /// Linking was refused for a reason this till will not guess around.
    LinkRefused,
    /// The worker could not start (file or key); the reason is in `error`.
    Failed,
}

impl Phase {
    /// Nothing goes on by itself: somebody of the shop has to sign in.
    pub fn needs_sign_in(self) -> bool {
        matches!(self, Phase::NeedSignIn | Phase::SignedOut | Phase::LinkRefused)
    }
}

#[derive(Clone, Debug, Default)]
pub struct SyncStatus {
    /// Bumped on every change.
    pub seq: u64,
    pub phase: Phase,
    /// The last request got an HTTP answer.
    pub online: bool,
    /// During a send: (sent in this burst, owed when the burst started).
    pub sending: Option<(u32, u32)>,
    /// The last problem, in the server's or the OS's words ("" = none).
    pub error: String,
    /// The sender is paused on a call it cannot fix by sending again (shown as it is).
    pub stopped: String,
    /// "" = none; `sign_in_no` says what kind it is.
    pub sign_in_error: String,
    pub sign_in_no: SignInNo,
    pub link_error: String,
    /// Completed pull rounds in this run, and why the last one was not ("" = it was).
    pub pulls: u64,
    pub pull_problem: String,
    /// Finished rounds of the shop's copy (`shop`) in this run, and what could not be read.
    pub shop_rounds: u64,
    pub shop_problems: Vec<String>,
    /// Why the copy stands still now ("" = it does not). How far it is: `shop::arrivals`.
    pub shop_stopped: String,
    /// It stands still because this PC's disk is full.
    pub shop_disk_full: bool,
    /// How often the list of the shop's people came whole in this run, and why it did not.
    pub people: u64,
    pub people_problem: String,
    /// A login and password that the server found right, last. For PINs (`staff::By::SignedIn`).
    pub signed_in: Option<OnlineSignIn>,
    /// A linked till asks the server whether a login and password are right.
    pub confirming: bool,
    /// Last time the server answered (this PC's clock), 0 = not in this run.
    pub last_ok_unix: i64,
    /// When it tries again by itself after a failure. Not a time of day: the PC's clock may be set
    /// meanwhile, and the wait does not follow it.
    pub next_try: Option<Instant>,
    /// The thread has read the file (the fields below mean something).
    pub ready: bool,
    /// This file is linked to a shop.
    pub linked: bool,
    pub take_out: TakeOut,
    /// The answer to the last `ask_returned`. None: it is still being asked.
    pub returned: Option<Returned>,
}

impl SyncStatus {
    fn not_signed_in(&mut self, e: &AuthError) {
        self.sign_in_error = e.to_string();
        self.sign_in_no = SignInNo::of(e);
    }
}

pub struct SyncHandle {
    tx: UnboundedSender<Cmd>,
    status: Arc<Mutex<SyncStatus>>,
    /// Fired (or dropped) to end the worker at its next await, even mid-round.
    quit: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    /// Disconnects once the thread has dropped its runtime and closed its file.
    done: Mutex<Option<std::sync::mpsc::Receiver<()>>>,
    join: Mutex<Option<std::thread::JoinHandle<()>>>,
}

/// How long closing the till waits for the network thread to let go.
pub const SHUTDOWN_WAIT: Duration = Duration::from_secs(5);

impl SyncHandle {
    pub fn wake(&self) {
        let _ = self.tx.send(Cmd::Wake);
    }
    pub fn sign_in(&self, email: String, password: String) {
        let _ = self.tx.send(Cmd::SignIn { email, password });
    }
    pub fn retry_refused(&self, one: Option<i64>) {
        let _ = self.tx.send(Cmd::RetryRefused(one));
    }
    pub fn take_out(&self, email: String, password: String) {
        // at once: the answer to an earlier question is not the answer to this one
        set(&self.status, |s| s.take_out = TakeOut::Asking);
        let _ = self.tx.send(Cmd::TakeOut { email, password });
    }
    pub fn ask_returned(&self, bill_id: String) {
        // at once: an earlier answer is not the answer to this question
        set(&self.status, |s| s.returned = None);
        let _ = self.tx.send(Cmd::AskReturned(bill_id));
    }
    pub fn read_now(&self) {
        let _ = self.tx.send(Cmd::ReadNow);
    }
    pub fn status(&self) -> SyncStatus {
        self.status.lock().map(|s| s.clone()).unwrap_or_default()
    }
    /// Asks the thread to finish and waits for it (a request in flight is abandoned:
    /// its row is already marked unconfirmed and is sent again next start).
    pub fn stop(self) {
        self.shutdown(Duration::from_secs(3600));
    }

    /// Ends the network thread now and waits up to `limit` for it to be gone. A request
    /// in flight is abandoned at its await (its row stays unconfirmed and goes again,
    /// same id, next start); every local write is a whole transaction, so this is no
    /// worse than the PC losing power. Call before the process exits: exiting with the
    /// thread still inside the database or the network stack can crash in the C
    /// libraries' exit-time cleanup. Returns true once the thread has finished.
    pub fn shutdown(&self, limit: Duration) -> bool {
        if let Some(q) = self.quit.lock().ok().and_then(|mut q| q.take()) {
            let _ = q.send(());
        }
        let _ = self.tx.send(Cmd::Quit);
        let Some(done) = self.done.lock().ok().and_then(|mut d| d.take()) else {
            return true; // already shut down
        };
        match done.recv_timeout(limit) {
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                if let Ok(mut d) = self.done.lock() {
                    *d = Some(done);
                }
                false
            }
            _ => {
                if let Some(j) = self.join.lock().ok().and_then(|mut j| j.take()) {
                    let _ = j.join();
                }
                true
            }
        }
    }
}

impl Drop for SyncHandle {
    fn drop(&mut self) {
        self.shutdown(SHUTDOWN_WAIT);
    }
}

pub fn start(spec: Spec) -> Result<SyncHandle, String> {
    let (tx, rx) = unbounded_channel();
    let status = Arc::new(Mutex::new(SyncStatus::default()));
    let st = status.clone();
    let (quit_tx, quit_rx) = tokio::sync::oneshot::channel::<()>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let join = std::thread::Builder::new()
        .name("till-sync".into())
        .spawn(move || {
            // Declared first, dropped last: after the runtime and the worker's file.
            let _done = done_tx;
            let rt = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(rt) => rt,
                Err(e) => {
                    set(&st, |s| {
                        s.phase = Phase::Failed;
                        s.error = format!("could not start the network thread: {e}");
                    });
                    return;
                }
            };
            // Quit wins over a round in progress (Cmd::Quit alone is only seen between rounds).
            rt.block_on(async {
                tokio::select! {
                    biased;
                    _ = quit_rx => {}
                    _ = Worker::run(spec, rx, st) => {}
                }
            });
            // The worker and its file are gone; do not wait on a DNS lookup still in
            // the blocking pool (it touches neither the database nor OpenSSL).
            rt.shutdown_background();
        })
        .map_err(|e| format!("could not start the network thread: {e}"))?;
    Ok(SyncHandle { tx, status, quit: Mutex::new(Some(quit_tx)), done: Mutex::new(Some(done_rx)), join: Mutex::new(Some(join)) })
}

/// A new fault goes to the log too, once the screens can read the state again.
fn set(st: &Arc<Mutex<SyncStatus>>, f: impl FnOnce(&mut SyncStatus)) {
    let Ok(mut s) = st.lock() else { return };
    let faults_of = |s: &SyncStatus| {
        let named = |what: &str, why: &str| if why.is_empty() { String::new() } else { format!("{what}: {why}") };
        [s.error.clone(), s.sign_in_error.clone(), named("the shop's people", &s.people_problem), named("the shop's data", &s.pull_problem), named("the shop's copy", &s.shop_stopped)]
    };
    let before = faults_of(&s);
    f(&mut s);
    s.seq += 1;
    let now = faults_of(&s);
    drop(s);
    for line in faults::new_ones(&before, &now) {
        log::warn!("network: {line}");
    }
}

fn now_unix() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

pub fn secret_store(dir: &std::path::Path, secrets: &Secrets) -> Result<Box<dyn SecretStore>, String> {
    Ok(match secrets {
        Secrets::Os => Box::new(KeyringSecret(secure::session_entry(dir)?)),
        Secrets::File(p) => Box::new(FileSecret(p.clone())),
    })
}

/// Exponential backoff with jitter (50% to 100% of the step).
struct Backoff {
    min: Duration,
    max: Duration,
    n: u32,
}

impl Backoff {
    fn next(&mut self) -> Duration {
        let step = self.min.saturating_mul(1u32 << self.n.min(16)).min(self.max);
        self.n = self.n.saturating_add(1);
        let r = getrandom::u64().unwrap_or(0x9E37_79B9) % 1000;
        step.mul_f64(0.5 + r as f64 / 2000.0)
    }
    fn reset(&mut self) {
        self.n = 0;
    }
}

enum Burst {
    /// Nothing more to send now.
    Done,
    /// No answer / server busy: try again after a backoff.
    Offline(String),
    /// A call that sending again will not fix: show, retry slowly.
    Stop(String),
    /// The sign-in is gone: wait for the shop to sign in again.
    SignedOut(String),
}

struct Worker {
    spec: Spec,
    store: SqlStore,
    api: Api,
    auth: Auth,
    st: Arc<Mutex<SyncStatus>>,
    link: Link,
    status_done: bool,
    /// See `link::apply_status`: its Ok(false).
    gst_waits: bool,
    /// The change of the shop's settings (`pull::SHOP_ROW_AT`) that the server was asked about.
    asked_at: Option<String>,
    last_pull: Option<Instant>,
    shop: ShopCopy,
    last_shop: Option<Instant>,
    last_people: Option<Instant>,
    /// Something was confirmed or refused in this round: the line works, so the next
    /// try after a failure starts from the shortest wait again.
    progress: bool,
    /// Spare key copy: next try not before this; `key_final` = stop until the next start;
    /// `key_done` = the server confirmed it (stored or `duplicate`) since this start.
    key_next: Option<Instant>,
    key_backoff: Backoff,
    key_final: bool,
    key_done: bool,
    /// This PC is being taken out of the shop: nothing else goes on.
    going: Option<takeout::Going>,
}

impl Worker {
    async fn run(spec: Spec, mut rx: UnboundedReceiver<Cmd>, st: Arc<Mutex<SyncStatus>>) {
        let fail = |st: &Arc<Mutex<SyncStatus>>, e: String| {
            set(st, |s| {
                s.phase = Phase::Failed;
                s.error = e;
            })
        };
        let mut store = match secure::open_till_store(&spec.dir, &spec.key, now_unix()) {
            Ok(s) => s,
            Err(e) => return fail(&st, format!("the network thread could not open the till's file: {e:?}")),
        };
        if let Err(e) = store.let_bills_go_first() {
            return fail(&st, format!("the network thread could not prepare the till's file: {e:?}"));
        }
        let device = match link::device_id(&mut store) {
            Ok(d) => d,
            Err(e) => return fail(&st, e),
        };
        let api = match Api::new(&spec.cfg, &device, spec.knobs.timeout) {
            Ok(a) => a,
            Err(e) => return fail(&st, e),
        };
        let secrets = match secret_store(&spec.dir, &spec.secrets) {
            Ok(s) => s,
            Err(e) => return fail(&st, format!("the credential store failed: {e}")),
        };
        let auth = Auth::new(secrets).with_margin(spec.knobs.auth_margin);
        let tenant = link::linked_tenant(&store).unwrap_or_default();
        let linked = !tenant.is_empty();
        set(&st, |s| {
            s.ready = true;
            s.linked = linked;
        });
        let asked_at = store.setting(pull::SHOP_ROW_AT); // the start asks anyway
        let key_backoff = Backoff { min: spec.knobs.backoff_min, max: spec.knobs.backoff_max, n: 0 };
        let mut w = Worker {
            link: Link { tenant_id: tenant, device_id: device },
            spec,
            store,
            api,
            auth,
            st,
            status_done: false,
            gst_waits: false,
            asked_at,
            last_pull: None,
            shop: ShopCopy::default(),
            last_shop: None,
            last_people: None,
            progress: false,
            key_next: None,
            key_backoff,
            key_final: false,
            key_done: false,
            going: None,
        };
        w.resume_take_out();
        if w.going.as_ref().is_some_and(|g| !g.out) && w.auth.has_session() {
            w.ask_take_out().await;
        }
        let mut backoff = Backoff { min: w.spec.knobs.backoff_min, max: w.spec.knobs.backoff_max, n: 0 };
        loop {
            if w.going.is_some() {
                if w.wait_take_out(&mut rx, &mut backoff).await {
                    return;
                }
                continue;
            }
            // Not signed in: nothing to do but wait for the sign-in screen.
            if !w.auth.has_session() {
                let linked = !w.link.tenant_id.is_empty();
                set(&w.st, |s| {
                    if !matches!(s.phase, Phase::LinkRefused | Phase::SignedOut) {
                        s.phase = if linked { Phase::SignedOut } else { Phase::NeedSignIn };
                    }
                    s.sending = None;
                });
                match rx.recv().await {
                    None | Some(Cmd::Quit) => return,
                    Some(c) => {
                        if w.command(c).await {
                            return;
                        }
                        continue;
                    }
                }
            }
            w.progress = false;
            let outcome = w.round().await;
            if matches!(outcome, Burst::Offline(_)) {
                // not written: the next try does it
                let _ = w.store.clock_says(now_unix());
            }
            if w.progress {
                backoff.reset();
            }
            let delay = match &outcome {
                Burst::Done => {
                    backoff.reset();
                    let until_pull = w.last_pull.map(|t| w.spec.knobs.pull_every.saturating_sub(t.elapsed())).unwrap_or(Duration::ZERO);
                    let until_key = w.key_wait().unwrap_or(Duration::MAX);
                    w.spec.knobs.idle.min(until_pull.min(until_key).max(Duration::from_millis(50))).min(w.shop_wait())
                }
                Burst::Offline(_) => backoff.next(),
                Burst::Stop(_) => w.spec.knobs.backoff_max,
                Burst::SignedOut(_) => continue,
            };
            let next = (!matches!(outcome, Burst::Done)).then(|| Instant::now() + delay);
            if w.st.lock().is_ok_and(|s| s.next_try != next) {
                set(&w.st, |s| s.next_try = next);
            }
            // While the server cannot be reached, look for the network coming back.
            let reach = matches!(outcome, Burst::Offline(_));
            match w.wait(&mut rx, delay, reach).await {
                Some(Cmd::Quit) => return,
                Some(c) => {
                    if matches!(c, Cmd::Wake | Cmd::ReadNow) {
                        backoff.reset();
                    }
                    if w.command(c).await {
                        return;
                    }
                }
                None => {}
            }
        }
    }

    /// Handles a command. Returns true to quit.
    async fn command(&mut self, c: Cmd) -> bool {
        match c {
            Cmd::Quit => return true,
            Cmd::Wake => {}
            Cmd::TakeOut { email, password } => self.take_out(&email, &password).await,
            Cmd::ReadNow => (self.last_pull, self.last_people) = (None, None),
            Cmd::AskReturned(bill_id) => {
                let others = self.returned(&bill_id).await;
                set(&self.st, |s| s.returned = Some(Returned { bill_id, others, ended: true }));
            }
            Cmd::RetryRefused(one) => {
                if let Err(e) = outbox::requeue_refused(self.store.conn(), one) {
                    set(&self.st, |s| s.error = format!("could not mark refused items to send again: {e}"));
                }
            }
            // Linked and signed in: only who it is. Neither a wrong password nor another person's
            // right one changes what the till is signed in as.
            Cmd::SignIn { email, password } if self.status_done && self.auth.has_session() => {
                set(&self.st, |s| {
                    s.confirming = true;
                    s.sign_in_error.clear();
                });
                let r = self.auth.confirm(&self.api, &email, &password).await;
                drop(password);
                set(&self.st, |s| {
                    s.confirming = false;
                    match &r {
                        Ok(who) => s.signed_in = Some(OnlineSignIn::just_now(&who.user_id)),
                        Err(e) => s.not_signed_in(e),
                    }
                });
                // somebody the shop added today
                self.last_people = None;
            }
            Cmd::SignIn { email, password } => {
                set(&self.st, |s| {
                    s.phase = Phase::SigningIn;
                    s.sign_in_error.clear();
                    s.link_error.clear();
                });
                let r = self.auth.sign_in(&self.api, &email, &password).await;
                drop(password);
                match r {
                    Ok(who) => {
                        // linked (or refused) by the next round's till_status / till_register
                        self.status_done = false;
                        set(&self.st, |s| {
                            s.phase = Phase::SigningIn;
                            s.online = true;
                            s.error.clear();
                            s.signed_in = Some(OnlineSignIn::just_now(&who.user_id));
                        });
                    }
                    Err(e) => {
                        let linked = !self.link.tenant_id.is_empty();
                        set(&self.st, |s| {
                            s.phase = if linked { Phase::SignedOut } else { Phase::NeedSignIn };
                            s.not_signed_in(&e);
                            s.online = !matches!(e, AuthError::Transport(_));
                        });
                    }
                }
            }
        }
        false
    }

    /// Sleeps up to `delay`; returns a command if one came. With `reach`, tries to open
    /// a connection to the server every few seconds and returns early once it can.
    async fn wait(&self, rx: &mut UnboundedReceiver<Cmd>, delay: Duration, reach: bool) -> Option<Cmd> {
        let end = Instant::now() + delay;
        loop {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return None;
            }
            let step = if reach { left.min(self.spec.knobs.reach_every) } else { left };
            tokio::select! {
                c = rx.recv() => return Some(c.unwrap_or(Cmd::Quit)),
                _ = tokio::time::sleep(step) => {}
            }
            if reach && Instant::now() < end && self.reachable().await {
                return None;
            }
        }
    }

    /// Can a connection to the server be opened at all? (The network came back.)
    async fn reachable(&self) -> bool {
        let url = &self.spec.cfg.url;
        let rest = url.split("://").nth(1).unwrap_or("");
        let host = rest.split('/').next().unwrap_or("");
        let addr = if host.contains(':') && !host.ends_with(']') { host.to_string() } else if url.starts_with("https") { format!("{host}:443") } else { format!("{host}:80") };
        matches!(tokio::time::timeout(Duration::from_secs(2), tokio::net::TcpStream::connect(addr)).await, Ok(Ok(_)))
    }

    fn touch(&mut self, server_time: Option<i64>) {
        let now = now_unix();
        // an answer without the server's time is no contact that counts: the next one has it
        if let Some(t) = server_time {
            if let Err(e) = self.store.server_time_is(t, now) {
                // the next contact does it; until then new bills may stay stopped
                set(&self.st, |s| s.error = format!("the server's time could not be written down: {e}"));
            }
        }
        set(&self.st, |s| {
            s.online = true;
            s.last_ok_unix = now;
        });
    }

    async fn token(&mut self) -> Result<String, Burst> {
        match self.auth.token(&self.api).await {
            Ok(t) => Ok(t),
            Err(AuthError::Transport(w)) => Err(Burst::Offline(w)),
            Err(AuthError::Store(w)) => Err(Burst::Stop(format!("the credential store failed: {w}"))),
            Err(e) => {
                // The server ended the sign-in: forget it; bills stay on this PC.
                let _ = self.auth.forget().await;
                let why = e.to_string();
                set(&self.st, |s| {
                    s.phase = Phase::SignedOut;
                    s.not_signed_in(&e);
                });
                Err(Burst::SignedOut(why))
            }
        }
    }

    /// None: not asked. No answer, or a part of one, is no fault of the sending, so nothing else changes.
    async fn returned(&mut self, bill_id: &str) -> Option<crate::store::Elsewhere> {
        if self.link.tenant_id.is_empty() || !self.auth.has_session() {
            return None;
        }
        let st = self.st.clone();
        let tell = |e: &crate::store::Elsewhere| set(&st, |s| s.returned = Some(Returned { bill_id: bill_id.into(), others: Some(e.clone()), ended: false }));
        let so_far = returned::SoFar::new(&tell);
        let ask = async {
            let Ok(token) = self.auth.token(&self.api).await else { return };
            if let Err(e) = returned::ask(&self.api, &token, &mut self.store, &self.link.tenant_id, bill_id, &so_far).await {
                log::warn!("what came back on a bill was not read: {e:?}");
            }
        };
        if tokio::time::timeout(returned::WAIT, ask).await.is_err() {
            log::warn!("a bill was not checked in time");
        }
        Some(so_far.all())
    }

    /// Status, and the first registration (contract s4).
    async fn link(&mut self) -> Result<(), Burst> {
        let token = self.token().await?;
        let body = format!("{{\"p_device_id\":{}}}", wire::js(&self.link.device_id));
        let v = self.rpc_json(&token, "till_status", &body).await.map_err(|b| self.link_stop(b))?;
        if let Some(b) = self.taken_out_by_now(&token, &v).await {
            return Err(b);
        }
        match self.apply_link(&token, &v).await {
            Ok(()) => {}
            Err(Ok(b)) => return Err(self.link_stop(b)),
            Err(Err(e)) => return Err(self.link_refused(e).await),
        }
        self.status_done = true;
        set(&self.st, |s| {
            s.phase = Phase::Linked;
            s.linked = true;
            s.link_error.clear();
        });
        Ok(())
    }

    /// Err(Ok(burst)): a call failed; Err(Err(link error)): this file refuses the link.
    async fn apply_link(&mut self, token: &str, v: &Value) -> Result<(), Result<Burst, LinkError>> {
        let status = link::parse_status(v).map_err(Err)?;
        link::check_tenant(&self.store, &status.tenant_id).map_err(Err)?;
        let registered = self.store.setting("till_prefix").map(|p| !p.is_empty()).unwrap_or(false) && !self.link.tenant_id.is_empty();
        let device_known = v.pointer("/device/prefix").and_then(Value::as_str).map(|p| !p.is_empty()).unwrap_or(false);
        if !registered || !device_known {
            let label = self.store.setting("till_label").filter(|l| !l.is_empty());
            let body = format!("{{\"p_device_id\":{},\"p_label\":{}}}", wire::js(&self.link.device_id), label.as_deref().map(wire::js).unwrap_or_else(|| "null".into()));
            let r = self.rpc_json(token, "till_register", &body).await.map_err(Ok)?;
            let reg = link::parse_register(&r).map_err(Err)?;
            link::apply_register(&mut self.store, &reg).map_err(Err)?;
            self.link.tenant_id = reg.tenant_id.clone();
            self.last_pull = None; // first link: read everything now
            self.last_shop = None;
            self.last_people = None;
        }
        self.gst_waits = !link::apply_status(&mut self.store, &status, now_unix()).map_err(Err)?;
        self.touch(status.server_time);
        Ok(())
    }

    /// A call during linking failed. Before the first link, a refusal the till cannot
    /// fix (Access denied, DEVICE_LIMIT ...) is shown on the sign-in screen.
    fn link_stop(&self, b: Burst) -> Burst {
        if let (Burst::Stop(why), true) = (&b, self.link.tenant_id.is_empty()) {
            let why = why.clone();
            set(&self.st, |s| {
                s.phase = Phase::LinkRefused;
                s.link_error = why;
            });
        }
        b
    }

    async fn link_refused(&mut self, e: LinkError) -> Burst {
        let why = e.to_string();
        if matches!(e, LinkError::OtherShop) {
            // Never keep another shop's sign-in on this file: nothing is sent under it.
            if let Err(x) = self.auth.forget().await {
                set(&self.st, |s| s.error = format!("could not forget the other shop's sign-in: {x}"));
            }
        }
        set(&self.st, |s| {
            s.phase = Phase::LinkRefused;
            s.link_error = why.clone();
        });
        Burst::Stop(why)
    }

    async fn rpc_json(&mut self, token: &str, func: &str, body: &str) -> Result<Value, Burst> {
        let reply = self.api.rpc(token, func, body).await;
        match classify_plain(&reply) {
            Ok(v) => Ok(v),
            Err(Outcome::Auth(_)) => {
                self.auth.expire(token).await;
                Err(Burst::Offline(format!("{func}: the sign-in was not accepted; renewing")))
            }
            Err(Outcome::Stop(w)) => Err(Burst::Stop(format!("{func}: {w}"))),
            Err(Outcome::Retry(w)) | Err(Outcome::NeverLeft(w)) => {
                set(&self.st, |s| s.online = matches!(reply, crate::api::Reply::Http(..)));
                Err(Burst::Offline(format!("{func}: {w}")))
            }
            Err(_) => Err(Burst::Stop(format!("{func}: an answer that does not fit the question"))),
        }
    }

    async fn round(&mut self) -> Burst {
        if !self.status_done {
            if let Err(b) = self.link().await {
                return self.note(b);
            }
        }
        if self.link.tenant_id.is_empty() {
            return self.note(Burst::Stop("not linked to a shop".into()));
        }
        let b = self.send_burst().await;
        if !matches!(b, Burst::Done) {
            return self.note(b);
        }
        // Provisional shift closes: once more, now that nothing else is owed.
        if let Ok(rows) = outbox::rechecks(self.store.conn()) {
            for r in rows {
                let b = self.send_row(&r).await;
                if !matches!(b, Burst::Done) {
                    return self.note(b);
                }
            }
        }
        self.key_copy().await;
        if self.last_people.is_none_or(|t| t.elapsed() >= self.spec.knobs.pull_every) {
            if let Err(b) = self.people().await {
                return self.note(b);
            }
        }
        let due = self.last_pull.map(|t| t.elapsed() >= self.spec.knobs.pull_every).unwrap_or(true);
        if due {
            match self.pull().await {
                Ok(()) => {}
                Err(b) => return self.note(b),
            }
        }
        if self.shop_wait().is_zero() {
            if let Err(b) = self.shop_slice().await {
                return self.note(b);
            }
        }
        set(&self.st, |s| {
            s.stopped.clear();
            s.error.clear();
        });
        Burst::Done
    }

    fn note(&self, b: Burst) -> Burst {
        set(&self.st, |s| {
            s.sending = None;
            match &b {
                Burst::Offline(w) => s.error = w.clone(),
                Burst::Stop(w) => {
                    s.stopped = w.clone();
                    s.error = w.clone();
                }
                Burst::SignedOut(w) => s.error = w.clone(),
                Burst::Done => {}
            }
        });
        b
    }

    async fn people(&mut self) -> Result<(), Burst> {
        let token = self.token().await?;
        let tenant = self.link.tenant_id.clone();
        let at = crate::clock::Stamp::from_unix(now_unix(), self.spec.offset_minutes);
        let r = people::read(&self.api, &token, &mut self.store, &tenant, at).await;
        match r {
            Err(PullError::Auth(w)) => {
                self.auth.expire(&token).await;
                Err(Burst::Offline(format!("reading the shop's people: {w}")))
            }
            Err(PullError::Transport(w)) => Err(Burst::Offline(format!("reading the shop's people: {w}"))),
            // those who are here go on; asked again at the next pull
            r => {
                self.last_people = Some(Instant::now());
                set(&self.st, |s| {
                    s.people += u64::from(r.is_ok());
                    s.people_problem = r.as_ref().err().map(PullError::to_string).unwrap_or_default();
                });
                Ok(())
            }
        }
    }

    async fn pull(&mut self) -> Result<(), Burst> {
        let token = self.token().await?;
        let tenant = self.link.tenant_id.clone();
        match pull::pull(&self.api, &token, &mut self.store, &tenant, self.spec.knobs.page).await {
            Ok(rep) => {
                self.last_pull = Some(Instant::now());
                self.touch(rep.server_now);
                if let Some(line) = faults::not_read(&rep.skipped) {
                    log::warn!("network: {line}");
                }
                if let Err(e) = self.store.set_setting(LAST_READ, &now_unix().to_string()) {
                    // only the sync centre's "Latest data"; the next pull writes it
                    set(&self.st, |s| s.error = format!("the time of the shop's data could not be written down: {e:?}"));
                }
                set(&self.st, |s| {
                    s.pulls += 1;
                    s.pull_problem.clear();
                });
                self.look_at_shop_row(self.gst_waits).await
            }
            Err(PullError::Auth(w)) => {
                self.auth.expire(&token).await;
                Err(Burst::Offline(format!("reading the shop's data: {w}")))
            }
            Err(PullError::Transport(w)) => Err(Burst::Offline(format!("reading the shop's data: {w}"))),
            Err(w @ (PullError::Other(_) | PullError::DiskFull)) => {
                // Not a reason to stop sending: try again at the next pull.
                self.last_pull = Some(Instant::now());
                set(&self.st, |s| s.pull_problem = w.to_string());
                self.look_at_shop_row(false).await // it is the first that is read
            }
        }
    }

    /// The shop's settings changed: its GST way may have, and that is `till_status`'s word.
    async fn look_at_shop_row(&mut self, also: bool) -> Result<(), Burst> {
        let at = self.store.setting(pull::SHOP_ROW_AT);
        if also || at != self.asked_at {
            self.asked_at = at;
            self.status_done = false; // asked in the next round if it fails now
            self.link().await?;
        }
        Ok(())
    }

    /// How long until the shop's copy goes on. Zero in the middle of it: the round begins again
    /// after every slice, so a bill that waits is sent first.
    fn shop_wait(&self) -> Duration {
        if !self.spec.knobs.shop_copy {
            return Duration::MAX;
        }
        self.last_shop.map_or(Duration::ZERO, |t| self.spec.knobs.pull_every.saturating_sub(t.elapsed()))
    }

    async fn shop_slice(&mut self) -> Result<(), Burst> {
        let token = self.token().await?;
        let tenant = self.link.tenant_id.clone();
        let r = self.shop.slice(&self.api, &token, &mut self.store, &tenant, self.spec.knobs.page, self.spec.offset_minutes).await;
        self.shop_stop(r.as_ref().err());
        match r {
            Ok(Slice::More) => Ok(()),
            Ok(Slice::Done { problems, failed }) => {
                self.last_shop = Some(Instant::now());
                if let Some(line) = faults::not_read(&failed) {
                    log::warn!("network: {line}");
                }
                set(&self.st, |s| {
                    s.shop_rounds += 1;
                    s.shop_problems = problems;
                });
                Ok(())
            }
            Err(PullError::Auth(w)) => {
                self.auth.expire(&token).await;
                Err(Burst::Offline(format!("reading the shop's data: {w}")))
            }
            Err(PullError::Transport(w)) => Err(Burst::Offline(format!("reading the shop's data: {w}"))),
            Err(PullError::Other(_) | PullError::DiskFull) => {
                // not a reason to stop sending
                self.last_shop = Some(Instant::now());
                Ok(())
            }
        }
    }

    /// Says why the copy stands still, or that it goes on.
    fn shop_stop(&self, why: Option<&PullError>) {
        let (text, full) = (why.map(PullError::to_string).unwrap_or_default(), matches!(why, Some(PullError::DiskFull)));
        if self.st.lock().is_ok_and(|s| s.shop_stopped != text || s.shop_disk_full != full) {
            set(&self.st, |s| (s.shop_stopped, s.shop_disk_full) = (text, full));
        }
    }

    fn key_pending(&self) -> bool {
        // Once per program start (docs/till-key-escrow.md): a rotation of the server's
        // wrapping key re-wraps this till's key at the next start, even if it was
        // deposited before. The record on this PC is for --status only.
        !self.key_final && !self.key_done && !self.link.tenant_id.is_empty()
    }

    /// How long until the spare key copy is due (None = nothing to do).
    fn key_wait(&self) -> Option<Duration> {
        if !self.key_pending() {
            return None;
        }
        Some(self.key_next.map(|t| t.saturating_duration_since(Instant::now())).unwrap_or(Duration::ZERO))
    }

    fn key_state(&mut self, v: &str) {
        if let Err(e) = self.store.set_setting(keycopy::STATE, v) {
            // the state line of --status only; the next try writes it again
            set(&self.st, |s| s.error = format!("recording the spare key copy state on this PC failed: {e}"));
        }
    }

    /// The spare copy of the database key (keycopy.rs): one try when due. Never returns
    /// a failure to the round: billing and the waiting list do not wait for it.
    async fn key_copy(&mut self) {
        if self.key_wait() != Some(Duration::ZERO) {
            return;
        }
        let token = match self.auth.token(&self.api).await {
            Ok(t) => t,
            Err(e) => {
                let why = format!("sign-in: {e}");
                self.key_state(&format!("retry: {why}"));
                self.key_next = Some(Instant::now() + self.key_backoff.next());
                return;
            }
        };
        let key = match secure::database_key(&self.spec.dir, &self.spec.key) {
            Ok(k) => k,
            Err(why) => {
                self.key_state(&format!("refused: {why}"));
                self.key_final = true;
                return;
            }
        };
        let reply = match keycopy::send(&self.api, &self.spec.cfg, &token, &self.link.device_id, key).await {
            Ok(r) => r,
            Err(why) => {
                self.key_state(&format!("refused: {why}"));
                self.key_final = true;
                return;
            }
        };
        match keycopy::classify(&reply) {
            keycopy::Deposit::Done { version, .. } => {
                let now = now_unix();
                let r = self.store.set_setting(keycopy::DONE_VERSION, &version.to_string()).and_then(|_| self.store.set_setting(keycopy::DONE_UNIX, &now.to_string()));
                match r {
                    Ok(()) => {
                        self.key_state("");
                        self.key_backoff.reset();
                        self.key_done = true;
                    }
                    Err(e) => {
                        // the server holds it; recording failed: ask again (it answers duplicate)
                        self.key_state(&format!("retry: recording it on this PC failed: {e}"));
                        self.key_next = Some(Instant::now() + self.key_backoff.next());
                    }
                }
            }
            keycopy::Deposit::NotReady => {
                self.key_state("not_ready");
                self.key_next = Some(Instant::now() + self.spec.knobs.key_slow);
            }
            keycopy::Deposit::Retry(why) => {
                self.key_state(&format!("retry: {why}"));
                self.key_next = Some(Instant::now() + self.key_backoff.next());
            }
            keycopy::Deposit::Auth => {
                self.auth.expire(&token).await;
                self.key_state("retry: the sign-in was not accepted; renewing");
                self.key_next = Some(Instant::now() + self.key_backoff.next());
            }
            keycopy::Deposit::Final(why) => {
                self.key_state(&format!("refused: {why}"));
                self.key_final = true;
            }
        }
    }

    async fn send_burst(&mut self) -> Burst {
        let owed = |c: &rusqlite::Connection| -> u32 {
            c.query_row("SELECT COUNT(*) FROM outbox WHERE state IN ('waiting','unconfirmed')", [], |r| r.get::<_, i64>(0)).unwrap_or(0) as u32
        };
        let total = owed(self.store.conn()) - outbox::held_count(self.store.conn()).unwrap_or(0) as u32;
        let mut sent = 0u32;
        loop {
            let row = match outbox::next(self.store.conn()) {
                Ok(Some(r)) => r,
                Ok(None) => {
                    set(&self.st, |s| s.sending = None);
                    return Burst::Done;
                }
                Err(e) => return Burst::Stop(format!("reading the waiting list: {e}")),
            };
            set(&self.st, |s| s.sending = Some((sent, total.max(sent + 1))));
            let r = self.send_row(&row).await;
            self.store.fold_in_when_long();
            match r {
                Burst::Done => {
                    sent += 1;
                    self.progress = true;
                }
                other => return other,
            }
        }
    }

    /// Sends one row and records the outcome. Done = recorded as confirmed or refused.
    async fn send_row(&mut self, row: &outbox::OutRow) -> Burst {
        let call = match wire::call_for(self.store.conn(), &self.link, row) {
            Ok(c) => c,
            Err(why) => {
                let _ = outbox::note_error(self.store.conn(), row.seq, &why);
                return Burst::Stop(why);
            }
        };
        for _ in 0..3 {
            let token = match self.token().await {
                Ok(t) => t,
                Err(b) => return b,
            };
            // Write-ahead: from here on this row may be on the server.
            if let Err(e) = outbox::mark_sending(self.store.conn(), row.seq, call.body()) {
                return Burst::Stop(format!("marking a bill as sent failed on this PC: {e}"));
            }
            let reply = self.api.waiting_call(&token, &call).await;
            let c = self.store.conn();
            let res = match classify(&reply) {
                Outcome::Confirmed { body, .. } => {
                    let recheck = row.kind == "shift_close" && body.get("provisional").and_then(Value::as_bool) == Some(true);
                    let st = body.get("server_time").and_then(Value::as_str).and_then(parse_ts);
                    let r = outbox::mark_confirmed(c, row.seq, &body.to_string(), now_unix(), recheck);
                    self.touch(st);
                    r.map(|_| Burst::Done)
                }
                Outcome::Refused { code, message, body } => {
                    let st = body.get("server_time").and_then(Value::as_str).and_then(parse_ts);
                    log::warn!("network: {}", faults::refused(&row.kind, &code));
                    let r = outbox::mark_refused(c, row.seq, &code, &message, &body.to_string(), now_unix());
                    self.touch(st);
                    if r.is_ok() && code == "TILL_DEVICE_UNKNOWN" {
                        // taken out of the shop since the start? Then nothing more is sent
                        if let Err(b) = self.link().await {
                            return b;
                        }
                    }
                    r.map(|_| Burst::Done)
                }
                Outcome::Retry(why) => {
                    let http = matches!(reply, crate::api::Reply::Http(..));
                    set(&self.st, |s| s.online = http);
                    outbox::note_error(c, row.seq, &why).map(|_| Burst::Offline(why))
                }
                Outcome::NeverLeft(why) => {
                    set(&self.st, |s| s.online = false);
                    outbox::mark_not_sent(c, row.seq, &why).map(|_| Burst::Offline(why))
                }
                Outcome::Auth(why) => {
                    // Refused before it ran: not on the server. Renew and send again.
                    let r = outbox::mark_not_sent(c, row.seq, &why);
                    self.auth.expire(&token).await;
                    if let Err(e) = r {
                        return Burst::Stop(format!("the waiting list on this PC: {e}"));
                    }
                    continue;
                }
                Outcome::Stop(why) => outbox::note_error(c, row.seq, &why).map(|_| Burst::Stop(why)),
            };
            return res.unwrap_or_else(|e| Burst::Stop(format!("recording the server's answer on this PC failed: {e}")));
        }
        Burst::Offline("the server did not accept the sign-in three times in a row".into())
    }
}

/// A 200 answer as JSON; anything else classified the waiting-list way.
fn classify_plain(reply: &crate::api::Reply) -> Result<Value, Outcome> {
    match reply {
        crate::api::Reply::Http(200, b) => serde_json::from_str(b).map_err(|_| Outcome::Retry("unreadable answer".into())),
        r => match classify(r) {
            Outcome::Confirmed { body, .. } => Ok(body),
            o => Err(o),
        },
    }
}


#[cfg(test)]
mod tests {
    use crate::clock::{Clock, SystemClock};
    use crate::mock::{self, Faults, Mock};
    use crate::secure::open_till_store;
    use crate::store::{Shift, TillStore};
    use crate::synccheck::{fast_knobs, key_source, owed, test_spec, wait};
    use std::time::{Duration, Instant};

    fn state_of(s: &crate::store::SqlStore, kind: &str) -> String {
        s.conn().query_row("SELECT state FROM outbox WHERE kind = ?1", [kind], |r| r.get(0)).unwrap_or_default()
    }

    /// Only the server link writes, no bill is saved: it folds the -wal in by itself, during
    /// the first download and at every later round.
    #[test]
    fn the_wal_stays_short_while_only_the_server_link_writes() {
        let dir = std::env::temp_dir().join(format!("till-sync-wal-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let m = Mock::start(5);
        m.seed_catalogue(4_000);
        let s = open_till_store(&dir, &key_source(&dir), 1_800_000_000).unwrap();
        let knobs = super::Knobs { timeout: Duration::from_secs(20), page: 1000, pull_every: Duration::from_millis(1), idle: Duration::from_millis(1), ..fast_knobs() };
        let h = super::start(test_spec(&dir, &m.url, knobs).unwrap()).unwrap();
        h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
        let wal = || std::fs::metadata(dir.join("till.db-wal")).map_or(0, |f| f.len()) >> 10;
        let mut sizes = vec![];
        for round in 1..=5u64 {
            let end = Instant::now() + Duration::from_secs(60);
            while h.status().pulls < round * 2 {
                assert!(Instant::now() < end, "{:?}", h.status());
                std::thread::sleep(Duration::from_millis(2));
            }
            sizes.push(wal());
            assert_eq!(s.product_count(), 4_000);
            // everything goes again
            s.conn().execute("DELETE FROM sync_marks", []).unwrap();
        }
        h.stop();
        println!("-wal in KB after each full download: {sizes:?}, till.db {} KB", std::fs::metadata(dir.join("till.db")).unwrap().len() >> 10);
        assert!(crate::store::integrity_problems(s.conn()).is_empty());
        // one step writes what it writes (the stock of all products at once), but it does not add up
        assert!(sizes.iter().all(|k| *k < 14_000), "{sizes:?}");
        drop(s);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Closing the till while a send is in flight: the network thread ends there and then
    /// (the process may exit right after; a thread still inside the database or the
    /// network stack then crashed in the C libraries' exit-time cleanup, SIGSEGV seen in
    /// --sync-chaos). Nothing is lost and nothing is applied twice: the row in flight
    /// stays unconfirmed and goes again, same id, at the next start.
    #[test]
    fn closing_mid_send_stops_the_thread_and_loses_nothing() {
        let dir = std::env::temp_dir().join(format!("till-sync-close-mid-send-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let m = Mock::start(5);
        m.seed_catalogue(20);
        let now = SystemClock { offset_minutes: 330 }.now();
        let mut s = open_till_store(&dir, &key_source(&dir), now.unix).unwrap();
        // the slow answer below must stay in flight, not time out
        let knobs = super::Knobs { timeout: Duration::from_secs(10), ..fast_knobs() };
        let h = super::start(test_spec(&dir, &m.url, knobs).unwrap()).unwrap();
        h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
        assert!(wait(&h, Duration::from_secs(10), |st| st.phase == super::Phase::Linked && st.pulls >= 1), "{:?}", h.status());

        // every write: the server commits it, then answers only after 1.5 s
        m.with(|x| x.faults = Faults { slow_after: 100, slow_ms: 1500, ..Faults::none() });
        let writes0 = m.with(|x| x.writes);
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 0, count_skipped: false }).unwrap();
        s.add_customer("Close Test", "9876543210", "", now).unwrap();
        h.wake();
        assert!(wait(&h, Duration::from_secs(5), |_| m.with(|x| x.writes) > writes0), "the shift open never reached the server");
        assert!(m.with(|x| x.shifts.len()) == 1, "the server should have committed the shift open");

        // the till closes now, with that answer still on its way
        let t = Instant::now();
        drop(h);
        let closed_in = t.elapsed();
        let requests = m.with(|x| x.requests);
        // past the moment the slow answer arrives: a thread still running would now
        // record it and send the customer
        std::thread::sleep(Duration::from_millis(2500));
        assert_eq!(m.with(|x| x.requests), requests, "the network thread kept sending after the till was closed");
        assert!(closed_in < Duration::from_millis(1200), "closing waited {closed_in:?} for the request in flight");
        assert_eq!(state_of(&s, "shift_open"), "unconfirmed", "the row in flight must stay unconfirmed (it may be on the server)");
        assert_eq!(state_of(&s, "customer"), "waiting");

        // next start: both go, the shift open again under its own id, applied once
        m.with(|x| x.faults = Faults::none());
        let h = super::start(test_spec(&dir, &m.url, fast_knobs()).unwrap()).unwrap();
        assert!(wait(&h, Duration::from_secs(10), |_| owed(&s) == 0), "{:?}", h.status());
        h.stop();
        let v = mock::verify(&m, s.conn());
        assert!(v.problems.is_empty(), "{:?}", v.problems);
        assert_eq!((state_of(&s, "shift_open").as_str(), state_of(&s, "customer").as_str()), ("sent", "sent"));
        assert_eq!(m.with(|x| (x.shifts.len(), x.clients.len())), (1, 1));
        drop(s);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
