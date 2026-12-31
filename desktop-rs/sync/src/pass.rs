//! The signed pass: how long this PC may go on without the internet, and what time it is.
//!
//! At every contact the server signs a pass for this shop and this PC, with the server's time and
//! the time it runs out (the shop's offline days, or the end of what is paid, whichever is
//! first: the server works that out). The app has public keys only, so a pass can be read and
//! checked without the internet and cannot be made or changed on the PC.
//!
//! **Asked for each time.** The app sends a new random number with each request ([`Keeper::ask`])
//! and the server signs it into the pass as `request`. Only the answer with the number that the app
//! is waiting for is believed, once, and only within [`ANSWER_WITHIN`]. So an answer that was kept,
//! or held back, does not win days, whatever was done to the file and the credential store. The
//! number is in memory only: one that was saved would come back with an old copy of the file, and the
//! kept answer to it would be good again. If the app is stopped while it waits, it asks anew.
//!
//! **Off until there is a key**: `KEYS` is empty and nothing calls this yet. The till goes on
//! with its own rule (`Till::offline_view`).
//!
//! What a pass looks like (the server signs the text `payload`, byte for byte):
//! ```json
//! {"kid": "k1", "sig": "<128 hex digits>", "payload":
//!   "{\"v\":2,\"kid\":\"k1\",\"tenant\":\"..\",\"device\":\"..\",\"plan\":\"PRO\",\"status\":\"ACTIVE\",
//!     \"modules\":[\"payroll\"],\"request\":\"<32 hex digits>\",\"server_now\":\"2026-12-24T10:00:00Z\",\"expires_at\":\"2027-01-23T10:00:00Z\"}"}
//! ```
//!
//! **What time it is.** The clock of a PC can be set by anyone, so three things are kept, all in
//! the server's time: the last contact, the latest time ever seen, and how long the PC was on since
//! the contact. That is counted by the PC's own counter, which nobody can set
//! ([`since_start`](crate::uptime::since_start)): it goes on while the PC sleeps and while the app
//! is closed. The time can never be before any of them. They are kept in the encrypted file and in the credential store of the
//! PC, so an old copy of the file does not bring an old time back.
//!
//! The note in the credential store is sealed with a random key that is only in the encrypted
//! file: one that was edited there is not believed.
//!
//! **What it cannot see**
//! - a clock set back while the app is closed, together with an old copy of the file and a
//!   credential store that was emptied or given an old note of our own again. A damaged note, or one
//!   of another till or file, counts for no more than none;
//! - a clock set back by a little each night on a PC that is shut down for the night: only the time
//!   since it was started counts then (on a PC that sleeps, the night counts);
//! - anything done by someone who can read the encrypted file: the key of the seal is in it.
//!
//! The server marks bills made after a pass ran out.

pub use crate::auth::SecretStore;
use crate::store::{SqlStore, StoreError};
use crate::wire::parse_ts;
use ring::hmac;
use ring::signature::{UnparsedPublicKey, ED25519};
use serde_json::Value;
use std::time::Duration;

/// (key id, public key in hex). Two during a change of keys. Empty = passes are not used.
pub const KEYS: &[(&str, &str)] = &[];

/// What happens when the pass has run out. The owner has not decided: this is what the plan
/// proposes, and what the till does today.
pub const AFTER_END: AfterEnd = AfterEnd::ViewOnly;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AfterEnd {
    /// Everything can be looked at, printed and sent; nothing new can be made.
    ViewOnly,
    /// As before for so many days more, then view only.
    MoreDays(u32),
    /// Only a warning.
    Warn,
}

/// A clock further back than this stops new bills (the server's rule, `clock_back_limit_hours`).
pub const CLOCK_STOP: i64 = 6 * 3600;
pub const CLOCK_WARN: i64 = 10 * 60;
const DAY: i64 = 86_400;
/// No pass is longer, whatever it says.
const LONGEST: i64 = 366 * DAY;
/// An answer that takes longer is too old to set the time by.
pub const ANSWER_WITHIN: Duration = Duration::from_secs(120);
/// How often the time is written down.
const WRITE_EVERY: i64 = 300;
/// See [`Times::is_put_right`].
const LONG_CLOSED: i64 = 7 * DAY;

const PASS: &str = "pass";
const TIMES: &str = "pass_times";
/// The key of the seal, in hex. Made with the first pass and never changed.
const SEAL: &str = "pass_seal";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pass {
    pub tenant: String,
    pub device: String,
    pub plan: String,
    pub modules: Vec<String>,
    /// The number of the request that it answers.
    request: String,
    /// Server time.
    pub issued: i64,
    pub ends: i64,
}

