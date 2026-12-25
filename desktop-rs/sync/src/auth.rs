//! The shop sign-in: email + password typed on the till's sign-in screen, once per PC.
//!
//! * The password goes to the server in one request and is then dropped. It is never
//!   stored, printed or logged.
//! * The long-lived refresh token is kept in the OS credential store (Windows Credential
//!   Manager / macOS Keychain) under the same service as the database key. The access
//!   token lives in memory only.
//! * Renewal is single-flight (proof b5-auth): one renewal at a time behind a lock;
//!   whoever waited re-checks first. A renewed pair is SAVED before it is used. If the
//!   till dies after the server rotated the token but before the save, the next start
//!   sends the OLD refresh token again; the server's rules (reuse interval, and "the
//!   parent of the active token returns the active token") answer with the active pair,
//!   so the till is not signed out. Proven against the mock (`mock/`).

use crate::api::{reason, Api, Reply};
use serde_json::Value;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// Where the refresh token is kept.
pub trait SecretStore: Send + Sync {
    fn load(&self) -> Result<Option<String>, String>;
    fn save(&self, v: &str) -> Result<(), String>;
    fn clear(&self) -> Result<(), String>;
}

/// The OS credential store.
pub struct KeyringSecret(pub keyring::Entry);

impl SecretStore for KeyringSecret {
    fn load(&self) -> Result<Option<String>, String> {
        match self.0.get_password() {
            Ok(v) => Ok(Some(v)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(e) => Err(e.to_string()),
        }
    }
    fn save(&self, v: &str) -> Result<(), String> {
        self.0.set_password(v).map_err(|e| e.to_string())
    }
    fn clear(&self) -> Result<(), String> {
        match self.0.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(e) => Err(e.to_string()),
        }
    }
}

/// TEST ONLY (self-test, chaos test): a file in the test folder, replaced atomically
/// (write a temp file, sync, rename over) so a kill never leaves half a token.
pub struct FileSecret(pub PathBuf);

impl SecretStore for FileSecret {
    fn load(&self) -> Result<Option<String>, String> {
        match std::fs::read_to_string(&self.0) {
            Ok(v) => Ok(Some(v)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.to_string()),
        }
    }
    fn save(&self, v: &str) -> Result<(), String> {
        use std::io::Write;
        let tmp = self.0.with_extension("tmp");
        let mut f = std::fs::File::create(&tmp).map_err(|e| e.to_string())?;
        f.write_all(v.as_bytes()).map_err(|e| e.to_string())?;
        f.sync_all().map_err(|e| e.to_string())?;
        std::fs::rename(&tmp, &self.0).map_err(|e| e.to_string())
    }
    fn clear(&self) -> Result<(), String> {
        match std::fs::remove_file(&self.0) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e.to_string()),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AuthError {
    /// Nobody has signed in on this PC (or the session was cleared).
    NoSession,
    /// Wrong email or password (the server's words).
    BadLogin(String),
    /// The server ended the session (password changed, user removed, token reused):
    /// sign in again. Waiting bills stay on the PC.
    Revoked(String),
    /// No answer / server trouble: try later. The stored token is kept.
    Transport(String),
    /// The credential store failed (the OS's words).
    Store(String),
}

impl std::fmt::Display for AuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AuthError::NoSession => write!(f, "not signed in on this PC"),
            AuthError::BadLogin(m) => write!(f, "sign-in refused: {m}"),
            AuthError::Revoked(m) => write!(f, "the server ended this sign-in: {m}"),
            AuthError::Transport(m) => write!(f, "no answer from the server: {m}"),
            AuthError::Store(m) => write!(f, "the credential store failed: {m}"),
        }
    }
}

struct Mem {
    access: Option<(String, Instant)>,
}

pub struct Auth {
    store: Box<dyn SecretStore>,
    mem: tokio::sync::Mutex<Mem>,
    /// Renew this long before the server's expiry.
    margin: Duration,
}

/// What a sign-in or renewal gave back (the user id is not secret).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Signed {
    pub user_id: String,
}

fn stored(refresh: &str, user: &str) -> String {
    serde_json::json!({ "r": refresh, "u": user }).to_string()
}

fn parse_stored(s: &str) -> Option<(String, String)> {
    let v: Value = serde_json::from_str(s).ok()?;
    Some((v["r"].as_str()?.to_string(), v["u"].as_str().unwrap_or("").to_string()))
}

/// GoTrue's answer to a token request -> (access, expires_in seconds, refresh, user id).
fn token_answer(body: &str) -> Option<(String, u64, String, String)> {
    let v: Value = serde_json::from_str(body).ok()?;
    Some((
        v["access_token"].as_str()?.to_string(),
        v["expires_in"].as_u64().unwrap_or(3600),
        v["refresh_token"].as_str()?.to_string(),
        v["user"]["id"].as_str().unwrap_or("").to_string(),
    ))
}

async fn by_password(api: &Api, email: &str, password: &str) -> Reply {
    let body = serde_json::json!({ "email": email.trim(), "password": password }).to_string();
    api.auth_token("password", &body).await
}

fn refused(r: Reply) -> AuthError {
    match r {
        Reply::Http(s, b) if s == 429 || s >= 500 => AuthError::Transport(format!("HTTP {s}: {}", reason(&b))),
        Reply::Http(s, b) => AuthError::BadLogin(format!("HTTP {s}: {}", reason(&b))),
        Reply::NoConnect(w) | Reply::Lost(w) => AuthError::Transport(w),
    }
}

