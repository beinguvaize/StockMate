//! Local mock of the auth server's refresh-token rule (127.0.0.1 only, no real server).
//!
//! Rule implemented (Supabase docs, "User sessions" -> Refresh tokens,
//! https://supabase.com/docs/guides/auth/sessions, read 12 Dec 2026):
//!  * a refresh token can be used once; using it returns a NEW access + refresh pair;
//!  * reuse within the reuse interval (default 10 s) is allowed - we answer with the
//!    session's current active pair (the docs do not say what is returned; assumed);
//!  * reusing the PARENT of the currently active refresh token returns the active
//!    token (the docs: covers "clients that lost a response due to network problems");
//!  * any other reuse terminates the session: every refresh token of it is revoked.
//! `Rule::IntervalOnly` drops the parent exception, to show what it protects.
//! Time is scaled: the interval is a parameter (e.g. 120 ms standing in for 10 s).

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rule {
    Documented,
    IntervalOnly,
}

struct Rt {
    session: u32,
    parent: Option<String>,
    used_at: Option<Instant>,
    child: Option<String>,
}

#[derive(Default)]
pub struct State {
    rts: HashMap<String, Rt>,
    access: HashMap<String, (u32, Instant)>,
    revoked: HashMap<u32, String>,
    active: HashMap<u32, String>,
    next: u64,
    pub stats: HashMap<&'static str, u64>,
}

pub struct Mock {
    pub addr: String,
    pub state: Arc<Mutex<State>>,
}

pub struct Cfg {
    pub rule: Rule,
    pub reuse_interval: Duration,
    pub access_ttl: Duration,
}

impl State {
    fn issue(&mut self, session: u32, parent: Option<String>, ttl: Duration) -> (String, String) {
        self.next += 1;
        let rt = format!("rt-{session}-{}", self.next);
        let at = format!("at-{session}-{}", self.next);
        self.rts.insert(rt.clone(), Rt { session, parent: parent.clone(), used_at: None, child: None });
        if let Some(p) = parent { self.rts.get_mut(&p).unwrap().child = Some(rt.clone()); }
        self.active.insert(session, rt.clone());
        self.access.insert(at.clone(), (session, Instant::now() + ttl));
        (at, rt)
    }
    /// "Sign in": a new session. Returns (access, refresh).
    pub fn sign_in(&mut self, session: u32, ttl: Duration) -> (String, String) {
        self.issue(session, None, ttl)
    }
    pub fn is_revoked(&self, session: u32) -> Option<String> {
        self.revoked.get(&session).cloned()
    }
    fn fresh_access(&mut self, session: u32, ttl: Duration) -> String {
        self.next += 1;
        let at = format!("at-{session}-{}", self.next);
        self.access.insert(at.clone(), (session, Instant::now() + ttl));
        at
    }
    fn refresh(&mut self, token: &str, cfg: &Cfg) -> Result<(String, String), String> {
        let Some(rt) = self.rts.get(token) else { return Err("refresh_token_not_found".into()) };
        let session = rt.session;
        if self.revoked.contains_key(&session) { return Err("session_revoked".into()); }
        match rt.used_at {
            None => {
                self.rts.get_mut(token).unwrap().used_at = Some(Instant::now());
                *self.stats.entry("rotated").or_default() += 1;
                Ok(self.issue(session, Some(token.to_string()), cfg.access_ttl))
            }
            Some(t) => {
                let active = self.active[&session].clone();
                let is_parent_of_active = self.rts[&active].parent.as_deref() == Some(token);
                if t.elapsed() <= cfg.reuse_interval {
                    *self.stats.entry("reuse_in_interval").or_default() += 1;
                    Ok((self.fresh_access(session, cfg.access_ttl), active))
                } else if cfg.rule == Rule::Documented && is_parent_of_active {
                    *self.stats.entry("parent_reuse_returned_active").or_default() += 1;
                    Ok((self.fresh_access(session, cfg.access_ttl), active))
                } else {
                    *self.stats.entry("REVOKED").or_default() += 1;
                    let why = format!("reuse of {token} outside interval (used {:?} ago, active {active})", t.elapsed());
                    self.revoked.insert(session, why.clone());
                    Err(format!("refresh_token_already_used: session revoked: {why}"))
                }
            }
        }
    }
    fn check_access(&mut self, at: &str) -> bool {
        match self.access.get(at) {
            Some((s, exp)) => !self.revoked.contains_key(s) && Instant::now() < *exp,
            None => false,
        }
    }
}

pub fn start(cfg: Cfg) -> Mock {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap().to_string();
    let state = Arc::new(Mutex::new(State::default()));
    let s2 = state.clone();
    let cfg = Arc::new(cfg);
    std::thread::spawn(move || {
        for c in l.incoming().flatten() {
            let (s, cfg) = (s2.clone(), cfg.clone());
            std::thread::spawn(move || handle(c, s, cfg));
        }
    });
    Mock { addr, state }
}

fn reply(mut s: &TcpStream, code: u16, body: &str) {
    let _ = write!(s, "HTTP/1.1 {code} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
}

fn handle(c: TcpStream, st: Arc<Mutex<State>>, cfg: Arc<Cfg>) {
    let mut rd = BufReader::new(&c);
    let mut first = String::new();
    if rd.read_line(&mut first).is_err() { return; }
    let (mut len, mut auth) = (0usize, String::new());
    loop {
        let mut l = String::new();
        if rd.read_line(&mut l).is_err() { return; }
        let t = l.trim_end();
        if t.is_empty() { break; }
        let low = t.to_ascii_lowercase();
        if let Some(v) = low.strip_prefix("content-length:") { len = v.trim().parse().unwrap_or(0); }
        if low.starts_with("authorization: bearer ") { auth = t[22..].trim().to_string(); }
    }
    let mut body = vec![0; len];
    if rd.read_exact(&mut body).is_err() { return; }
    if first.starts_with("POST /auth/v1/token") {
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let r = st.lock().unwrap().refresh(v["refresh_token"].as_str().unwrap_or(""), &cfg);
        match r {
            Ok((at, rt)) => reply(&c, 200, &serde_json::json!({"access_token": at, "refresh_token": rt, "expires_in_ms": cfg.access_ttl.as_millis() as u64}).to_string()),
            Err(e) => reply(&c, 400, &serde_json::json!({"error_code": e}).to_string()),
        }
    } else {
        let ok = st.lock().unwrap().check_access(&auth);
        if ok { reply(&c, 200, "{\"ok\":true}") } else { reply(&c, 401, "{\"code\":\"PGRST301\"}") }
    }
}
