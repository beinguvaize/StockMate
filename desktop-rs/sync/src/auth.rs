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

use crate::api::{short, whole_reason, word, Api, Reply, HIDDEN};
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
    /// The server said no to a sign-in for another reason (its code and words).
    Refused(String),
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
            AuthError::BadLogin(m) | AuthError::Refused(m) => write!(f, "sign-in refused: {m}"),
            AuthError::Revoked(m) => write!(f, "the server ended this sign-in: {m}"),
            AuthError::Transport(m) => write!(f, "no answer from the server: {m}"),
            AuthError::Store(m) => write!(f, "the credential store failed: {m}"),
        }
    }
}

/// Why a sign-in did not work, for the words on the screen. The reason itself is the text of
/// [`AuthError`]; what is not known for sure is `Other`, never a wrong password.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SignInNo {
    #[default]
    Other = 0,
    /// The email or the password is wrong.
    Wrong = 1,
    NoAnswer = 2,
    /// The server answered, but could not check it (5xx).
    Busy = 3,
    TooMany = 4,
    NotConfirmed = 5,
    SwitchedOff = 6,
    /// It was right, and this PC could not keep it.
    NotKept = 7,
    /// The server ended the sign-in that was here.
    Ended = 8,
}

impl SignInNo {
    pub fn of(e: &AuthError) -> SignInNo {
        match e {
            AuthError::BadLogin(_) => SignInNo::Wrong,
            AuthError::Refused(m) if m.contains("email_not_confirmed") => SignInNo::NotConfirmed,
            AuthError::Refused(m) if m.contains("user_banned") => SignInNo::SwitchedOff,
            AuthError::Refused(_) => SignInNo::Other,
            AuthError::Transport(m) if m.starts_with("HTTP 429") => SignInNo::TooMany,
            AuthError::Transport(m) if m.starts_with("HTTP ") => SignInNo::Busy,
            AuthError::Transport(_) => SignInNo::NoAnswer,
            AuthError::Store(_) => SignInNo::NotKept,
            AuthError::Revoked(_) | AuthError::NoSession => SignInNo::Ended,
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

/// The same text as it can stand in a request or an answer: in JSON, and in an address or a form.
fn written(secret: &str) -> [String; 3] {
    let json = serde_json::json!(secret).to_string();
    let form = secret.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect();
    [secret.into(), json[1..json.len() - 1].into(), form]
}

/// `text` as it was before it went through a web page (`&amp;`, `&#38;`, `&#x26;`), JSON (`\u0026`) or a
/// form (`+` for a space), also up to four times one after the other, in any order: every text on the
/// way back. A `+` that was one is a space then too, so the secret is compared like this as well.
fn undone(text: &str) -> Vec<String> {
    let mut all = vec![text.to_string()];
    let mut from = 0;
    for _ in 0..4 {
        let to = all.len();
        for i in from..to {
            for before in [without_entities(&all[i]), without_escapes(&all[i])] {
                if !all.contains(&before) {
                    all.push(before);
                }
            }
        }
        from = to;
    }
    all.iter().map(|s| s.replace('+', " ").to_lowercase()).collect()
}

fn without_entities(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(at) = rest.find('&') {
        out.push_str(&rest[..at]);
        rest = &rest[at + 1..];
        // the longest that is looked for: &#x10FFFF;
        let end = rest.bytes().take(12).position(|b| b == b';');
        match end.and_then(|e| Some((entity(&rest[..e])?, e + 1))).or_else(|| open_entity(rest)) {
            Some((c, len)) => {
                out.push(c);
                rest = &rest[len..];
            }
            None => out.push('&'),
        }
    }
    out + rest
}

fn entity(name: &str) -> Option<char> {
    Some(match name.to_ascii_lowercase().as_str() {
        "amp" => '&',
        "lt" => '<',
        "gt" => '>',
        "quot" => '"',
        "nbsp" => ' ',
        "apos" => '\'',
        "excl" => '!',
        "num" => '#',
        "dollar" => '$',
        "percnt" => '%',
        "lpar" => '(',
        "rpar" => ')',
        "ast" | "midast" => '*',
        "plus" => '+',
        "comma" => ',',
        "period" => '.',
        "sol" => '/',
        "colon" => ':',
        "semi" => ';',
        "equals" => '=',
        "quest" => '?',
        "commat" => '@',
        "lsqb" | "lbrack" => '[',
        "bsol" => '\\',
        "rsqb" | "rbrack" => ']',
        "hat" => '^',
        "lowbar" | "underbar" => '_',
        "grave" => '`',
        "lcub" | "lbrace" => '{',
        "verbar" | "vert" => '|',
        "rcub" | "rbrace" => '}',
        n => {
            let n = n.strip_prefix('#')?;
            let number = n.strip_prefix('x').map_or_else(|| n.parse().ok(), |hex| u32::from_str_radix(hex, 16).ok())?;
            char::from_u32(number)?
        }
    })
}

/// An entity at the start of `text` (after its `&`) that does not end with a `;`, and its length.
fn open_entity(text: &str) -> Option<(char, usize)> {
    let digits = |from: usize, ok: fn(&u8) -> bool| from + text.bytes().skip(from).take_while(ok).count();
    let len = match text.as_bytes() {
        [b'#', b'x' | b'X', ..] => digits(2, u8::is_ascii_hexdigit),
        [b'#', ..] => digits(1, u8::is_ascii_digit),
        _ => ["amp", "lt", "gt", "quot", "nbsp"].iter().find(|n| text.get(..n.len()).is_some_and(|t| t.eq_ignore_ascii_case(n)))?.len(),
    };
    Some((entity(&text[..len])?, len))
}

/// `\u0026`, `\"` and the like, as they stand in JSON.
fn without_escapes(text: &str) -> String {
    let mut out: Vec<u16> = Vec::new();
    let mut rest = text;
    while let Some(at) = rest.find('\\') {
        out.extend(rest[..at].encode_utf16());
        rest = &rest[at + 1..];
        let hex = |digits: usize| u16::from_str_radix(rest.get(1..=digits)?, 16).ok().map(|n| (n, digits + 1));
        let (c, len) = match rest.bytes().next() {
            Some(b'u' | b'U') => hex(4),
            Some(b'x') => hex(2),
            Some(b'n') => Some((10, 1)),
            Some(b'r') => Some((13, 1)),
            Some(b't') => Some((9, 1)),
            Some(b @ (b'"' | b'\'' | b'/' | b'\\')) => Some((b.into(), 1)),
            _ => None,
        }
        .unwrap_or((b'\\'.into(), 0));
        out.push(c);
        rest = &rest[len..];
    }
    out.extend(rest.encode_utf16());
    // a letter beyond \uFFFF is written as two
    String::from_utf16_lossy(&out)
}

/// (the server's words, its code) of a refused sign-in or renewal, for the screen. `secret` is what
/// was sent: a text with it, or with what looks like a request or a key, is not shown.
fn said(body: &str, secret: &str) -> (String, String) {
    let v: Value = serde_json::from_str(body).unwrap_or(Value::Null);
    let has_it = |s: &str| {
        let texts = undone(s);
        !secret.is_empty() && written(secret).iter().map(|w| w.replace('+', " ").to_lowercase()).any(|w| texts.iter().any(|t| t.contains(&w)))
    };
    let key = |w: &str| w.len() >= 12 && w.bytes().any(|b| b.is_ascii_digit()) && w.bytes().any(|b| b.is_ascii_alphabetic());
    let why = whole_reason(body);
    let hide = has_it(&why) || why.contains(['{', '=', '%']) || why.split(|c: char| !(c.is_ascii_alphanumeric() || "-_.".contains(c))).any(key);
    let code = word(&v["error_code"]).or(word(&v["code"])).filter(|c| !has_it(c) && !key(c)).unwrap_or_default();
    (if hide { HIDDEN.into() } else { short(&why) }, code)
}

fn refused(r: Reply, password: &str) -> AuthError {
    match r {
        Reply::Http(s, b) if s == 429 || s >= 500 => AuthError::Transport(format!("HTTP {s}: {}", said(&b, password).0)),
        Reply::Http(s, b) => {
            let (why, code) = said(&b, password);
            // older servers give only the words
            if code == "invalid_credentials" || (code.is_empty() && s == 400 && why == "Invalid login credentials") {
                AuthError::BadLogin(format!("HTTP {s}: {why}"))
            } else if code.is_empty() {
                AuthError::Refused(format!("HTTP {s}: {why}"))
            } else {
                AuthError::Refused(format!("HTTP {s}: {why} ({code})"))
            }
        }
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
            other => Err(refused(other, password)),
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
            other => Err(refused(other, password)),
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
            Reply::Http(s, b) if s == 429 || s >= 500 => Err(AuthError::Transport(format!("HTTP {s}: {}", said(&b, &refresh).0))),
            Reply::Http(s, b) => {
                let (msg, code) = said(&b, &refresh);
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

#[cfg(test)]
mod sign_in_words {
    use super::*;

    #[test]
    fn only_a_wrong_password_is_called_one() {
        let http = |s: u16, b: &str| SignInNo::of(&refused(Reply::Http(s, b.into()), "pw"));
        assert_eq!(http(400, r#"{"code":400,"error_code":"invalid_credentials","msg":"Invalid login credentials"}"#), SignInNo::Wrong);
        assert_eq!(http(400, r#"{"error":"invalid_grant","error_description":"Invalid login credentials"}"#), SignInNo::Wrong);
        assert_eq!(http(400, r#"{"code":400,"error_code":"email_not_confirmed","msg":"Email not confirmed"}"#), SignInNo::NotConfirmed);
        assert_eq!(http(400, r#"{"code":400,"error_code":"user_banned","msg":"User is banned"}"#), SignInNo::SwitchedOff);
        assert_eq!(http(400, r#"{"code":400,"error_code":"validation_failed","msg":"missing email or phone"}"#), SignInNo::Other);
        assert_eq!(http(401, r#"{"message":"Invalid API key"}"#), SignInNo::Other);
        assert_eq!(http(403, "<html>captive portal</html>"), SignInNo::Other);
        assert_eq!(http(429, r#"{"error_code":"over_request_rate_limit","msg":"Request rate limit reached"}"#), SignInNo::TooMany);
        assert_eq!(http(503, "<html></html>"), SignInNo::Busy);
        assert_eq!(SignInNo::of(&refused(Reply::NoConnect("refused".into()), "pw")), SignInNo::NoAnswer);
        assert_eq!(SignInNo::of(&refused(Reply::Lost("timed out".into()), "pw")), SignInNo::NoAnswer);
        assert_eq!(SignInNo::of(&AuthError::Store("full".into())), SignInNo::NotKept);
        assert_eq!(SignInNo::of(&AuthError::Revoked("HTTP 400: gone".into())), SignInNo::Ended);
        assert_eq!(http(400, r#"{"code":"email_not_confirmed","message":"Email not confirmed"}"#), SignInNo::NotConfirmed);
        assert_eq!(http(400, r#"{"code":"invalid_credentials","message":"Invalid login credentials"}"#), SignInNo::Wrong);
        // the reason itself is kept
        assert_eq!(refused(Reply::Http(422, r#"{"error_code":"new","msg":"words"}"#.into()), "pw").to_string(), "sign-in refused: HTTP 422: words (new)");
    }

    /// The words are cut for the screen after they were looked at, not before.
    #[test]
    fn a_password_across_the_cut_is_found() {
        let pw = "correct horse battery";
        for before in 280..=300 {
            let (why, _) = said(&serde_json::json!({ "msg": format!("{}{pw}", "a ".repeat(200).split_at(before).0) }).to_string(), pw);
            assert_eq!(why, HIDDEN, "{before}");
        }
        let long = "a ".repeat(400);
        assert_eq!(said(&serde_json::json!({ "msg": long }).to_string(), pw).0.len(), 300);
    }

    #[test]
    fn a_password_that_went_through_a_form_or_a_web_page_is_found() {
        for (pw, texts) in [
            ("my pass word", vec!["bad my+pass+word", "bad My+Pass word", "bad my&nbsp;pass&#32;word"]),
            ("a+b c", vec!["bad a+b+c", "bad a&#43;b c", "bad a&#x2B;b+c"]),
            ("R&D <\"x\"> 'y'", vec!["bad R&amp;D &lt;&quot;x&quot;&gt; &#39;y&#39;", "bad R&#38;D &#60;&#34;x&#34;&#62; &#x27;y&apos;", "bad R&amp;amp;D &amp;lt;&amp;quot;x&amp;quot;&amp;gt; &amp;#39;y&amp;#39;", "bad R&D+&lt;\"x\"&gt;+'y'"]),
            ("a&b@c/d", vec!["bad a&amp;b&commat;c&sol;d", "bad a&ampb&#64c&#47d", "bad a&AMPb&#x40;c&#x2F;d", r"bad a\u0026b\u0040c\/d", r"bad a\\u0026b\\u0040c\\/d", r"bad a\u0026amp;b&commat;c/d", r"bad a&amp;b\x40c&sol;d", "bad a&amp;amp;amp;b@c/d"]),
            ("p\"q\\r", vec![r#"bad p\"q\\r"#, "bad p&quotq&bsol;r", r"bad p\u0022q\u005cr"]),
            (r"C:\temp&x", vec![r"bad C:\temp&amp;x", r"bad C:\\temp\u0026x"]),
            ("\u{1f600}x", vec![r"bad \ud83d\ude00x", "bad &#x1F600;x"]),
            ("literal &amp; here", vec!["bad literal &amp; here", "bad literal &amp;amp; here"]),
        ] {
            for t in texts {
                assert_eq!(said(&serde_json::json!({ "msg": t }).to_string(), pw).0, HIDDEN, "{pw} in {t}");
            }
        }
        // nothing of it there: the words stay, as they came
        for t in ["Terms & conditions; see &foo; and &#xZZ; and &#99999999; & more", "&", "a+b", "\u{d30}&\u{d2e};", r"\u00", r"\ud800 \", r"C:\x4", "\u{d30}\\u\u{d2e}\u{d2e}", "&#", "&#x"] {
            assert_eq!(said(&serde_json::json!({ "msg": t }).to_string(), "my pass word").0, t);
        }
    }

    /// Proxies repeat the request in their error answer; a session can come with a status that is
    /// not 200. What was typed and what was handed out are never in the text.
    #[test]
    fn what_was_typed_and_a_session_are_never_shown() {
        for pw in ["Zq-Secret-Word-7!", "meera", "with \"quotes\" & 50% = ok", "hunter_two", "പാസ്‌വേഡ്"] {
            let sent = serde_json::json!({ "email": "meera@shop.test", "password": pw }).to_string();
            let form = written(pw)[2].clone();
            let mut bodies = vec![sent.clone(), format!("bad request: {sent}"), format!("<html>{sent}</html>"), format!("password={form}")];
            for field in ["msg", "message", "error_description", "error", "error_code", "code", "other"] {
                for text in [pw.to_string(), pw.to_uppercase(), sent.clone(), format!("cannot read {sent}"), format!("cannot read {pw}"), format!("form password={form}")] {
                    bodies.push(serde_json::json!({ field: text }).to_string());
                }
            }
            for b in bodies {
                for s in [201, 400, 401, 422, 429, 503] {
                    let e = refused(Reply::Http(s, b.clone()), pw);
                    let t = e.to_string().to_lowercase();
                    assert!(written(pw).iter().all(|w| !t.contains(&w.to_lowercase())), "{s} {b}: {t}");
                    assert!(t.contains(&format!("http {s}")), "{t}");
                    assert_ne!(SignInNo::of(&e), SignInNo::Wrong, "{s} {b}");
                }
            }
        }
        let session = r#"{"access_token":"ACCESS-TOKEN-1","refresh_token":"REFRESH-1","expires_in":3600,"user":{"id":"u"}}"#;
        assert_eq!(refused(Reply::Http(201, session.into()), "pw").to_string(), "sign-in refused: HTTP 201: no reason given");
        for t in ["kept v1x9Kq02LmZ4 for you", "eyJhbGciOiJIUzI1NiJ9.e30.x"] {
            assert_eq!(said(&serde_json::json!({ "msg": t }).to_string(), "pw").0, HIDDEN);
        }
        // the server's own words stay
        for t in ["Invalid login credentials", "For security purposes, you can only request this after 52 seconds.", "Email logins are disabled"] {
            assert_eq!(said(&serde_json::json!({ "msg": t }).to_string(), "Zq-Secret-Word-7!").0, t);
        }
    }
}