/// Why something is not a pass for this PC.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PassError {
    Unreadable(&'static str),
    /// Signed with a key this version of the app does not have.
    UnknownKey(String),
    /// Changed, or not from the server.
    BadSignature,
    OtherShop,
    OtherPc,
    ShopNotActive(String),
    /// Not newer than what this PC has.
    Old,
    /// Not the answer to the request that the app is waiting for, or it came too late.
    NotAsked,
    Store(StoreError),
}

impl std::fmt::Display for PassError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PassError::Unreadable(w) => write!(f, "the pass cannot be read: {w}"),
            PassError::UnknownKey(k) => write!(f, "the pass is signed with key {k}, which this version does not know"),
            PassError::BadSignature => write!(f, "the pass is not signed by the server"),
            PassError::OtherShop => write!(f, "the pass is for another shop"),
            PassError::OtherPc => write!(f, "the pass is for another PC"),
            PassError::ShopNotActive(s) => write!(f, "the shop is {s}"),
            PassError::Old => write!(f, "the pass is not newer than the last one"),
            PassError::NotAsked => write!(f, "the pass does not answer the request that was sent, or came too late"),
            PassError::Store(e) => write!(f, "the pass could not be kept: {e:?}"),
        }
    }
}

fn unhex<const N: usize>(s: &str) -> Option<[u8; N]> {
    if s.len() != 2 * N || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut out = [0; N];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(out)
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn sealed(key: &hmac::Key, note: &str) -> String {
    format!("{note} {}", hex(hmac::sign(key, note.as_bytes()).as_ref()))
}

/// The note without its seal, if the seal is right.
fn unsealed<'a>(key: &hmac::Key, sealed: &'a str) -> Option<&'a str> {
    let (note, seal) = sealed.rsplit_once(' ')?;
    hmac::verify(key, note.as_bytes(), &unhex::<32>(seal)?).ok()?;
    Some(note)
}

/// Is this a pass from the server for this shop and this PC? Says nothing about the time.
pub fn verify(answer: &Value, keys: &[(&str, &str)], tenant: &str, device: &str) -> Result<Pass, PassError> {
    use PassError::Unreadable;
    let field = |k: &'static str| answer[k].as_str().ok_or(Unreadable(k));
    let (kid, payload, sig) = (field("kid")?, field("payload")?, field("sig")?);
    let key = keys.iter().find(|k| k.0 == kid).ok_or_else(|| PassError::UnknownKey(kid.chars().take(32).collect()))?.1;
    let key = unhex::<32>(key).ok_or(Unreadable("the app's key"))?;
    let sig = unhex::<64>(sig).ok_or(PassError::BadSignature)?;
    UnparsedPublicKey::new(&ED25519, key).verify(payload.as_bytes(), &sig).map_err(|_| PassError::BadSignature)?;

    // Only now is it worth reading.
    let p: Value = serde_json::from_str(payload).map_err(|_| Unreadable("payload"))?;
    let text = |k: &'static str| p[k].as_str().ok_or(Unreadable(k));
    if p["v"].as_i64() != Some(2) {
        return Err(Unreadable("version"));
    }
    if text("kid")? != kid {
        return Err(Unreadable("key id"));
    }
    if text("tenant")? != tenant {
        return Err(PassError::OtherShop);
    }
    if !text("device")?.eq_ignore_ascii_case(device) {
        return Err(PassError::OtherPc);
    }
    if !matches!(text("status")?, "ACTIVE" | "TRIAL") {
        return Err(PassError::ShopNotActive(text("status")?.to_string()));
    }
    let issued = parse_ts(text("server_now")?).ok_or(Unreadable("server_now"))?;
    let ends = parse_ts(text("expires_at")?).ok_or(Unreadable("expires_at"))?;
    if ends - issued > LONGEST {
        return Err(Unreadable("too long"));
    }
    let modules = p["modules"].as_array().ok_or(Unreadable("modules"))?;
    Ok(Pass {
        tenant: tenant.into(),
        device: device.into(),
        plan: text("plan")?.into(),
        request: text("request")?.into(),
        modules: modules.iter().map(|m| m.as_str().map(String::from)).collect::<Option<_>>().ok_or(Unreadable("modules"))?,
        issued,
        ends,
    })
}

