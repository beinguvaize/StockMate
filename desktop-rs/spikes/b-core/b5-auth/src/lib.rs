//! B5: sign-in pass renewal, crash-safe.
//!  * ONE renewal path, behind a mutex; callers re-check the store after taking it.
//!  * The new pair is persisted (atomically) BEFORE anyone uses it.
//!  * A refresh whose reply was lost keeps the OLD refresh token; the server's
//!    "parent of active returns active" rule makes resending it safe.

pub mod harness;
pub mod mock;

use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Session {
    pub access: String,
    pub access_exp_ms: u64,
    pub refresh: String,
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as u64
}

impl Session {
    fn to_json(&self) -> String {
        serde_json::json!({"a": self.access, "e": self.access_exp_ms, "r": self.refresh}).to_string()
    }
    fn from_json(s: &str) -> Option<Session> {
        let v: serde_json::Value = serde_json::from_str(s).ok()?;
        Some(Session { access: v["a"].as_str()?.into(), access_exp_ms: v["e"].as_u64()?, refresh: v["r"].as_str()?.into() })
    }
}

pub trait Store: Send + Sync {
    fn load(&self) -> Option<Session>;
    fn save(&self, s: &Session) -> Result<(), String>;
    fn name(&self) -> &'static str;
}

/// File stand-in: write to a temp file, fsync, rename over (atomic on APFS/NTFS), fsync dir.
pub struct FileStore(pub std::path::PathBuf);
impl Store for FileStore {
    fn load(&self) -> Option<Session> {
        Session::from_json(&std::fs::read_to_string(&self.0).ok()?)
    }
    fn save(&self, s: &Session) -> Result<(), String> {
        let tmp = self.0.with_extension("tmp");
        let mut f = std::fs::File::create(&tmp).map_err(|e| e.to_string())?;
        f.write_all(s.to_json().as_bytes()).map_err(|e| e.to_string())?;
        f.sync_all().map_err(|e| e.to_string())?;
        std::fs::rename(&tmp, &self.0).map_err(|e| e.to_string())?;
        if let Some(d) = self.0.parent() { if let Ok(df) = std::fs::File::open(d) { let _ = df.sync_all(); } }
        Ok(())
    }
    fn name(&self) -> &'static str { "file (atomic rename)" }
}

/// OS credential store via the `keyring` crate (macOS Keychain / Windows Credential Manager).
pub struct KeyringStore(pub keyring::Entry);
impl KeyringStore {
    pub fn new(service: &str, user: &str) -> Result<Self, String> {
        keyring::Entry::new(service, user).map(KeyringStore).map_err(|e| e.to_string())
    }
    pub fn delete(&self) { let _ = self.0.delete_credential(); }
}
impl Store for KeyringStore {
    fn load(&self) -> Option<Session> {
        Session::from_json(&self.0.get_password().ok()?)
    }
    fn save(&self, s: &Session) -> Result<(), String> {
        self.0.set_password(&s.to_json()).map_err(|e| e.to_string())
    }
    fn name(&self) -> &'static str { "keyring (OS credential store)" }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum KillAt {
    BeforeSend,
    AfterSendBeforeReply,
    AfterReplyBeforeSave,
    AfterSave,
}

#[derive(Debug, PartialEq, Eq)]
pub enum AuthError {
    /// The process "died" here (simulated); the caller throws the client away.
    Killed,
    /// Server revoked the session: the user must sign in again.
    Revoked(String),
    /// Network trouble during refresh; the OLD refresh token is kept.
    Transport(String),
    NoSession,
}

pub struct Client {
    pub addr: String,
    store: Box<dyn Store>,
    renew: Mutex<()>,
    dead: AtomicBool,
    /// kill the n-th refresh (1-based) at this point
    kill: Mutex<Option<(u64, KillAt)>>,
    pub refreshes: AtomicU64,
}

fn http(addr: &str, req: &str, read: bool) -> Result<(u16, String), String> {
    let mut s = TcpStream::connect(addr).map_err(|e| e.to_string())?;
    s.set_read_timeout(Some(Duration::from_secs(2))).ok();
    s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
    if !read {
        // Give the server time to read and act, then vanish without reading the reply.
        std::thread::sleep(Duration::from_millis(15));
        return Err("killed before reply".into());
    }
    let mut b = String::new();
    s.read_to_string(&mut b).map_err(|e| e.to_string())?;
    let code = b.split_whitespace().nth(1).and_then(|c| c.parse().ok()).ok_or("no status")?;
    Ok((code, b.split("\r\n\r\n").nth(1).unwrap_or("").to_string()))
}

