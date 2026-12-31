//! The spare copy of this till's database key on the server (decision 7, option A;
//! contract section 9, docs/till-key-escrow.md).
//!
//! Once the till is linked and signed in, the sync thread sends the database key to the
//! `till-key` edge function (`POST {url}/functions/v1/till-key`, the user's sign-in),
//! which wraps it with a server secret the database never holds. If the PC dies, the
//! OWNER recovers the key on the web; the till has no fetch / recovery flow (not built).
//!
//! Rules kept here:
//! * TLS only (plain http only to this machine's test server).
//! * Once per program start: when the server says it holds the key (`duplicate`
//!   included), this PC records "deposited at <time>, version N" and sends nothing more
//!   until the next start. Sending again at each start lets the server re-wrap the key
//!   after it rotates its wrapping key (docs/till-key-escrow.md); the server keeps one
//!   version per key, so a repeat is answered `duplicate`. The key itself is never
//!   stored anywhere but the OS credential store.
//! * Never blocks billing: it runs on the sync thread after the waiting list, a failure
//!   only schedules a retry (backoff; slowly while the server is not ready), and nothing
//!   is shown to the cashier. `--status` shows the state.
//! * The key is never logged, never in an error, a URL or a status line, and the copies
//!   this code makes (raw bytes, base64, request body) are wiped after use. (The HTTP
//!   library's own copy of the body and the credential store's copy are outside reach.)

use crate::api::Reply;
use serde_json::Value;

// The key's wiped buffers live in `bookledger-store` (`store/src/secret.rs`): the
// database opener needs them too.
pub use bookledger_store::secret::SecretBytes;
#[cfg(test)]
use bookledger_store::secret::{wipe, wipe_string};

/// Standard base64 with padding (what the function's `b64decode` accepts).
fn b64_into(out: &mut Vec<u8>, data: &[u8]) {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for c in data.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        out.push(T[(n >> 18) as usize & 63]);
        out.push(T[(n >> 12) as usize & 63]);
        out.push(if c.len() > 1 { T[(n >> 6) as usize & 63] } else { b'=' });
        out.push(if c.len() > 2 { T[n as usize & 63] } else { b'=' });
    }
}

/// The deposit request body. Wiped when dropped.
pub fn deposit_body(device_id: &str, key: &SecretBytes) -> SecretBytes {
    let mut v = Vec::with_capacity(96 + key.bytes().len() * 2);
    v.extend_from_slice(b"{\"action\":\"deposit\",\"device_id\":");
    v.extend_from_slice(crate::wire::js(device_id).as_bytes());
    v.extend_from_slice(b",\"key\":\"");
    b64_into(&mut v, key.bytes());
    v.extend_from_slice(b"\"}");
    SecretBytes::new(v)
}

/// What one deposit call came to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Deposit {
    /// The server holds this key as `version` (stored now or already there).
    Done { version: i64, duplicate: bool },
    /// The function has no wrap key yet (TILL_KEY_WRAP_KEY_MISSING / _PREVIOUS_INVALID):
    /// nothing stored; try again slowly, say nothing to the cashier.
    NotReady,
    /// No answer, a 5xx, 409 (deposits raced) or 429: try again later.
    Retry(String),
    /// The sign-in was not accepted: renew it, then try again.
    Auth,
    /// A refusal sending again will not fix (code only). Tried again at the next start.
    Final(String),
}

/// A code from the function's answer, kept only if it looks like one (A-Z, 0-9, _).
fn code_of(body: &str) -> String {
    let v: Value = serde_json::from_str(body).unwrap_or(Value::Null);
    let c = v.get("code").and_then(Value::as_str).unwrap_or("");
    if !c.is_empty() && c.len() <= 64 && c.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_') {
        c.to_string()
    } else {
        String::new()
    }
}

