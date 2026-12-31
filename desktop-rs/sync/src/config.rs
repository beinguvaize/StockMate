//! Which server the till talks to.
//!
//! Two values, read at start, never built in:
//!
//!   BOOKLEDGER_SUPABASE_URL       the project URL (https://<ref>.supabase.co)
//!   BOOKLEDGER_SUPABASE_ANON_KEY  the project's publishable (anon) key
//!
//! from the environment, or else from `till-config.txt` in the till's data folder,
//! one `NAME=value` per line (`#` starts a comment). With neither, the till runs
//! unlinked on its sample data, as before.
//!
//! The anon key is public by design (it ships in every web page), but it is still
//! never printed: `Debug` hides it and nothing logs it.
//!
//! Guard: this build refuses the production project. Tests and `--selftest` only ever
//! use a mock on 127.0.0.1 and refuse anything that is not a loopback address.

use std::path::Path;

pub const ENV_URL: &str = "BOOKLEDGER_SUPABASE_URL";
pub const ENV_KEY: &str = "BOOKLEDGER_SUPABASE_ANON_KEY";
pub const FILE: &str = "till-config.txt";
/// The production project's ref. Never called by this build, tests or the self-test.
pub const PRODUCTION_REF: &str = "lmviftlynuhopzmvaxeu";

#[derive(Clone, PartialEq, Eq)]
pub struct Config {
    /// No trailing slash.
    pub url: String,
    pub anon_key: String,
}

impl std::fmt::Debug for Config {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Config {{ url: {:?}, anon_key: <{} chars, hidden> }}", self.url, self.anon_key.len())
    }
}

/// Is this URL's host the local machine (the mock server)?
pub fn is_loopback(url: &str) -> bool {
    let rest = url.strip_prefix("http://").or_else(|| url.strip_prefix("https://")).unwrap_or("");
    let host = rest.split(['/', '?']).next().unwrap_or("");
    let host = if host.starts_with('[') { host.split(']').next().unwrap_or("").trim_start_matches('[') } else { host.rsplit_once(':').map(|(h, _)| h).unwrap_or(host) };
    matches!(host, "127.0.0.1" | "localhost" | "::1")
}

impl Config {
    pub fn new(url: &str, anon_key: &str) -> Result<Config, String> {
        let c = Config { url: url.trim().trim_end_matches('/').to_string(), anon_key: anon_key.trim().to_string() };
        c.check()?;
        Ok(c)
    }

    /// Rules for every use: not production, https (plain http only to this machine),
    /// a key present.
    pub fn check(&self) -> Result<(), String> {
        if self.url.to_ascii_lowercase().contains(PRODUCTION_REF) {
            return Err(format!("{ENV_URL} points at the production project; this build only talks to a test project"));
        }
        if !(self.url.starts_with("https://") || (self.url.starts_with("http://") && is_loopback(&self.url))) {
            return Err(format!("{ENV_URL} must start with https:// (plain http only for 127.0.0.1)"));
        }
        if self.anon_key.is_empty() {
            return Err(format!("{ENV_KEY} is empty"));
        }
        Ok(())
    }

    /// Tests and the self-test: a mock on this machine only.
    pub fn check_test(&self) -> Result<(), String> {
        self.check()?;
        if !is_loopback(&self.url) {
            return Err(format!("tests and --selftest only run against a mock on 127.0.0.1, not {}", self.url));
        }
        Ok(())
    }

    /// Environment first, then `till-config.txt` in `dir`. Ok(None) = not configured.
    pub fn load(dir: &Path) -> Result<Option<Config>, String> {
        let (mut url, mut key) = (std::env::var(ENV_URL).ok(), std::env::var(ENV_KEY).ok());
        if url.is_none() || key.is_none() {
            match std::fs::read_to_string(dir.join(FILE)) {
                Ok(text) => {
                    for line in text.lines() {
                        let line = line.trim();
                        if line.starts_with('#') {
                            continue;
                        }
                        if let Some((k, v)) = line.split_once('=') {
                            let v = v.trim().trim_matches('"').to_string();
                            match k.trim() {
                                ENV_URL if url.is_none() => url = Some(v),
                                ENV_KEY if key.is_none() => key = Some(v),
                                _ => {}
                            }
                        }
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(format!("{}: {e}", dir.join(FILE).display())),
            }
        }
        match (url, key) {
            (None, None) => Ok(None),
            (Some(u), Some(k)) => Config::new(&u, &k).map(Some),
            (Some(_), None) => Err(format!("{ENV_URL} is set but {ENV_KEY} is not")),
            (None, Some(_)) => Err(format!("{ENV_KEY} is set but {ENV_URL} is not")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn production_and_plain_http_are_refused() {
        assert!(Config::new(&format!("https://{PRODUCTION_REF}.supabase.co"), "k").is_err());
        assert!(Config::new(&format!("https://{}.supabase.co", PRODUCTION_REF.to_uppercase()), "k").is_err());
        assert!(Config::new("http://example.com", "k").is_err());
        assert!(Config::new("https://dev-project.supabase.co/", "k").is_ok());
        assert_eq!(Config::new("https://dev-project.supabase.co/", "k").unwrap().url, "https://dev-project.supabase.co");
        assert!(Config::new("http://127.0.0.1:5555", "k").unwrap().check_test().is_ok());
        assert!(Config::new("https://dev-project.supabase.co", "k").unwrap().check_test().is_err(), "tests never leave this machine");
        assert!(Config::new("https://x.supabase.co", " ").is_err());
    }

    #[test]
    fn the_key_is_never_printed() {
        let c = Config::new("https://x.supabase.co", "secret-looking-key").unwrap();
        assert!(!format!("{c:?}").contains("secret-looking-key"));
    }

    #[test]
    fn reads_the_config_file() {
        let d = std::env::temp_dir().join(format!("till-config-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(FILE), "# test\nBOOKLEDGER_SUPABASE_URL=http://127.0.0.1:9\nBOOKLEDGER_SUPABASE_ANON_KEY=\"anon\"\n").unwrap();
        if std::env::var(ENV_URL).is_err() && std::env::var(ENV_KEY).is_err() {
            let c = Config::load(&d).unwrap().unwrap();
            assert_eq!((c.url.as_str(), c.anon_key.as_str()), ("http://127.0.0.1:9", "anon"));
        }
        let _ = std::fs::remove_dir_all(&d);
        assert!(is_loopback("http://localhost:3000/rest") && is_loopback("http://[::1]:80") && !is_loopback("https://a.b"));
    }
}
