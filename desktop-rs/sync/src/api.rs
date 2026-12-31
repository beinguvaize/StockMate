//! HTTP to the server (Supabase: GoTrue for sign-in, PostgREST for RPCs and reads), and
//! the one place where an answer is turned into what the till does with it.
//!
//! Contract section 2, "Three kinds of answer":
//!
//! | What came back                          | Outcome      | Till                         |
//! |-----------------------------------------|--------------|------------------------------|
//! | HTTP 200, `ok: true` (`duplicate` too)  | Confirmed    | mark sent, keep the answer   |
//! | HTTP 200, `ok: false, refused: true`    | Refused      | set aside for the owner      |
//! | HTTP error, timeout, no answer          | Retry        | same item, same id, later    |
//!
//! Plus what the contract calls "not retry-worthy": `TILL_BILL_INVALID` raised before an
//! id could be read, `Access denied`, and any other 4xx the server raises -> `Stop`: the
//! row stays on the list exactly as it is, the reason is shown, the sender stops looping
//! fast. A 401 / expired token -> `Auth` (renew the sign-in once, send again). A
//! connection that could not even be opened -> `NeverLeft` (provably not sent).
//!
//! Passing conditions are HTTP errors (5xx) by contract and PostgREST's mapping
//! (deadlock 40P01, serialization 40001, lock 55P03, statement timeout 57014, resources
//! 53xxx, connection 08xxx); a 4xx carrying one of those SQLSTATEs is retried as well.
//!
//! Nothing here ever prints a header: the access token and anon key never reach a log.

use serde_json::Value;
use std::time::Duration;

/// How one request ended, before any meaning is given to it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reply {
    /// An HTTP answer (any status) with its body.
    Http(u16, String),
    /// The connection could not be opened: the request never left this PC.
    NoConnect(String),
    /// Sent (or partly sent) and then no complete answer: may have been done.
    Lost(String),
}

/// What the till does with an answer.
#[derive(Clone, Debug, PartialEq)]
pub enum Outcome {
    Confirmed { duplicate: bool, body: Value },
    Refused { code: String, message: String, body: Value },
    /// Nothing decided, or the answer was lost: send the same item again later.
    Retry(String),
    /// Provably not sent.
    NeverLeft(String),
    /// The access token is not accepted: renew and send again.
    Auth(String),
    /// A call this till cannot fix by sending again (malformed call, no access, the
    /// server lacks the function). Shown; the row is kept as it is.
    Stop(String),
}

fn sqlstate_is_passing(code: &str) -> bool {
    code.starts_with("40") || code.starts_with("53") || code.starts_with("55") || code.starts_with("57") || code.starts_with("08")
}

/// Said in the place of a text that may hold a secret.
pub const HIDDEN: &str = "the answer is not shown: it may hold a password or a sign-in key";

/// The server's own words in an error answer. Never the answer itself: a proxy can repeat the
/// request in it, with the password or the sign-in key, and an answer can hold a session.
pub fn reason(body: &str) -> String {
    short(&whole_reason(body))
}

/// As much as a screen shows. What looks for a secret must look at [`whole_reason`]: a secret that is
/// cut in two is no longer found.
pub fn short(why: &str) -> String {
    why.chars().take(300).collect()
}

pub fn whole_reason(body: &str) -> String {
    let Ok(v) = serde_json::from_str::<Value>(body) else {
        let body = body.trim_start();
        return if body.is_empty() { "" } else if body.starts_with('<') { "an HTML page (proxy or gateway)" } else { "an answer that is not the server's (proxy or gateway)" }.into();
    };
    let words = ["message", "msg", "error_description"].into_iter().filter_map(|k| v[k].as_str()).find(|s| !s.is_empty());
    match words {
        Some(s) if s.contains("eyJ") || s.to_ascii_lowercase().contains("bearer ") || s.contains("_token\"") => HIDDEN.into(),
        Some(s) => s.into(),
        None => word(&v["error"]).unwrap_or_else(|| "no reason given".into()),
    }
}

