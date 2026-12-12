//! B4: the phone's outbox pattern in Rust.
//!   strict FIFO (outbox.seq), client-made ids, ONE sender per device,
//!   failure classes transport / auth / refused, and "unconfirmed" as a STATE:
//!   a row is marked unconfirmed (in SQLite) BEFORE its request leaves, so a
//!   crash or an ambiguous failure can never be shown as "not saved".

pub mod chaos;
pub mod mock;

use b3_db::rusqlite::{params, Connection, OptionalExtension};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    /// Could not connect: the request provably never left.
    NeverLeft,
    /// Request may have reached the server (reset/EOF/timeout/5xx/408/429). May have COMMITTED.
    Transport,
    /// Session not valid now (401 / PGRST301). Not written; renew and retry.
    Auth,
    /// Server answered no (4xx business refusal). Replaying cannot succeed.
    Refused,
}

#[derive(Debug)]
pub enum Outcome {
    Saved { duplicate: bool },
    Failed(Failure, String),
}

/// What the cashier sees for a row. There is deliberately no "Not saved" text.
pub fn label(state: &str) -> &'static str {
    match state {
        "pending" => "Waiting to send",
        "unconfirmed" => "Sent - waiting for confirmation (safe to keep billing)",
        "done" => "Saved",
        "refused" => "Refused by server - needs the owner",
        _ => "?",
    }
}

pub fn classify_status(code: u16) -> Failure {
    match code {
        401 => Failure::Auth,
        408 | 429 | 500..=599 => Failure::Transport,
        _ => Failure::Refused,
    }
}

/// Minimal HTTP/1.1 POST. Timeout applies to connect, write and read.
pub fn post(addr: &str, token: &str, attempt: &str, body: &str, timeout: Duration) -> Outcome {
    let sa: std::net::SocketAddr = addr.parse().unwrap();
    let mut s = match TcpStream::connect_timeout(&sa, timeout) {
        Ok(s) => s,
        Err(e) => return Outcome::Failed(Failure::NeverLeft, e.to_string()),
    };
    s.set_read_timeout(Some(timeout)).ok();
    s.set_write_timeout(Some(timeout)).ok();
    let req = format!(
        "POST /rpc/process_sale HTTP/1.1\r\nHost: {addr}\r\nAuthorization: Bearer {token}\r\nX-Attempt: {attempt}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    // From the first byte written, the request may have reached the server.
    if let Err(e) = s.write_all(req.as_bytes()) {
        return Outcome::Failed(Failure::Transport, format!("write: {e}"));
    }
    let mut buf = Vec::new();
    if let Err(e) = s.read_to_end(&mut buf) {
        return Outcome::Failed(Failure::Transport, format!("read: {e}"));
    }
    let text = String::from_utf8_lossy(&buf);
    let Some(code) = text.split_whitespace().nth(1).and_then(|c| c.parse::<u16>().ok()) else {
        return Outcome::Failed(Failure::Transport, "no reply (EOF)".into());
    };
    let body = text.split("\r\n\r\n").nth(1).unwrap_or("").to_string();
    if code == 200 {
        return Outcome::Saved { duplicate: body.contains("\"duplicate\":true") };
    }
    Outcome::Failed(classify_status(code), format!("{code} {body}"))
}

/// Deliberate bugs for the negative-control runs (B4_BUG=no_fifo | transport_is_failure).
fn bug(name: &str) -> bool {
    std::env::var("B4_BUG").map(|v| v == name).unwrap_or(false)
}

/// Where a simulated kill may strike inside one send step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KillAt {
    None,
    AfterPick,
    AfterMarkUnconfirmed,
    AfterSendBeforeReply,
    AfterReplyBeforeSave,
}

pub struct StepLog {
    pub op_id: String,
    pub attempt: String,
    pub result: String,
    pub class: Option<Failure>,
    pub killed: bool,
}