/// What is known about the time. All in seconds, in the server's time.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Times {
    /// The last contact.
    contact: i64,
    /// The server's clock minus this PC's, at the contact.
    offset: i64,
    /// The latest time seen.
    latest: i64,
    /// How long the PC was certainly on since the contact.
    ran: i64,
    /// Up to where of the PC's counter `ran` is counted.
    counted: Option<i64>,
    /// Which PC's counter that is ([`this_pc`](crate::uptime::this_pc)).
    on: i64,
    /// Was a clock that was wrong at the contact put right since? None = not looked at yet.
    put_right: Option<bool>,
}

impl Times {
    fn at_contact(server: i64, pc: i64, up: Duration, on: i64) -> Times {
        Times { contact: server, offset: server - pc, latest: server, ran: 0, counted: Some(up.as_secs() as i64), on, put_right: None }
    }

    fn least(&self) -> i64 {
        self.latest.max(self.contact + self.ran)
    }

    /// A clock that was far off at the contact is either still wrong by as much, or somebody put it
    /// right since. The answer is kept: asked anew each time, the one with the shorter time would
    /// come out as soon as the PC was closed for longer than the clock was off, and give those days
    /// away. It changes from "still wrong" to "put right", and only when the time says so:
    ///
    /// All with room of [`CLOCK_WARN`]: what is certain is known to the second when the PC only slept,
    /// a clock that somebody sets by hand is not that exact, and a wrong one drifts a little too.
    /// - a clock that was ahead now gives a time before the latest one seen;
    /// - a clock that was behind by a week or more gives, as it is, a time after the latest one seen.
    ///   (Else the PC was closed for that whole week. Less than a week behind and put right while the app
    ///   was closed is not noticed: the pass ends by so many days earlier, until the next contact.)
    fn is_put_right(&self, pc: i64) -> bool {
        let (as_it_was, least) = (pc + self.offset, self.least());
        let (gone_back, right_now) = (as_it_was + CLOCK_WARN < least, pc + CLOCK_WARN >= least);
        match self.put_right {
            _ if self.offset.abs() <= CLOCK_WARN => false,
            Some(true) => true,
            // both possible: the shorter time, for a wrong clock alone does not stop a shop
            None => gone_back || (right_now && pc < as_it_was),
            Some(false) if self.offset < 0 => gone_back && right_now,
            Some(false) => self.offset >= LONG_CLOSED && right_now,
        }
    }

    /// The server's time, as well as it can be known, and by how much this PC's clock is behind
    /// what is certain.
    fn read(&self, pc: i64) -> (i64, i64) {
        let now = if self.is_put_right(pc) { pc } else { pc + self.offset };
        let least = self.least();
        (now.max(least), (least - now).max(0))
    }

    /// `up`: how long ago this PC was started. Less than at the last look: it was started again
    /// since, and at least so much time went by. More: at least the difference did, whether or not
    /// it was started again between. The counter of another PC says nothing: the data was moved, and
    /// counting begins there. So this never counts more than the time that really passed.
    fn go_on(&mut self, pc: i64, up: Duration, on: i64) {
        let up = up.as_secs() as i64;
        self.ran += match self.counted.filter(|_| self.on == on) {
            Some(c) if up >= c => up - c,
            Some(_) => up,
            None => 0,
        };
        (self.counted, self.on) = (Some(up), on);
        let right = self.is_put_right(pc);
        self.latest = self.read(pc).0;
        self.put_right = Some(right);
    }

    /// Of two notes the one with the later contact; of the same contact the later times.
    fn newer(self, other: Times) -> Times {
        match self.contact.cmp(&other.contact) {
            std::cmp::Ordering::Greater => self,
            std::cmp::Ordering::Less => other,
            std::cmp::Ordering::Equal => {
                // `counted` and `on` belong to their `ran`
                let more = if other.ran > self.ran { other } else { self };
                Times { latest: self.latest.max(other.latest), put_right: self.put_right.max(other.put_right), ..more }
            }
        }
    }

    fn write(&self) -> String {
        format!("{} {} {} {} {} {} {}", self.contact, self.offset, self.latest, self.ran, self.counted.unwrap_or(-1), self.on, self.put_right.map_or(-1, i64::from))
    }

