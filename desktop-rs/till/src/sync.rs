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
use crate::auth::{Auth, AuthError, FileSecret, KeyringSecret, SecretStore};
use crate::config::Config;
use crate::link::{self, LinkError};
use crate::keycopy;
use crate::outbox;
use crate::pull::{self, PullError};
use crate::secure::{self, KeySource};
use crate::store::SqlStore;
use crate::wire::{self, parse_ts, Link};
use serde_json::Value;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver, UnboundedSender};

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
    /// The owner asks for refused items to be sent again.
    RetryRefused,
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
    pub sign_in_error: String,
    pub link_error: String,
    /// Completed pull rounds in this run.
    pub pulls: u64,
    /// Last time the server answered (this PC's clock), 0 = not in this run.
    pub last_ok_unix: i64,
    /// The thread has read the file (the fields below mean something).
    pub ready: bool,
    /// This file is linked to a shop.
    pub linked: bool,
}

pub struct SyncHandle {
    tx: UnboundedSender<Cmd>,
    status: Arc<Mutex<SyncStatus>>,
    join: Option<std::thread::JoinHandle<()>>,
}

impl SyncHandle {
    pub fn wake(&self) {
        let _ = self.tx.send(Cmd::Wake);
    }
    pub fn sign_in(&self, email: String, password: String) {
        let _ = self.tx.send(Cmd::SignIn { email, password });
    }
    pub fn retry_refused(&self) {
        let _ = self.tx.send(Cmd::RetryRefused);
    }
    pub fn status(&self) -> SyncStatus {
        self.status.lock().map(|s| s.clone()).unwrap_or_default()
    }
    /// Asks the thread to finish and waits for it (a request in flight is abandoned:
    /// its row is already marked unconfirmed and is sent again next start).
    pub fn stop(mut self) {
        let _ = self.tx.send(Cmd::Quit);
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

impl Drop for SyncHandle {
    fn drop(&mut self) {
        let _ = self.tx.send(Cmd::Quit);
    }
}

pub fn start(spec: Spec) -> Result<SyncHandle, String> {
    let (tx, rx) = unbounded_channel();
    let status = Arc::new(Mutex::new(SyncStatus::default()));
    let st = status.clone();
    let join = std::thread::Builder::new()
        .name("till-sync".into())
        .spawn(move || {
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
            rt.block_on(Worker::run(spec, rx, st));
        })
        .map_err(|e| format!("could not start the network thread: {e}"))?;
    Ok(SyncHandle { tx, status, join: Some(join) })
}

fn set(st: &Arc<Mutex<SyncStatus>>, f: impl FnOnce(&mut SyncStatus)) {
    if let Ok(mut s) = st.lock() {
        f(&mut s);
        s.seq += 1;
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
    last_pull: Option<Instant>,
    /// Something was confirmed or refused in this round: the line works, so the next
    /// try after a failure starts from the shortest wait again.
    progress: bool,
    /// Spare key copy: next try not before this; `key_final` = stop until the next start;
    /// `key_done` = the server confirmed it (stored or `duplicate`) since this start.
    key_next: Option<Instant>,
    key_backoff: Backoff,
    key_final: bool,
    key_done: bool,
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
        let key_backoff = Backoff { min: spec.knobs.backoff_min, max: spec.knobs.backoff_max, n: 0 };
        let mut w = Worker {
            link: Link { tenant_id: tenant, device_id: device },
            spec,
            store,
            api,
            auth,
            st,
            status_done: false,
            last_pull: None,
            progress: false,
            key_next: None,
            key_backoff,
            key_final: false,
            key_done: false,
        };
        let mut backoff = Backoff { min: w.spec.knobs.backoff_min, max: w.spec.knobs.backoff_max, n: 0 };
        loop {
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
            if w.progress {
                backoff.reset();
            }
            let delay = match &outcome {
                Burst::Done => {
                    backoff.reset();
                    let until_pull = w.last_pull.map(|t| w.spec.knobs.pull_every.saturating_sub(t.elapsed())).unwrap_or(Duration::ZERO);
                    let until_key = w.key_wait().unwrap_or(Duration::MAX);
                    w.spec.knobs.idle.min(until_pull.min(until_key).max(Duration::from_millis(50)))
                }
                Burst::Offline(_) => backoff.next(),
                Burst::Stop(_) => w.spec.knobs.backoff_max,
                Burst::SignedOut(_) => continue,
            };
            // While the server cannot be reached, look for the network coming back.
            let reach = matches!(outcome, Burst::Offline(_));
            match w.wait(&mut rx, delay, reach).await {
                Some(Cmd::Quit) => return,
                Some(c) => {
                    if matches!(c, Cmd::Wake) {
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
            Cmd::RetryRefused => {
                if let Err(e) = outbox::requeue_refused(self.store.conn(), None) {
                    set(&self.st, |s| s.error = format!("could not mark refused items to send again: {e}"));
                }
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
                    Ok(_) => {
                        // linked (or refused) by the next round's till_status / till_register
                        self.status_done = false;
                        set(&self.st, |s| {
                            s.phase = Phase::SigningIn;
                            s.online = true;
                            s.error.clear();
                        });
                    }
                    Err(e) => {
                        let linked = !self.link.tenant_id.is_empty();
                        set(&self.st, |s| {
                            s.phase = if linked { Phase::SignedOut } else { Phase::NeedSignIn };
                            s.sign_in_error = e.to_string();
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
        let _ = self.store.set_setting("last_sync_unix", &now.to_string());
        if let Some(t) = server_time {
            let off = t - now;
            let old: i64 = self.store.setting("server_offset_secs").and_then(|v| v.parse().ok()).unwrap_or(i64::MIN);
            if (off - old).abs() > 30 {
                let _ = self.store.set_setting("server_offset_secs", &off.to_string());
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
                    s.sign_in_error = why.clone();
                });
                Err(Burst::SignedOut(why))
            }
        }
    }

    /// Status, and the first registration (contract s4).
    async fn link(&mut self) -> Result<(), Burst> {
        let token = self.token().await?;
        let body = format!("{{\"p_device_id\":{}}}", wire::js(&self.link.device_id));
        let v = self.rpc_json(&token, "till_status", &body).await.map_err(|b| self.link_stop(b))?;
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
            link::apply_register(&mut self.store, &reg, now_unix()).map_err(Err)?;
            self.link.tenant_id = reg.tenant_id.clone();
            self.last_pull = None; // first link: read everything now
        }
        link::apply_status(&mut self.store, &status, now_unix()).map_err(Err)?;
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
            Err(o) => Err(Burst::Stop(format!("{func}: {o:?}"))),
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
        let due = self.last_pull.map(|t| t.elapsed() >= self.spec.knobs.pull_every).unwrap_or(true);
        if due {
            match self.pull().await {
                Ok(()) => {}
                Err(b) => return self.note(b),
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

    async fn pull(&mut self) -> Result<(), Burst> {
        let token = self.token().await?;
        let tenant = self.link.tenant_id.clone();
        match pull::pull(&self.api, &token, &mut self.store, &tenant, self.spec.knobs.page).await {
            Ok(rep) => {
                self.last_pull = Some(Instant::now());
                self.touch(rep.server_now);
                set(&self.st, |s| s.pulls += 1);
                Ok(())
            }
            Err(PullError::Auth(w)) => {
                self.auth.expire(&token).await;
                Err(Burst::Offline(format!("reading the shop's data: {w}")))
            }
            Err(PullError::Transport(w)) => Err(Burst::Offline(format!("reading the shop's data: {w}"))),
            Err(PullError::Other(w)) => {
                // Not a reason to stop sending: try again at the next pull.
                self.last_pull = Some(Instant::now());
                set(&self.st, |s| s.error = format!("reading the shop's data: {w}"));
                Ok(())
            }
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
            match self.send_row(&row).await {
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
        let call = match wire::call_for(self.store.conn(), &self.link, &row.kind, &row.op_id, &row.ref_id, &row.payload) {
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
            if let Err(e) = outbox::mark_sending(self.store.conn(), row.seq) {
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
                    let r = outbox::mark_refused(c, row.seq, &code, &message, &body.to_string(), now_unix());
                    self.touch(st);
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