/// One step of the single sender: take the OLDEST owed row (FIFO), send it, record
/// the result. Returns None when nothing is owed. `kill` simulates the process dying
/// at that point (the function returns without doing the rest; the caller then drops
/// the connection and reopens the file, as a restarted app would).
pub fn send_one(db: &Connection, addr: &str, token: &mut String, timeout: Duration, kill: KillAt, attempt_no: u64) -> Option<StepLog> {
    let row: Option<(i64, String, String, String)> = db
        .query_row(
            if bug("no_fifo") { "SELECT seq, op_id, payload, state FROM outbox WHERE state IN ('pending','unconfirmed') ORDER BY random() LIMIT 1" } else { "SELECT seq, op_id, payload, state FROM outbox WHERE state IN ('pending','unconfirmed') ORDER BY seq LIMIT 1" },
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()
        .unwrap();
    let (seq, op_id, payload, _state) = row?;
    let attempt = format!("{op_id}#{attempt_no}");
    let killed = |res: &str| Some(StepLog { op_id: op_id.clone(), attempt: attempt.clone(), result: res.into(), class: None, killed: true });
    if kill == KillAt::AfterPick {
        return killed("killed after pick");
    }
    // Write-ahead: from here on the row says "sent, waiting for confirmation".
    db.execute("UPDATE outbox SET state='unconfirmed', attempts=attempts+1 WHERE seq=?1", params![seq]).unwrap();
    if kill == KillAt::AfterMarkUnconfirmed {
        return killed("killed after mark");
    }
    if kill == KillAt::AfterSendBeforeReply {
        // Fire the request and die without reading the answer.
        let addr2 = addr.to_string();
        let (t, a, p) = (token.clone(), attempt.clone(), payload.clone());
        std::thread::spawn(move || { let _ = post(&addr2, &t, &a, &p, Duration::from_millis(500)); });
        std::thread::sleep(Duration::from_millis(2));
        return killed("killed after send");
    }
    let out = post(addr, token, &attempt, &payload, timeout);
    if kill == KillAt::AfterReplyBeforeSave {
        return killed(&format!("killed after reply {out:?}"));
    }
    let (result, class) = match &out {
        Outcome::Saved { duplicate } => {
            db.execute("UPDATE outbox SET state='done', last_error=NULL WHERE seq=?1", params![seq]).unwrap();
            (if *duplicate { "saved (duplicate)".to_string() } else { "saved".to_string() }, None)
        }
        Outcome::Failed(Failure::Refused, why) => {
            db.execute("UPDATE outbox SET state='refused', last_error=?2 WHERE seq=?1", params![seq, why]).unwrap();
            (format!("refused {why}"), Some(Failure::Refused))
        }
        Outcome::Failed(Failure::Auth, why) => {
            // One renewal path (see b5-auth); here just take a fresh token. Row stays owed.
            *token = format!("tok-{attempt_no}");
            db.execute("UPDATE outbox SET last_error=?2 WHERE seq=?1", params![seq, why]).unwrap();
            (format!("auth {why}"), Some(Failure::Auth))
        }
        Outcome::Failed(Failure::NeverLeft, why) => {
            // Provably not sent. If an EARLIER attempt was ambiguous the row stays unconfirmed.
            db.execute("UPDATE outbox SET state = CASE WHEN attempts > 1 THEN 'unconfirmed' ELSE 'pending' END, last_error=?2 WHERE seq=?1", params![seq, why]).unwrap();
            (format!("never left {why}"), Some(Failure::NeverLeft))
        }
        Outcome::Failed(Failure::Transport, why) if bug("transport_is_failure") => {
            // MUTANT: treat an ambiguous failure as "not saved" (what the old desktop did).
            db.execute("UPDATE outbox SET state='refused', last_error=?2 WHERE seq=?1", params![seq, why]).unwrap();
            (format!("transport-as-failure {why}"), Some(Failure::Refused))
        }
        Outcome::Failed(Failure::Transport, why) => {
            db.execute("UPDATE outbox SET last_error=?2 WHERE seq=?1", params![seq, why]).unwrap();
            (format!("transport {why}"), Some(Failure::Transport))
        }
    };
    Some(StepLog { op_id, attempt, result, class, killed: false })
}