    fn parse(s: &str) -> Option<Times> {
        let n: Vec<i64> = s.split(' ').map(|n| n.parse().ok()).collect::<Option<_>>()?;
        // far from any overflow
        let [contact, offset, latest, ran, counted, on, right] = n[..] else { return None };
        (n.iter().all(|n| n.abs() < 1 << 40)).then_some(Times { contact, offset, latest, ran, counted: (counted >= 0).then_some(counted), on, put_right: (right >= 0).then_some(right == 1) })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Standing {
    /// None yet, or it was lost: one contact is needed.
    NoPass,
    /// Good for so many days more (the last one is 1). `clock_behind`: worth a warning.
    Good { days_left: i64, ends: i64, clock_behind: Option<i64> },
    /// Ran out so many days ago (0 = today).
    Over { days_ago: i64, ends: i64 },
    /// This PC's clock is this many seconds behind what is certain: put it right, or connect.
    ClockBehind { secs: i64 },
}

impl Standing {
    /// May something new be made: a bill, a payment, a product?
    pub fn may_write(&self, after: AfterEnd) -> bool {
        match *self {
            Standing::Good { .. } => true,
            Standing::NoPass | Standing::ClockBehind { .. } => false,
            Standing::Over { days_ago, .. } => match after {
                AfterEnd::ViewOnly => false,
                AfterEnd::MoreDays(n) => days_ago < i64::from(n),
                AfterEnd::Warn => true,
            },
        }
    }
}

fn standing(pass: Option<&Pass>, times: Option<&Times>, pc: i64) -> Standing {
    let (Some(p), Some(t)) = (pass, times) else { return Standing::NoPass };
    let (now, behind) = t.read(pc);
    if behind > CLOCK_STOP {
        Standing::ClockBehind { secs: behind }
    } else if now >= p.ends {
        Standing::Over { days_ago: (now - p.ends) / DAY, ends: p.ends }
    } else {
        Standing::Good { days_left: (p.ends - now + DAY - 1) / DAY, ends: p.ends, clock_behind: (behind > CLOCK_WARN).then_some(behind) }
    }
}

/// The pass and the time of this PC, kept over restarts.
///
/// `pc` is this PC's clock in seconds; `up` the time since this PC was started
/// ([`since_start`](crate::uptime::since_start)), `this_pc` says which one it is.
pub struct Keeper {
    keys: Vec<(String, String)>,
    tenant: String,
    device: String,
    secret: Box<dyn SecretStore>,
    seal: Option<hmac::Key>,
    this_pc: i64,
    pass: Option<Pass>,
    times: Option<Times>,
    written: Option<Times>,
    /// The number of the request that is under way, and when it was sent (the PC's counter).
    asked: Option<(String, Duration)>,
    /// Something that went wrong beside the work, for the log. The pass goes on.
    pub problem: Option<String>,
}

impl Keeper {
    pub fn open(store: &SqlStore, secret: Box<dyn SecretStore>, keys: &[(&str, &str)], tenant: &str, device: &str, this_pc: i64) -> Keeper {
        let mut problem = None;
        let pass = store.setting(PASS).and_then(|p| {
            // checked at every start: what is in the file is worth as much as its signature
            let read = serde_json::from_str(&p).map_err(|_| PassError::Unreadable("json")).and_then(|v| verify(&v, keys, tenant, device));
            read.map_err(|e| problem = Some(e.to_string())).ok()
        });
        let beside = secret.load().unwrap_or_else(|e| {
            problem = Some(format!("the credential store could not be read: {e}"));
            None
        });
        let seal = store.setting(SEAL).as_deref().and_then(unhex::<32>).map(|k| hmac::Key::new(hmac::HMAC_SHA256, &k));
        // "<shop> <pc> <times> <seal>": of another file on this PC it says nothing
        let beside = beside.filter(|s| s.starts_with(&format!("{tenant} {device} "))).and_then(|note| {
            let times = seal.as_ref().and_then(|k| unsealed(k, &note)).and_then(|n| Times::parse(&n[tenant.len() + device.len() + 2..]));
            if times.is_none() {
                problem = Some("the note in the credential store is not one of this file: it was not used".into());
            }
            times
        });
        let in_file = store.setting(TIMES).as_deref().and_then(Times::parse);
        let mut times = match (in_file, beside) {
            (Some(a), Some(b)) => Some(a.newer(b)),
            (a, b) => a.or(b),
        };
        // a pass without its times (they were lost): it was issued then, and it is not before that
        if let (None, Some(p)) = (times, &pass) {
            times = Some(Times { contact: p.issued, offset: 0, latest: p.issued, ran: 0, counted: None, on: this_pc, put_right: None });
        }
        Keeper {
            keys: keys.iter().map(|k| (k.0.into(), k.1.into())).collect(),
            tenant: tenant.into(),
            device: device.into(),
            secret,
            seal,
            this_pc,
            pass,
            times,
            written: None,
            asked: None,
            problem,
        }
    }

    /// Just before a request is sent: the number to send with it. An answer to an earlier one is
    /// not believed any more.
    pub fn ask(&mut self, up: Duration) -> Result<String, PassError> {
        self.asked = None;
        let mut n = [0u8; 16];
        getrandom::fill(&mut n).map_err(|e| PassError::Store(StoreError::Db(e.to_string())))?;
        let n = hex(&n);
        self.asked = Some((n.clone(), up));
        Ok(n)
    }

    /// The server's answer to the last [`ask`](Keeper::ask). Each request has one: after a wrong
    /// one the app asks anew. A pass that is not newer than the last contact changes nothing.
    pub fn take(&mut self, store: &mut SqlStore, answer: &Value, pc: i64, up: Duration) -> Result<(), PassError> {
        let asked = self.asked.take();
        let keys: Vec<(&str, &str)> = self.keys.iter().map(|k| (k.0.as_str(), k.1.as_str())).collect();
        let pass = verify(answer, &keys, &self.tenant, &self.device)?;
        // a counter that is lower than at the request: nothing can be said about how long it took
        let in_time = |sent: Duration| up.checked_sub(sent).is_some_and(|took| took <= ANSWER_WITHIN);
        if !asked.is_some_and(|(n, sent)| n == pass.request && in_time(sent)) {
            return Err(PassError::NotAsked);
        }
        if self.times.is_some_and(|t| pass.issued <= t.contact) {
            return Err(PassError::Old);
        }
        // the server knows the time: a wrong later time that was seen here ends with this
        let times = Times::at_contact(pass.issued, pc, up, self.this_pc);
        let new_seal = match self.seal {
            Some(_) => None,
            None => {
                let mut k = [0u8; 32];
                getrandom::fill(&mut k).map_err(|e| PassError::Store(StoreError::Db(e.to_string())))?;
                Some(k)
            }
        };
        let tx = store.conn_mut().transaction_with_behavior(rusqlite::TransactionBehavior::Immediate).map_err(db)?;
        for (k, v) in [(PASS, answer.to_string()), (TIMES, times.write())] {
            tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", [k, &v]).map_err(db)?;
        }
        if let Some(k) = &new_seal {
            tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", [SEAL, &hex(k)]).map_err(db)?;
        }
        tx.commit().map_err(db)?;
        if let Some(k) = new_seal {
            self.seal = Some(hmac::Key::new(hmac::HMAC_SHA256, &k));
        }
        (self.pass, self.times, self.written) = (Some(pass), Some(times), Some(times));
        self.write_beside(&times);
        Ok(())
    }

    /// To be called now and then while the app runs (every minute is enough).
    pub fn tick(&mut self, store: &mut SqlStore, pc: i64, up: Duration) {
        let Some(t) = &mut self.times else { return };
        t.go_on(pc, up, self.this_pc);
        let t = *t;
        if self.written.is_none_or(|w| t.put_right != w.put_right || t.latest - w.latest >= WRITE_EVERY || t.ran - w.ran >= WRITE_EVERY) {
            match store.set_setting(TIMES, &t.write()) {
                Ok(()) => self.written = Some(t),
                Err(e) => self.problem = Some(format!("the time could not be written down: {e:?}")),
            }
            self.write_beside(&t);
        }
    }

    fn write_beside(&mut self, t: &Times) {
        // no seal: there never was a pass, or somebody took it out of the file
        let Some(k) = &self.seal else { return };
        if let Err(e) = self.secret.save(&sealed(k, &format!("{} {} {}", self.tenant, self.device, t.write()))) {
            self.problem = Some(format!("the credential store could not be written: {e}"));
        }
    }

    pub fn standing(&self, pc: i64) -> Standing {
        standing(self.pass.as_ref(), self.times.as_ref(), pc)
    }

    pub fn pass(&self) -> Option<&Pass> {
        self.pass.as_ref()
    }
}

fn db(e: rusqlite::Error) -> PassError {
    PassError::Store(match e.sqlite_error_code() {
        Some(rusqlite::ErrorCode::DiskFull) => StoreError::DiskFull,
        _ => StoreError::Db(e.to_string()),
    })
}

#[cfg(test)]
#[path = "pass_tests.rs"]
mod tests;