/// Classifies the function's answer (contract s9: retry 5xx and 409 later with the same
/// body; 4xx other than 409/429 are final).
pub fn classify(reply: &Reply) -> Deposit {
    match reply {
        Reply::NoConnect(w) | Reply::Lost(w) => Deposit::Retry(w.clone()),
        Reply::Http(status, body) => {
            let status = *status;
            let code = code_of(body);
            if status == 200 {
                let v: Value = serde_json::from_str(body).unwrap_or(Value::Null);
                let version = v.get("version").and_then(Value::as_i64).unwrap_or(0);
                return if v.get("ok").and_then(Value::as_bool) == Some(true) && version >= 1 {
                    Deposit::Done { version, duplicate: v.get("duplicate").and_then(Value::as_bool).unwrap_or(false) }
                } else {
                    Deposit::Retry("HTTP 200 without ok and a version".into())
                };
            }
            if code.starts_with("TILL_KEY_WRAP_KEY_") {
                return Deposit::NotReady;
            }
            if status == 401 {
                return Deposit::Auth;
            }
            let what = if code.is_empty() { format!("HTTP {status}") } else { format!("HTTP {status} {code}") };
            if status >= 500 || status == 409 || status == 429 || status == 408 {
                Deposit::Retry(what)
            } else {
                Deposit::Final(what)
            }
        }
    }
}

/// Sends the deposit. Err = refused on this PC before anything was sent (no TLS, or the
/// key could not be read); the reason never contains the key.
pub async fn send(api: &crate::api::Api, cfg: &crate::config::Config, token: &str, device_id: &str, key: SecretBytes) -> Result<Reply, String> {
    if !(cfg.url.starts_with("https://") || crate::config::is_loopback(&cfg.url)) {
        return Err("the server address is not https; the key is only sent over TLS".into());
    }
    let body = deposit_body(device_id, &key);
    drop(key);
    Ok(api.function(token, "till-key", body.take()).await)
}

// ---------------------------------------------------------------------------- local record

pub const DONE_UNIX: &str = "key_copy_unix";
pub const DONE_VERSION: &str = "key_copy_version";
/// "" (none yet), "not_ready", "retry: <why>", "refused: <code or reason>".
pub const STATE: &str = "key_copy_state";