/// A code such as `invalid_credentials`; None for anything longer or freer.
pub fn word(v: &Value) -> Option<String> {
    v.as_str().filter(|s| (1..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')).map(String::from)
}

/// Classifies the answer to a waiting-list call (an RPC or an insert).
pub fn classify(reply: &Reply) -> Outcome {
    match reply {
        Reply::NoConnect(why) => Outcome::NeverLeft(why.clone()),
        Reply::Lost(why) => Outcome::Retry(why.clone()),
        Reply::Http(status, body) => {
            let status = *status;
            if (200..300).contains(&status) {
                // An insert with "ignore duplicates" answers 201/204 with no body.
                if body.trim().is_empty() {
                    return Outcome::Confirmed { duplicate: false, body: Value::Null };
                }
                let v: Value = match serde_json::from_str(body) {
                    Ok(v) => v,
                    // 200 with a body we cannot read: it may have been done. Ask again.
                    Err(_) => return Outcome::Retry(format!("HTTP {status} with an unreadable answer")),
                };
                return match v.get("ok").and_then(Value::as_bool) {
                    Some(true) => Outcome::Confirmed { duplicate: v.get("duplicate").and_then(Value::as_bool).unwrap_or(false), body: v },
                    Some(false) if v.get("refused").and_then(Value::as_bool) == Some(true) => {
                        let code = v.get("code").and_then(Value::as_str).unwrap_or("SERVER_REFUSED").to_string();
                        let message = v.get("message").and_then(Value::as_str).unwrap_or("").to_string();
                        Outcome::Refused { code, message, body: v }
                    }
                    Some(false) => Outcome::Stop(format!("the server answered no without a refusal: {}", reason(body))),
                    // An answer that is not the contract's shape: a list (insert with
                    // return=representation) counts as done; anything else is unclear.
                    None if v.is_array() => Outcome::Confirmed { duplicate: false, body: v },
                    None => Outcome::Retry(format!("HTTP {status} without ok in the answer")),
                };
            }
            let v: Value = serde_json::from_str(body).unwrap_or(Value::Null);
            let code = v.get("code").and_then(Value::as_str).unwrap_or("");
            let msg = reason(body);
            if status == 401 || code == "PGRST301" || code == "PGRST303" || msg.contains("JWT expired") {
                return Outcome::Auth(format!("HTTP {status}: {msg}"));
            }
            if status == 408 || status == 429 || status >= 500 || sqlstate_is_passing(code) {
                return Outcome::Retry(format!("HTTP {status}: {msg}"));
            }
            // A duplicate id on a plain insert (a customer sent twice): already there.
            if status == 409 && code == "23505" {
                return Outcome::Confirmed { duplicate: true, body: v };
            }
            Outcome::Stop(format!("HTTP {status}: {msg}"))
        }
    }
}

// ---------------------------------------------------------------------------- client

/// One HTTP client for the server. Holds the base URL and the anon key; the access
/// token is passed per call and never stored here.
#[derive(Clone)]
pub struct Api {
    http: reqwest::Client,
    base: String,
    anon: String,
    device: String,
}

impl std::fmt::Debug for Api {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Api {{ base: {:?} }}", self.base)
    }
}

/// rustls needs one process-wide crypto provider; `ring` is the one built in.
#[allow(deprecated)] // ring has no post-quantum key exchange; TLS 1.3 with X25519 is used
pub fn install_crypto() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

fn lost_or_noconnect(e: reqwest::Error) -> Reply {
    // reqwest's text names the URL (no secrets in it: keys travel in headers).
    let (connect, timeout) = (e.is_connect(), e.is_timeout());
    let why = e.without_url().to_string();
    if connect {
        Reply::NoConnect(format!("could not connect: {why}"))
    } else if timeout {
        Reply::Lost(format!("no answer in time: {why}"))
    } else {
        Reply::Lost(why)
    }
}

impl Api {
    pub fn new(cfg: &crate::config::Config, device_id: &str, timeout: Duration) -> Result<Api, String> {
        install_crypto();
        let http = reqwest::Client::builder()
            .connect_timeout(timeout.min(Duration::from_secs(10)))
            .timeout(timeout)
            .pool_max_idle_per_host(1)
            .user_agent(concat!("bookledger-till/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| format!("could not start the HTTP client: {e}"))?;
        Ok(Api { http, base: cfg.url.clone(), anon: cfg.anon_key.clone(), device: device_id.to_string() })
    }

    // Not called by the till; kept from before the crate split.
    #[allow(dead_code)]
    pub fn set_device(&mut self, device_id: &str) {
        self.device = device_id.to_string();
    }

    async fn send(&self, rb: reqwest::RequestBuilder) -> Reply {
        match rb.send().await {
            Ok(resp) => {
                let status = resp.status().as_u16();
                match resp.text().await {
                    Ok(body) => Reply::Http(status, body),
                    Err(e) => Reply::Lost(format!("HTTP {status}, answer cut off: {}", e.without_url())),
                }
            }
            Err(e) => lost_or_noconnect(e),
        }
    }

    fn with_keys(&self, rb: reqwest::RequestBuilder, token: Option<&str>) -> reqwest::RequestBuilder {
        let rb = rb.header("apikey", &self.anon).header("x-bookledger-device", &self.device);
        match token {
            Some(t) => rb.bearer_auth(t),
            None => rb.bearer_auth(&self.anon),
        }
    }

    /// POST {url}/rest/v1/rpc/<func> with a JSON body.
    pub async fn rpc(&self, token: &str, func: &str, body: &str) -> Reply {
        let rb = self.http.post(format!("{}/rest/v1/rpc/{func}", self.base)).header("Content-Type", "application/json").body(body.to_string());
        self.send(self.with_keys(rb, Some(token))).await
    }

    /// GET {url}/rest/v1/<path_and_query>.
    pub async fn get(&self, token: &str, path_and_query: &str) -> Reply {
        let rb = self.http.get(format!("{}/rest/v1/{path_and_query}", self.base));
        self.send(self.with_keys(rb, Some(token))).await
    }

    /// `get`, and how many rows there are in all, beyond the `limit` too (None = not told).
    pub async fn get_counted(&self, token: &str, path_and_query: &str) -> (Reply, Option<i64>) {
        let rb = self.http.get(format!("{}/rest/v1/{path_and_query}", self.base)).header("Prefer", "count=exact");
        match self.with_keys(rb, Some(token)).send().await {
            Ok(resp) => {
                let status = resp.status().as_u16();
                let total = resp.headers().get("content-range").and_then(|v| v.to_str().ok()).and_then(|v| v.rsplit('/').next()).and_then(|n| n.parse().ok());
                match resp.text().await {
                    Ok(body) => (Reply::Http(status, body), total),
                    Err(e) => (Reply::Lost(format!("HTTP {status}, answer cut off: {}", e.without_url())), None),
                }
            }
            Err(e) => (lost_or_noconnect(e), None),
        }
    }

    /// Insert one row; a row whose id is already there is left alone (idempotent).
    pub async fn insert_ignore(&self, token: &str, table: &str, body: &str) -> Reply {
        let rb = self
            .http
            .post(format!("{}/rest/v1/{table}?on_conflict=id", self.base))
            .header("Content-Type", "application/json")
            .header("Prefer", "resolution=ignore-duplicates,return=minimal")
            .body(body.to_string());
        self.send(self.with_keys(rb, Some(token))).await
    }

    /// POST {url}/auth/v1/token?grant_type=<grant> (password or refresh_token).
    pub async fn auth_token(&self, grant: &str, body: &str) -> Reply {
        let rb = self.http.post(format!("{}/auth/v1/token?grant_type={grant}", self.base)).header("Content-Type", "application/json").body(body.to_string());
        self.send(self.with_keys(rb, None)).await
    }

    /// Ends the sign-in that `token` belongs to, and no other one of that person.
    pub async fn sign_out(&self, token: &str) -> Reply {
        let rb = self.http.post(format!("{}/auth/v1/logout?scope=local", self.base));
        self.send(self.with_keys(rb, Some(token))).await
    }

    /// POST {url}/functions/v1/<name> (an edge function) with a JSON body, the user's
    /// sign-in. The body is moved into the request (no copy kept here).
    pub async fn function(&self, token: &str, name: &str, body: Vec<u8>) -> Reply {
        let rb = self.http.post(format!("{}/functions/v1/{name}", self.base)).header("Content-Type", "application/json").body(body);
        self.send(self.with_keys(rb, Some(token))).await
    }

    /// Runs a call through `call` with the waiting-list rules.
    pub async fn waiting_call(&self, token: &str, call: &crate::wire::Call) -> Reply {
        match call {
            crate::wire::Call::Rpc { func, body } => self.rpc(token, func, body).await,
            crate::wire::Call::Insert { table, body } => self.insert_ignore(token, table, body).await,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn http(s: u16, b: &str) -> Outcome {
        classify(&Reply::Http(s, b.into()))
    }

    #[test]
    fn three_kinds_of_answer() {
        assert!(matches!(http(200, r#"{"ok":true,"duplicate":false,"sale_id":"a"}"#), Outcome::Confirmed { duplicate: false, .. }));
        assert!(matches!(http(200, r#"{"ok":true,"duplicate":true}"#), Outcome::Confirmed { duplicate: true, .. }));
        match http(200, r#"{"ok":false,"refused":true,"code":"BILL_NO_TAKEN","message":"BILL_NO_TAKEN: C1/26-27/4 is on another bill"}"#) {
            Outcome::Refused { code, message, .. } => {
                assert_eq!(code, "BILL_NO_TAKEN");
                assert!(message.contains("another bill"));
            }
            o => panic!("{o:?}"),
        }
        // the answer was lost or nothing was decided: send again, never "not saved"
        assert!(matches!(http(503, "<html>upstream</html>"), Outcome::Retry(_)));
        assert!(matches!(http(502, ""), Outcome::Retry(_)));
        assert!(matches!(http(504, "{}"), Outcome::Retry(_)));
        assert!(matches!(http(429, "{}"), Outcome::Retry(_)));
        assert!(matches!(http(408, "{}"), Outcome::Retry(_)));
        assert!(matches!(classify(&Reply::Lost("reset".into())), Outcome::Retry(_)));
        assert!(matches!(http(200, "not json"), Outcome::Retry(_)), "a 200 we cannot read may have been done");
        assert!(matches!(http(200, r#"{"sale_id":"a"}"#), Outcome::Retry(_)));
        assert!(matches!(classify(&Reply::NoConnect("refused".into())), Outcome::NeverLeft(_)));
    }

    #[test]
    fn passing_conditions_are_retried_even_as_4xx() {
        for code in ["40P01", "40001", "55P03", "57014", "53300", "08006"] {
            assert!(matches!(http(400, &format!(r#"{{"code":"{code}","message":"x"}}"#)), Outcome::Retry(_)), "{code}");
        }
    }

    #[test]
    fn malformed_calls_and_access_stop_the_loop() {
        assert!(matches!(http(400, r#"{"code":"P0001","message":"TILL_BILL_INVALID: sale_id must be 8 to 64 letters"}"#), Outcome::Stop(_)));
        assert!(matches!(http(403, r#"{"code":"42501","message":"Access denied"}"#), Outcome::Stop(_)));
        assert!(matches!(http(404, r#"{"code":"PGRST202","message":"Could not find the function"}"#), Outcome::Stop(_)));
        assert!(matches!(http(200, r#"{"ok":false,"reason":"invalid"}"#), Outcome::Stop(_)));
    }

    #[test]
    fn expired_sign_in_renews() {
        assert!(matches!(http(401, r#"{"code":"PGRST301","message":"JWT expired"}"#), Outcome::Auth(_)));
        assert!(matches!(http(401, ""), Outcome::Auth(_)));
    }

    #[test]
    fn inserts_and_duplicates() {
        assert!(matches!(http(201, ""), Outcome::Confirmed { .. }));
        assert!(matches!(http(204, ""), Outcome::Confirmed { .. }));
        assert!(matches!(http(409, r#"{"code":"23505","message":"duplicate key"}"#), Outcome::Confirmed { duplicate: true, .. }));
    }

    /// What was sent can come back: the sign-in key is in the head of every call.
    #[test]
    fn an_answer_is_never_shown_itself() {
        let key = "eyJhbGciOi.J9x";
        for body in [
            format!("GET / Authorization: Bearer {key}"),
            format!(r#"{{"authorization":"Bearer {key}","apikey":"{key}"}}"#),
            format!(r#"["{key}"]"#),
            format!(r#""{key}""#),
            format!(r#"{{"error":"Bearer {key}"}}"#),
            format!(r#"{{"message":"bad header {key}"}}"#),
            format!(r#"{{"access_token":"{key}","refresh_token":"abc"}}"#),
        ] {
            assert!(!reason(&body).contains(key), "{body}");
            for s in [201, 400, 401, 404, 503] {
                // the body of a confirmed one is kept in the encrypted file, not shown
                let said = match http(s, &body) {
                    Outcome::Confirmed { .. } => continue,
                    Outcome::Refused { code, message, .. } => code + &message,
                    Outcome::NeverLeft(w) | Outcome::Retry(w) | Outcome::Auth(w) | Outcome::Stop(w) => w,
                };
                assert!(!said.contains(key), "{s} {body}: {said}");
            }
        }
    }

    #[test]
    fn reasons_are_short_and_never_html() {
        assert_eq!(reason(r#"{"message":"TILL_BILL_INVALID: x"}"#), "TILL_BILL_INVALID: x");
        assert_eq!(reason("<html><body>big</body></html>"), "an HTML page (proxy or gateway)");
        assert_eq!((reason("").as_str(), reason("{}").as_str(), reason(r#"{"error":"not_found"}"#).as_str()), ("", "no reason given", "not_found"));
        assert_eq!(reason(r#"{"error":"invalid_grant","error_description":"Invalid login credentials"}"#), "Invalid login credentials");
    }
}
