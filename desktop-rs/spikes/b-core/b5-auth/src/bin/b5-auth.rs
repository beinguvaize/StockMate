//! b5-auth [iterations] : runs the documented rule and the interval-only rule with a
//! file store, then probes the macOS keychain via `keyring` and, if it works without a
//! prompt, reruns the documented rule with the keychain as the store.
use b5_auth::{harness, mock::Rule, FileStore, KeyringStore, Session, Store};
use std::time::Duration;

fn main() {
    let n: usize = std::env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(150);
    let dir = std::env::temp_dir().join("b5-auth");
    std::fs::create_dir_all(&dir).unwrap();
    let p = dir.join("session.json");
    let fs = move || -> Box<dyn Store> { Box::new(FileStore(p.clone())) };
    println!("{}", harness::run(Rule::Documented, n, 1, &fs).text);
    println!("{}", harness::run(Rule::Documented, n, 2, &fs).text);
    println!("--- control: server WITHOUT the parent-token exception");
    println!("{}", harness::run(Rule::IntervalOnly, n, 1, &fs).text);
    // keychain probe on a thread so a blocking prompt cannot hang us
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let r = (|| -> Result<String, String> {
            let k = KeyringStore::new("bookledger-spike-b5", "probe")?;
            let s = Session { access: "a".into(), access_exp_ms: 1, refresh: "r-\u{0D28}".into() };
            let t = std::time::Instant::now();
            k.save(&s)?;
            let back = k.load().ok_or("load failed")?;
            k.delete();
            if back != s { return Err("roundtrip mismatch".into()); }
            Ok(format!("keychain set+get+delete OK in {:?}", t.elapsed()))
        })();
        let _ = tx.send(r);
    });
    match rx.recv_timeout(Duration::from_secs(20)) {
        Ok(Ok(msg)) => {
            println!("keyring probe: {msg}");
            let ks = || -> Box<dyn Store> { Box::new(KeyringStore::new("bookledger-spike-b5", "session").unwrap()) };
            let t = std::time::Instant::now();
            println!("{}", harness::run(Rule::Documented, 40, 3, &ks).text);
            println!("keyring run took {:?}", t.elapsed());
            KeyringStore::new("bookledger-spike-b5", "session").unwrap().delete();
        }
        Ok(Err(e)) => println!("keyring probe FAILED: {e} (file store is the stand-in)"),
        Err(_) => println!("keyring probe TIMED OUT (likely an interactive prompt); file store is the stand-in"),
    }
}