/// The `--status` line.
pub fn status_line(s: &crate::store::SqlStore) -> String {
    if let Some(u) = s.setting(DONE_UNIX).and_then(|v| v.parse::<i64>().ok()) {
        let t = crate::clock::Stamp::from_unix(u, 330);
        let v = s.setting(DONE_VERSION).unwrap_or_else(|| "?".into());
        return format!("deposited {:04}-{:02}-{:02} {} (IST), version {v}", t.year, t.month, t.day, t.hhmm());
    }
    let state = s.setting(STATE).unwrap_or_default();
    if state == "not_ready" {
        "not stored yet (server not ready)".into()
    } else if let Some(w) = state.strip_prefix("retry: ") {
        format!("not stored yet (will try again: {w})")
    } else if let Some(w) = state.strip_prefix("refused: ") {
        format!("not stored: {w} (tries again at the next start)")
    } else if s.setting("link_tenant").filter(|t| !t.is_empty()).is_none() {
        "not stored yet (not linked)".into()
    } else {
        "not stored yet".into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_and_body() {
        let mut v = Vec::new();
        b64_into(&mut v, b"any carnal pleas");
        assert_eq!(v, b"YW55IGNhcm5hbCBwbGVhcw==");
        let mut v = Vec::new();
        b64_into(&mut v, &[0xfb, 0xff, 0x00]);
        assert_eq!(v, b"+/8A");
        let k = SecretBytes::new((0u8..32).collect());
        let b = deposit_body("0f0e0d0c-0000-4000-8000-000000000001", &k);
        let text = String::from_utf8(b.bytes().to_vec()).unwrap();
        let j: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(j["action"], "deposit");
        assert_eq!(j["key"].as_str().unwrap().len(), 44);
        assert_eq!(format!("{k:?}"), "<32 secret bytes>");
    }

    #[test]
    fn wiped_after_use() {
        let mut s = String::from("abcdef");
        wipe_string(&mut s);
        assert!(s.is_empty());
        let mut v = vec![7u8; 8];
        wipe(&mut v);
        assert_eq!(v, vec![0u8; 8]);
    }

    #[test]
    fn answers() {
        let h = |s: u16, b: &str| classify(&Reply::Http(s, b.into()));
        assert_eq!(h(200, r#"{"ok":true,"duplicate":false,"version":1,"kid":"ab"}"#), Deposit::Done { version: 1, duplicate: false });
        assert_eq!(h(200, r#"{"ok":true,"duplicate":true,"version":2}"#), Deposit::Done { version: 2, duplicate: true });
        assert_eq!(h(503, r#"{"ok":false,"code":"TILL_KEY_WRAP_KEY_MISSING"}"#), Deposit::NotReady);
        assert_eq!(h(503, r#"{"ok":false,"code":"TILL_KEY_WRAP_KEY_PREVIOUS_INVALID"}"#), Deposit::NotReady);
        assert_eq!(h(401, r#"{"ok":false,"code":"TILL_KEY_UNAUTHENTICATED"}"#), Deposit::Auth);
        assert_eq!(h(502, r#"{"ok":false,"code":"TILL_KEY_SERVER_ERROR"}"#), Deposit::Retry("HTTP 502 TILL_KEY_SERVER_ERROR".into()));
        assert_eq!(h(409, r#"{"ok":false,"code":"TILL_KEY_VERSION_CONFLICT"}"#), Deposit::Retry("HTTP 409 TILL_KEY_VERSION_CONFLICT".into()));
        assert_eq!(h(429, "{}"), Deposit::Retry("HTTP 429".into()));
        assert_eq!(h(404, r#"{"ok":false,"code":"TILL_KEY_DEVICE_UNKNOWN"}"#), Deposit::Final("HTTP 404 TILL_KEY_DEVICE_UNKNOWN".into()));
        assert_eq!(h(400, r#"{"ok":false,"code":"TILL_KEY_BAD_KEY"}"#), Deposit::Final("HTTP 400 TILL_KEY_BAD_KEY".into()));
        assert!(matches!(h(200, r#"{"ok":true}"#), Deposit::Retry(_)));
        // a code that is not a code (could be anything) is not kept
        assert_eq!(h(400, r#"{"code":"abc def"}"#), Deposit::Final("HTTP 400".into()));
        assert!(matches!(classify(&Reply::Lost("reset".into())), Deposit::Retry(_)));
    }
}

/// Against the mock server: the till signs in, links and deposits on its own thread.
#[cfg(test)]
mod live {
    use super::*;
    use crate::bill::{Bill, Line, MILLI};
    use crate::clock::{Clock, SystemClock};
    use crate::mock::{self, KeyFault, Mock};
    use crate::secure::open_till_store;
    use crate::store::{Method, Shift, SqlStore, TillStore};
    use crate::sync::{self, Phase, SyncHandle};
    use crate::synccheck::{everything_shown, fast_knobs, key_forms, key_source, owed, status_report, test_spec};
    use std::time::Duration;

    struct T {
        dir: std::path::PathBuf,
        m: Mock,
        s: SqlStore,
    }

    fn setup(name: &str, f: impl FnOnce(&mut mock::State)) -> T {
        let dir = std::env::temp_dir().join(format!("till-keycopy-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let m = Mock::start(3);
        m.seed_catalogue(20);
        m.with(f);
        let s = open_till_store(&dir, &key_source(&dir), SystemClock { offset_minutes: 330 }.now().unix).unwrap();
        T { dir, m, s }
    }

    fn start(t: &T) -> SyncHandle {
        let h = sync::start(test_spec(&t.dir, &t.m.url, fast_knobs()).unwrap()).unwrap();
        if !t.dir.join("session.test").exists() {
            h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
        }
        if let Err(why) = linked(t, &h) {
            panic!("{why}");
        }
        h
    }

    /// How long a start may take, and every other wait here. The slowest of 1,344 starts on the test machines of GitHub
    /// took 6.2 s, on a disk that was stuck, and one after them 10.5 s; the usual one takes 0.6 s.
    const CEILING: Duration = Duration::from_secs(20);
    /// How long nothing new may happen in it.
    const QUIET: Duration = Duration::from_secs(10);

    /// The steps of a wait. Each counts once: a phase the till was not in before, a table it had not read before, or one
    /// more call or bill than before.
    /// In a start, trying again is no step: a till that only repeats itself stands still there, however busy it is.
    struct Steps {
        ceiling: Duration,
        seen: Vec<(String, Duration)>,
    }

    impl Default for Steps {
        fn default() -> Self {
            Steps { ceiling: CEILING, seen: vec![] }
        }
    }

    impl Steps {
        /// `at`: the time since the start. Err: it takes too long, or stands still.
        fn look(&mut self, at: Duration, now: impl IntoIterator<Item = String>) -> Result<(), String> {
            for step in now {
                if self.seen.iter().all(|(s, _)| *s != step) {
                    self.seen.push((step, at));
                }
            }
            let last = self.seen.last().map_or(Duration::ZERO, |s| s.1);
            let why = if at >= self.ceiling {
                "it took too long"
            } else if at - last >= QUIET {
                "nothing new happened any more"
            } else {
                return Ok(());
            };
            Err(format!("not after {} ms, {why}: {}", at.as_millis(), self.list()))
        }
        fn list(&self) -> String {
            self.seen.iter().map(|(s, at)| format!("{s} at {} ms", at.as_millis())).collect::<Vec<_>>().join(", ")
        }
    }

    /// Waits until `ok`, as long as `now` gives new steps, and never longer than `ceiling`.
    fn follow(t: &T, h: &SyncHandle, what: &str, ceiling: Duration, mut now: impl FnMut() -> Vec<String>, mut ok: impl FnMut() -> bool) -> Result<(), String> {
        let (from, mut steps) = (std::time::Instant::now(), Steps { ceiling, ..Steps::default() });
        loop {
            let done = ok();
            let took = from.elapsed();
            let alive = steps.look(took, now());
            if done && took < ceiling {
                if took > Duration::from_secs(5) {
                    // past the test's capture: a slow one that passes is still seen
                    let _ = std::io::Write::write_all(&mut std::io::stderr(), format!("key copy: {what} took {} ms: {}\n", took.as_millis(), steps.list()).as_bytes());
                }
                return Ok(());
            }
            let Err(why) = alive else {
                std::thread::sleep(Duration::from_millis(20));
                continue;
            };
            let calls = t.m.with(|x| x.key_calls);
            return Err(format!("{what}: {calls} calls for the key copy, {}; {why}; {:?}", status_line(&t.s), h.status()));
        }
    }

    /// Until the till is linked and has read the shop's data once.
    fn linked(t: &T, h: &SyncHandle) -> Result<(), String> {
        linked_within(t, h, CEILING)
    }

    fn linked_within(t: &T, h: &SyncHandle, ceiling: Duration) -> Result<(), String> {
        let steps = || {
            let mut tables: Vec<String> = t.m.with(|x| x.reads.keys().map(|k| format!("read {k}")).collect());
            tables.sort();
            std::iter::once(format!("{:?}", h.status().phase)).chain(tables).collect()
        };
        follow(t, h, "a start", ceiling, steps, || {
            let st = h.status();
            st.phase == Phase::Linked && st.pulls >= 1
        })
    }

    /// Until `ok`, as long as the till sends the key or a bill once more.
    #[track_caller]
    fn until(t: &T, h: &SyncHandle, what: &str, ok: impl FnMut() -> bool) {
        let steps = || t.m.with(|x| vec![format!("call {}", x.key_calls), format!("bill {}", x.sales.len())]);
        if let Err(why) = follow(t, h, what, CEILING, steps, ok) {
            panic!("{why}");
        }
    }

    #[test]
    fn a_start_that_stands_still_or_takes_too_long_is_none() {
        let s = Duration::from_secs;
        let step = |n: u64| vec![format!("step {n}")];
        // one new step every nine seconds: alive, and still ended by the ceiling
        let mut slow = Steps::default();
        for n in 0..=2 {
            assert_eq!(slow.look(s(n * 9), step(n)), Ok(()));
        }
        assert!(slow.look(s(19), step(3)).is_ok());
        assert!(slow.look(s(20), step(4)).unwrap_err().contains("took too long"));
        // a slow one that still got on at 17 s and then stood still: the quiet is seen only under a higher ceiling
        for (ceiling, ends, why) in [(CEILING, 20, "took too long"), (AGAIN_CEILING, 27, "nothing new")] {
            let mut late = Steps { ceiling, ..Steps::default() };
            assert_eq!((late.look(s(9), step(0)), late.look(s(17), step(1))), (Ok(()), Ok(())));
            assert_eq!(late.look(s(ends - 1), step(1)), Ok(()));
            assert!(late.look(s(ends), step(1)).unwrap_err().contains(why));
        }
        // the same steps over and over are no progress
        let mut round = Steps::default();
        for at in 0..10 {
            assert_eq!(round.look(s(at), [step(0), step(1)].concat()), Ok(()));
        }
        assert!(round.look(s(10), [step(0), step(1)].concat()).unwrap_err().contains("nothing new"));
        // and nothing at all is none either
        assert!(Steps::default().look(s(10), vec![]).is_err());
    }

    /// Only for the test below, whose wait has to end by the quiet: on a slow test machine the till still read new
    /// tables at 17.3 s, and `CEILING` came before the ten quiet seconds were over.
    const AGAIN_CEILING: Duration = Duration::from_secs(60);

    /// The real till against a server that never gives the products: it tries again and again, and is not taken for
    /// one that gets on.
    #[test]
    fn a_till_that_only_tries_again_is_not_linked() {
        let t = setup("again", |s| s.broken = Some("products"));
        let h = sync::start(test_spec(&t.dir, &t.m.url, fast_knobs()).unwrap()).unwrap();
        h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
        let why = linked_within(&t, &h, AGAIN_CEILING).unwrap_err();
        assert!(why.contains("nothing new happened") && why.contains("read products"), "{why}");
        done(t, h);
    }

    #[track_caller]
    fn deposited(t: &T, h: &SyncHandle) {
        until(t, h, "the key copy written down", || t.s.setting(DONE_UNIX).is_some());
    }

    fn versions(t: &T) -> usize {
        t.m.with(|x| x.key_store.values().map(Vec::len).sum())
    }

    /// Nothing that looks like the key in --status, settings, the waiting list or the
    /// sync status; nothing malformed received, nothing echoed, the RPC never called.
    fn no_key_anywhere(t: &T, h: &SyncHandle) {
        let forms = key_forms(&t.dir);
        assert_eq!(forms.len(), 6);
        let rep = status_report(&t.s, &t.dir, &t.m.url, true, SystemClock { offset_minutes: 330 }.now().unix);
        let shown = everything_shown(&t.s, h).unwrap();
        for k in &forms {
            assert!(!rep.contains(k.as_str()) && !shown.contains(k.as_str()), "key text found");
        }
        t.m.with(|x| assert_eq!((x.key_bad, x.key_echoed, x.key_rpc_direct), (0, 0, 0)));
    }

    fn sell(t: &mut T) {
        let now = SystemClock { offset_minutes: 330 }.now();
        if t.s.shift().is_none() {
            t.s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 0, count_skipped: false }).unwrap();
        }
        let p = t.s.search_products("Item", 1).0.remove(0);
        let mut b = Bill { lines: vec![], discount: 0, customer_id: None, mode: t.s.tax_mode() };
        b.add(Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost });
        let total = b.totals().total;
        t.s.save_bill(now, b, vec![(Method::Cash, total)], 0).unwrap();
    }

    fn done(t: T, h: SyncHandle) {
        h.stop();
        drop(t.s);
        let _ = std::fs::remove_dir_all(&t.dir);
    }

    #[test]
    fn deposited_once_per_start_server_holds_one_version() {
        let t = setup("once", |_| {});
        let h = start(&t);
        deposited(&t, &h);
        assert_eq!((versions(&t), t.m.with(|x| x.key_calls)), (1, 1));
        let dev = t.s.setting("device_id").unwrap();
        let key = crate::secure::database_key(&t.dir, &key_source(&t.dir)).unwrap();
        assert_eq!(t.m.with(|x| x.key_store[&dev].clone()), vec![mock::key_fingerprint(&dev, key.bytes())], "the server got THIS till's key");
        assert_eq!(t.s.setting(DONE_VERSION).as_deref(), Some("1"));
        assert!(status_line(&t.s).starts_with("deposited ") && status_line(&t.s).ends_with(", version 1"));
        no_key_anywhere(&t, &h);
        // within this start: never sent again
        h.wake();
        std::thread::sleep(Duration::from_millis(800));
        assert_eq!(t.m.with(|x| x.key_calls), 1);
        h.stop();
        // next start: sent once more, answered duplicate, still one version on the server
        let h = start(&t);
        until(&t, &h, "a second call", || t.m.with(|x| x.key_calls) >= 2);
        std::thread::sleep(Duration::from_millis(800));
        assert_eq!((versions(&t), t.m.with(|x| x.key_calls), t.m.with(|x| x.key_deposits)), (1, 2, 1));
        assert_eq!(t.s.setting(DONE_VERSION).as_deref(), Some("1"));
        no_key_anywhere(&t, &h);
        done(t, h);
    }

    #[test]
    fn rotated_wrap_key_rewraps_at_the_next_start() {
        let t = setup("rewrap", |_| {});
        let h = start(&t);
        deposited(&t, &h);
        assert_eq!(t.m.with(|x| (x.key_rewraps, x.key_wrap_gen.values().copied().collect::<Vec<_>>())), (0, vec![1]));
        h.stop();
        // the owner rotates the server's wrapping key; the till is restarted
        t.m.with(|x| x.wrap_gen = 2);
        let h = start(&t);
        until(&t, &h, "the key wrapped anew", || t.m.with(|x| x.key_rewraps) == 1);
        assert_eq!((versions(&t), t.m.with(|x| x.key_wrap_gen.values().copied().collect::<Vec<_>>())), (1, vec![2]));
        no_key_anywhere(&t, &h);
        done(t, h);
    }

    #[test]
    fn duplicate_counts_as_deposited() {
        let mut t = setup("dup", |_| {});
        // an earlier deposit whose answer never arrived: the server already holds the key
        let dev = crate::link::device_id(&mut t.s).unwrap();
        let key = crate::secure::database_key(&t.dir, &key_source(&t.dir)).unwrap();
        t.m.with(|x| {
            x.key_store.insert(dev.clone(), vec![mock::key_fingerprint(&dev, key.bytes())]);
        });
        let h = start(&t);
        deposited(&t, &h);
        assert_eq!((versions(&t), t.m.with(|x| x.key_deposits), t.s.setting(DONE_VERSION).as_deref()), (1, 0, Some("1")));
        no_key_anywhere(&t, &h);
        done(t, h);
    }

    #[test]
    fn retried_after_a_dropped_answer_and_stored_once() {
        let t = setup("drop", |x| x.key_script.extend([KeyFault::DropBefore, KeyFault::BadGateway, KeyFault::DropAfter]));
        let h = start(&t);
        deposited(&t, &h);
        // 1 no answer, 2 bad gateway, 3 stored + answer lost, 4 duplicate -> done
        assert_eq!((versions(&t), t.m.with(|x| x.key_calls)), (1, 4));
        no_key_anywhere(&t, &h);
        done(t, h);
    }

    #[test]
    fn server_not_ready_is_quiet_and_billing_goes_on() {
        let mut t = setup("notready", |x| x.wrap_key_missing = true);
        let h = start(&t);
        for _ in 0..3 {
            sell(&mut t);
        }
        h.wake();
        until(&t, &h, "all bills sent", || owed(&t.s) == 0);
        assert_eq!(t.m.with(|x| x.sales.len()), 3, "bills sent while the key copy waits");
        until(&t, &h, "a second call, slowly", || t.m.with(|x| x.key_calls) >= 2);
        let st = h.status();
        assert!(st.error.is_empty() && st.stopped.is_empty(), "nothing for the cashier: {st:?}");
        let rep = status_report(&t.s, &t.dir, &t.m.url, true, 0);
        assert!(rep.contains("spare key copy:   not stored yet (server not ready)"), "{rep}");
        assert_eq!(versions(&t), 0);
        no_key_anywhere(&t, &h);
        // the owner sets the secret: the next slow try stores it
        t.m.with(|x| x.wrap_key_missing = false);
        deposited(&t, &h);
        assert_eq!(versions(&t), 1);
        done(t, h);
    }

    #[test]
    fn function_down_does_not_touch_billing() {
        let mut t = setup("down", |x| x.key_fn_down = true);
        let h = start(&t);
        for _ in 0..4 {
            sell(&mut t);
        }
        h.wake();
        until(&t, &h, "all bills sent", || owed(&t.s) == 0);
        assert_eq!(t.m.with(|x| x.sales.len()), 4);
        until(&t, &h, "a second call", || t.m.with(|x| x.key_calls) >= 2);
        assert!(status_line(&t.s).starts_with("not stored yet (will try again: "), "{}", status_line(&t.s));
        let st = h.status();
        assert!(st.error.is_empty() && st.stopped.is_empty(), "{st:?}");
        no_key_anywhere(&t, &h);
        t.m.with(|x| x.key_fn_down = false);
        deposited(&t, &h);
        done(t, h);
    }

    #[test]
    fn only_over_tls() {
        let cfg = crate::config::Config { url: "http://example.com".into(), anon_key: "k".into() };
        let api = crate::api::Api::new(&crate::config::Config::new("http://127.0.0.1:9", "k").unwrap(), "d", Duration::from_secs(1)).unwrap();
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let r = rt.block_on(send(&api, &cfg, "t", "d", SecretBytes::new(vec![1; 32])));
        assert!(r.unwrap_err().contains("TLS"));
    }
}