impl Auth {
    pub fn new(store: Box<dyn SecretStore>) -> Auth {
        Auth { store, mem: tokio::sync::Mutex::new(Mem { access: None }), margin: Duration::from_secs(60) }
    }

    /// Short expiry margin for tests whose tokens live a few seconds.
    pub fn with_margin(mut self, margin: Duration) -> Auth {
        self.margin = margin;
        self
    }

    /// Is a refresh token stored on this PC?
    pub fn has_session(&self) -> bool {
        matches!(self.store.load(), Ok(Some(_)))
    }

    /// The signed-in user's id, if a session is stored.
    // Not called by the till; kept from before the crate split.
    #[allow(dead_code)]
    pub fn user_id(&self) -> Option<String> {
        self.store.load().ok().flatten().and_then(|s| parse_stored(&s)).map(|(_, u)| u)
    }

    fn deadline(&self, expires_in: u64) -> Instant {
        let life = Duration::from_secs(expires_in);
        Instant::now() + life.saturating_sub(self.margin).max(Duration::from_millis(200))
    }

    /// Email + password -> a session, saved before it is used. The password is only
    /// in this call's request body.
    pub async fn sign_in(&self, api: &Api, email: &str, password: &str) -> Result<Signed, AuthError> {
        let reply = by_password(api, email, password).await;
        let mut mem = self.mem.lock().await;
        match reply {
            Reply::Http(200, b) => {
                let (access, exp, refresh, user) = token_answer(&b).ok_or_else(|| AuthError::Transport("the sign-in answer could not be read".into()))?;
                self.store.save(&stored(&refresh, &user)).map_err(AuthError::Store)?;
                mem.access = Some((access, self.deadline(exp)));
                Ok(Signed { user_id: user })
            }
            other => Err(refused(other)),
        }
    }

    /// Asks the server only whether this login and password are right. The till stays signed in as
    /// it is: what the server hands out is dropped.
    pub async fn confirm(&self, api: &Api, email: &str, password: &str) -> Result<Signed, AuthError> {
        self.for_once(api, email, password).await.map(|(_, who)| who)
    }

    /// An access token for one thing that needs a fresh sign-in. The till stays signed in as it is.
    pub async fn for_once(&self, api: &Api, email: &str, password: &str) -> Result<(String, Signed), AuthError> {
        match by_password(api, email, password).await {
            Reply::Http(200, b) => {
                let (access, _, _, user) = token_answer(&b).ok_or_else(|| AuthError::Transport("the sign-in answer could not be read".into()))?;
                Ok((access, Signed { user_id: user }))
            }
            other => Err(refused(other)),
        }
    }

    /// A valid access token, renewing through the single path when needed.
    pub async fn token(&self, api: &Api) -> Result<String, AuthError> {
        let mut mem = self.mem.lock().await;
        if let Some((a, until)) = &mem.access {
            if Instant::now() < *until {
                return Ok(a.clone());
            }
        }
        // Holding the lock: nobody else renews meanwhile. Read the STORE, not memory: it
        // holds the newest token that was saved, even by a run that died afterwards.
        let saved = self.store.load().map_err(AuthError::Store)?.ok_or(AuthError::NoSession)?;
        let (refresh, user) = parse_stored(&saved).ok_or_else(|| AuthError::Store("the saved sign-in is unreadable".into()))?;
        let body = serde_json::json!({ "refresh_token": refresh }).to_string();
        match api.auth_token("refresh_token", &body).await {
            Reply::Http(200, b) => {
                let (access, exp, new_refresh, new_user) = token_answer(&b).ok_or_else(|| AuthError::Transport("the renewal answer could not be read".into()))?;
                let user = if new_user.is_empty() { user } else { new_user };
                // Persist BEFORE use. If this fails, the new pair is not used at all.
                self.store.save(&stored(&new_refresh, &user)).map_err(AuthError::Store)?;
                mem.access = Some((access.clone(), self.deadline(exp)));
                Ok(access)
            }
            Reply::Http(s, b) if s == 429 || s >= 500 => Err(AuthError::Transport(format!("HTTP {s}: {}", reason(&b)))),
            Reply::Http(s, b) => {
                let v: Value = serde_json::from_str(&b).unwrap_or(Value::Null);
                let code = v["error_code"].as_str().or(v["code"].as_str()).unwrap_or("").to_string();
                let msg = reason(&b);
                let revoked = s == 400 || s == 401 || s == 403 || code.contains("refresh_token") || code.contains("session");
                if revoked {
                    Err(AuthError::Revoked(format!("HTTP {s}: {msg}")))
                } else {
                    Err(AuthError::Transport(format!("HTTP {s}: {msg}")))
                }
            }
            // The answer was lost: the OLD token stays saved; sending it again is safe.
            Reply::NoConnect(w) | Reply::Lost(w) => Err(AuthError::Transport(w)),
        }
    }

    /// The server did not accept `token` (401): forget it so the next call renews.
    pub async fn expire(&self, token: &str) {
        let mut mem = self.mem.lock().await;
        if mem.access.as_ref().map(|(a, _)| a == token).unwrap_or(false) {
            mem.access = None;
        }
    }

    /// Forgets the session on this PC (memory and credential store).
    pub async fn forget(&self) -> Result<(), AuthError> {
        self.mem.lock().await.access = None;
        self.store.clear().map_err(AuthError::Store)
    }
}
