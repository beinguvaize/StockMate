//! Local mock of a `process_sale`-style endpoint on 127.0.0.1 (no real server).
//! Idempotent on the client id: a second delivery answers {"duplicate":true}.
//! Injects faults from a seeded RNG, at the socket level:
//!   drop_before    close without reading the request          (not written)
//!   e503_before    503 before touching the data               (not written)
//!   e401           401 "JWT expired"                          (not written)
//!   write_drop     write, then close without a reply          (WRITTEN, client sees EOF)
//!   write_502      write, then a gateway 502                  (WRITTEN, client sees 5xx)
//!   delay          sleep 50..400 ms, then write and reply     (WRITTEN, client may have timed out)
//!   ok             write and reply 200
//! A bill whose payload has "poison":true is refused with 400 (a business refusal).

use rand::{rngs::StdRng, Rng, SeedableRng};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[derive(Default)]
pub struct Store {
    /// bill id -> number of times written (must end at exactly 1)
    pub writes: HashMap<String, u32>,
    /// first-write order: (device, device_seq, id)
    pub order: Vec<(String, i64, String)>,
    /// attempt id -> what the server did with it
    pub attempts: HashMap<String, &'static str>,
    pub fault_counts: HashMap<&'static str, u64>,
}

pub struct Mock {
    pub addr: String,
    pub store: Arc<Mutex<Store>>,
}

pub fn start(seed: u64, fault_rate: f64) -> Mock {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap().to_string();
    let store = Arc::new(Mutex::new(Store::default()));
    let rng = Arc::new(Mutex::new(StdRng::seed_from_u64(seed ^ 0x5eed)));
    let s2 = store.clone();
    std::thread::spawn(move || {
        for conn in l.incoming() {
            let Ok(conn) = conn else { continue };
            let (store, rng) = (s2.clone(), rng.clone());
            std::thread::spawn(move || handle(conn, store, rng, fault_rate));
        }
    });
    Mock { addr, store }
}

fn pick(rng: &Mutex<StdRng>, fault_rate: f64) -> (&'static str, u64) {
    let mut r = rng.lock().unwrap();
    let delay = r.random_range(50..400);
    if r.random::<f64>() >= fault_rate {
        return ("ok", 0);
    }
    let f = match r.random_range(0..6) {
        0 => "drop_before",
        1 => "e503_before",
        2 => "e401",
        3 => "write_drop",
        4 => "write_502",
        _ => "delay",
    };
    (f, delay)
}

fn reply(mut s: &TcpStream, code: u16, body: &str) {
    let reason = match code { 200 => "OK", 400 => "Bad Request", 401 => "Unauthorized", 502 => "Bad Gateway", _ => "Service Unavailable" };
    let _ = write!(s, "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
    let _ = s.flush();
}

/// The write itself: idempotent on id, serialised by the store lock.
fn apply(store: &Mutex<Store>, attempt: &str, v: &serde_json::Value) -> (u16, String) {
    let id = v["id"].as_str().unwrap().to_string();
    let mut st = store.lock().unwrap();
    if st.writes.contains_key(&id) {
        st.attempts.insert(attempt.into(), "duplicate");
        return (200, r#"{"ok":true,"duplicate":true}"#.into());
    }
    if v["poison"].as_bool() == Some(true) {
        st.attempts.insert(attempt.into(), "refused");
        return (400, r#"{"code":"23514","message":"stock would go negative"}"#.into());
    }
    st.writes.insert(id.clone(), 1);
    st.order.push((v["device"].as_str().unwrap().into(), v["seq"].as_i64().unwrap(), id));
    st.attempts.insert(attempt.into(), "wrote");
    (200, r#"{"ok":true}"#.into())
}

fn handle(conn: TcpStream, store: Arc<Mutex<Store>>, rng: Arc<Mutex<StdRng>>, fault_rate: f64) {
    let (fault, delay) = pick(&rng, fault_rate);
    *store.lock().unwrap().fault_counts.entry(fault).or_default() += 1;
    if fault == "drop_before" {
        let _ = conn.shutdown(std::net::Shutdown::Both);
        return;
    }
    let mut rd = BufReader::new(&conn);
    let mut line = String::new();
    let (mut len, mut attempt, mut auth) = (0usize, String::new(), String::new());
    if rd.read_line(&mut line).is_err() { return; }
    loop {
        line.clear();
        if rd.read_line(&mut line).is_err() { return; }
        let l = line.trim_end();
        if l.is_empty() { break; }
        let lower = l.to_ascii_lowercase();
        if let Some(v) = lower.strip_prefix("content-length:") { len = v.trim().parse().unwrap_or(0); }
        if lower.starts_with("x-attempt:") { attempt = l[10..].trim().to_string(); }
        if lower.starts_with("authorization:") { auth = l[14..].trim().to_string(); }
    }
    let mut body = vec![0u8; len];
    if rd.read_exact(&mut body).is_err() { return; }
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    let rec = |what: &'static str| { store.lock().unwrap().attempts.insert(attempt.clone(), what); };
    if !auth.starts_with("Bearer ") {
        rec("none");
        return reply(&conn, 401, r#"{"message":"no session"}"#);
    }
    match fault {
        "e503_before" => { rec("none"); reply(&conn, 503, "<html>upstream</html>") }
        "e401" => { rec("none"); reply(&conn, 401, r#"{"code":"PGRST301","message":"JWT expired"}"#) }
        "write_drop" => { let _ = apply(&store, &attempt, &v); let _ = conn.shutdown(std::net::Shutdown::Both); }
        "write_502" => { let _ = apply(&store, &attempt, &v); reply(&conn, 502, "<html>bad gateway</html>") }
        "delay" => {
            std::thread::sleep(Duration::from_millis(delay));
            let (c, b) = apply(&store, &attempt, &v);
            reply(&conn, c, &b)
        }
        _ => { let (c, b) = apply(&store, &attempt, &v); reply(&conn, c, &b) }
    }
}