impl Client {
    pub fn new(addr: &str, store: Box<dyn Store>) -> Client {
        Client { addr: addr.into(), store, renew: Mutex::new(()), dead: AtomicBool::new(false), kill: Mutex::new(None), refreshes: AtomicU64::new(0) }
    }
    pub fn arm_kill(&self, nth: u64, at: KillAt) {
        *self.kill.lock().unwrap() = Some((nth, at));
    }
    pub fn is_dead(&self) -> bool {
        self.dead.load(Ordering::SeqCst)
    }
    fn die(&self) -> AuthError {
        self.dead.store(true, Ordering::SeqCst);
        AuthError::Killed
    }
    fn should_kill(&self, n: u64, at: KillAt) -> bool {
        matches!(*self.kill.lock().unwrap(), Some((k, a)) if k == n && a == at)
    }

    /// A valid access token; renews through the single path when needed.
    pub fn access_token(&self) -> Result<String, AuthError> {
        if self.is_dead() { return Err(AuthError::Killed); }
        let s = self.store.load().ok_or(AuthError::NoSession)?;
        if s.access_exp_ms > now_ms() + 5 { return Ok(s.access); }
        let _g = self.renew.lock().unwrap();
        if self.is_dead() { return Err(AuthError::Killed); }
        // Someone may have renewed while we waited: re-read the store, not memory.
        let s = self.store.load().ok_or(AuthError::NoSession)?;
        if s.access_exp_ms > now_ms() + 5 { return Ok(s.access); }
        let n = self.refreshes.fetch_add(1, Ordering::SeqCst) + 1;
        if self.should_kill(n, KillAt::BeforeSend) { return Err(self.die()); }
        let body = serde_json::json!({"refresh_token": s.refresh}).to_string();
        let req = format!("POST /auth/v1/token?grant_type=refresh_token HTTP/1.1\r\nHost: x\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        let kill_mid = self.should_kill(n, KillAt::AfterSendBeforeReply);
        let res = http(&self.addr, &req, !kill_mid);
        if kill_mid { return Err(self.die()); }
        let (code, body) = res.map_err(AuthError::Transport)?;
        if self.should_kill(n, KillAt::AfterReplyBeforeSave) { return Err(self.die()); }
        let v: serde_json::Value = serde_json::from_str(&body).map_err(|e| AuthError::Transport(e.to_string()))?;
        if code != 200 {
            let e = v["error_code"].as_str().unwrap_or("").to_string();
            return Err(if e.contains("revoked") || e.contains("already_used") || e.contains("not_found") { AuthError::Revoked(e) } else { AuthError::Transport(e) });
        }
        let new = Session {
            access: v["access_token"].as_str().unwrap().into(),
            access_exp_ms: now_ms() + v["expires_in_ms"].as_u64().unwrap(),
            refresh: v["refresh_token"].as_str().unwrap().into(),
        };
        // Persist BEFORE use. If this fails we must not use the new pair from memory only.
        self.store.save(&new).map_err(AuthError::Transport)?;
        if self.should_kill(n, KillAt::AfterSave) { return Err(self.die()); }
        Ok(new.access)
    }

    /// An API call; on 401 it forces one renewal and retries once.
    pub fn api(&self) -> Result<(), AuthError> {
        for _ in 0..3 {
            let at = self.access_token()?;
            let req = format!("GET /rest/v1/x HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {at}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            match http(&self.addr, &req, true) {
                Ok((200, _)) => return Ok(()),
                Ok((401, _)) => {
                    // Access expired between check and use: mark it expired and renew.
                    let _g = self.renew.lock().unwrap();
                    if let Some(mut s) = self.store.load() {
                        if s.access == at { s.access_exp_ms = 0; self.store.save(&s).map_err(AuthError::Transport)?; }
                    }
                }
                Ok((c, b)) => return Err(AuthError::Transport(format!("{c} {b}"))),
                Err(e) => return Err(AuthError::Transport(e)),
            }
        }
        Err(AuthError::Transport("401 three times".into()))
    }
}
