//! A local stand-in for the server, for tests only. It listens on 127.0.0.1 and speaks
//! just enough HTTP/1.1 for the till's client, and implements the till server contract
//! (feat/till-server-groundwork, docs/till-server-contract.md) as the till sees it:
//!
//! * GoTrue-style `POST /auth/v1/token?grant_type=password|refresh_token`, with refresh
//!   rotation, a reuse window, "the parent of the active token returns the active pair",
//!   and any other reuse revoking the whole family (proof b5-auth rules).
//! * PostgREST-style `POST /rest/v1/rpc/<fn>` for till_register, till_status,
//!   till_process_sale, till_void_sale, till_process_return, till_shift_open,
//!   till_shift_close, phone_sync_probe; `POST /rest/v1/clients`
//!   (insert, ignore duplicates) and `GET /rest/v1/<table>` changed-row reads with the
//!   filters the till uses (tenant_id=eq, updated_at=gt, the keyset `or=`, order, limit).
//! * The `till-key` edge function (`POST /functions/v1/till-key`, action `deposit`,
//!   contract s9): checks the key is well formed (standard base64, 16 to 256 bytes),
//!   keeps only a fingerprint of it per till and version, never echoes it. It can be
//!   "not ready" (TILL_KEY_WRAP_KEY_MISSING), down, or drop scripted answers.
//! * Fault injection on every write: no answer before doing it, 503 before, 401 before,
//!   answer dropped AFTER commit, 502 after commit, answer cut off mid-body after commit,
//!   answer slower than the client's timeout after commit, and duplicate delivery.
//! * It records what a real server would make visible: first-application order, refusals,
//!   and contract-order violations (a void before its bill, a bill before its shift ...).
//!
//! It is compiled into `bookledger-sync` and re-exported by the till (`till::mock`) so `--selftest` and `--sync-chaos` can run
//! it; it only ever binds to the loopback address. The credentials in here are test
//! values made up for this file.

#![allow(dead_code)]

/// The server's bill maths, independently (big rationals). The mock books by it.
pub mod reference;

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The spare-key edge function's path.
pub const KEY_FN: &str = "/functions/v1/till-key";

/// Test value: the "publishable key" of the mock.
pub const ANON: &str = "mock-anon-key-for-tests";
/// Test login of the mock (typed by tests, never a real account).
pub const EMAIL: &str = "owner@mock.test";
pub const PASSWORD: &str = "mock-password-1";
pub const TENANT: &str = "11111111-2222-4333-8444-555555555555";
pub const OTHER_TENANT: &str = "99999999-2222-4333-8444-555555555555";
pub const OTHER_EMAIL: &str = "other@mock.test";

/// Percent chances, per write request. Their sum is the fault rate.
#[derive(Clone, Copy, Debug, Default)]
pub struct Faults {
    pub drop_before: u32,
    pub fail_503: u32,
    pub expire_401: u32,
    pub drop_after: u32,
    pub fail_502_after: u32,
    pub cut_after: u32,
    pub slow_after: u32,
    pub duplicate: u32,
    /// How long a slow answer takes (longer than the client's timeout).
    pub slow_ms: u64,
}

impl Faults {
    pub fn none() -> Faults {
        Faults::default()
    }
    pub fn total(&self) -> u32 {
        self.drop_before + self.fail_503 + self.expire_401 + self.drop_after + self.fail_502_after + self.cut_after + self.slow_after + self.duplicate
    }
    /// About 40% of writes go wrong, more than half of those AFTER the server committed.
    pub fn heavy(slow_ms: u64) -> Faults {
        Faults { drop_before: 6, fail_503: 6, expire_401: 3, drop_after: 10, fail_502_after: 6, cut_after: 4, slow_after: 2, duplicate: 3, slow_ms }
    }
}

/// Scripted faults for the till-key function.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyFault {
    /// No answer, nothing done.
    DropBefore,
    /// Stored, then the answer is lost.
    DropAfter,
    /// 502 before doing anything.
    BadGateway,
}

/// What the mock keeps instead of a key: a keyed hash (test only; the real function
/// uses HMAC-SHA256 with a subkey of its wrap key).
pub fn key_fingerprint(device: &str, key: &[u8]) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    "mock-till-key-fp-v1".hash(&mut h);
    device.hash(&mut h);
    key.hash(&mut h);
    h.finish()
}

/// Standard base64 with padding (what the function's b64decode accepts) -> bytes.
fn b64_strict(s: &str) -> Option<Vec<u8>> {
    let b = s.as_bytes();
    if b.is_empty() || b.len() % 4 != 0 {
        return None;
    }
    let val = |c: u8| -> Option<u32> {
        Some(match c {
            b'A'..=b'Z' => (c - b'A') as u32,
            b'a'..=b'z' => (c - b'a' + 26) as u32,
            b'0'..=b'9' => (c - b'0' + 52) as u32,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        })
    };
    let pad = b.iter().rev().take_while(|c| **c == b'=').count();
    if pad > 2 || b[..b.len() - pad].contains(&b'=') {
        return None;
    }
    let mut out = Vec::with_capacity(b.len() / 4 * 3);
    for chunk in b.chunks(4) {
        let mut n = 0u32;
        let mut k = 0;
        for &c in chunk {
            n <<= 6;
            if c != b'=' {
                n |= val(c)?;
                k += 1;
            }
        }
        let bytes = [(n >> 16) as u8, (n >> 8) as u8, n as u8];
        out.extend_from_slice(&bytes[..k - 1]);
    }
    Some(out)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fault {
    None,
    DropBefore,
    Fail503,
    Expire401,
    DropAfter,
    Fail502After,
    CutAfter,
    SlowAfter,
    Duplicate,
}

#[derive(Clone, Debug)]
struct Rt {
    user: String,
    family: u64,
    parent: Option<String>,
    child: Option<String>,
    revoked: bool,
    rotated_at: Option<Instant>,
}

#[derive(Clone, Debug)]
pub struct Sale {
    pub bill_no: String,
    pub shift_id: String,
    pub voided: bool,
    pub sold: HashMap<String, i64>,
    pub returned: HashMap<String, i64>,
    /// The same by the bill's lines (`reference::split`), for a server with 20270253.
    returned_at: HashMap<usize, i64>,
    pub body: Value,
    pub flags: Vec<String>,
    tenant: String,
    total: i64,
    /// The shop's GST way when the bill came: a server with 20270295 keeps it with the bill.
    way: String,
    voided_at: String,
}

pub type Before = Box<dyn FnMut(&mut State, &str) + Send>;

#[derive(Default)]
pub struct State {
    users: Vec<(String, String, String, String)>, // email, password, user id, tenant
    access: HashMap<String, (String, Instant)>,
    refresh: HashMap<String, Rt>,
    pub access_ttl: Duration,
    pub reuse_window: Duration,
    next_token: u64,
    next_family: u64,
    pub tax_mode: String,
    pub offline_days: i64,
    devices: HashMap<String, (String, Option<String>, String)>, // `place` -> prefix, label, tenant
    pub sales: HashMap<String, Sale>,
    bill_nos: HashMap<String, String>,
    pub returns: HashMap<String, String>,
    pub shifts: HashMap<String, (bool, Option<i64>)>, // open, close bills_on_till
    pub clients: HashMap<String, Value>,
    tables: HashMap<String, Vec<Value>>,
    deleted_balances: Vec<(String, String)>,
    /// (table, id, when) of rows deleted for good, as `_sync_tombstones`.
    tombstones: Vec<(String, String, String)>,
    /// `sync_deletions` gives at most this many (0 = 2000).
    pub most_deletions: usize,
    pub restored_at: Option<String>,
    /// If set: every call of a function and every new customer, with its answer (user, function, body).
    pub heard: Option<Vec<(String, String, Value, (u16, Value))>>,
    /// Called before a request of a signed-in user is answered: what others do in between.
    pub before: Option<Before>,
    /// This login reads nothing any more, as one that was switched off.
    pub switched_off: bool,
    /// Tables whose rows this login may not see. As with row level security: no error, no rows.
    pub hidden: HashSet<String>,
    /// Every read of this table fails.
    pub broken: Option<&'static str>,
    /// Every read of this table is answered so many milliseconds late.
    pub late: Option<(&'static str, u64)>,
    /// The server has 20270295: `sales.gst_mode` is there, a return goes by the GST way of its bill, and
    /// the last one settles the roundings.
    pub bill_gst_way: bool,
    /// The server does not have 20270253 yet: a return is booked at its own figure, also when the bill has less
    /// left, and at the price of the product's first line. With the step it is held to what is left of the bill, and
    /// of the money paid on a walk-in bill, and it goes by the bill's own lines (`line_no`).
    pub no_limit_on_returns: bool,
    /// The server has 20270291, and what customers owe before a return. Money paid to a named customer is at most
    /// the credit they hold after the return: for more the whole return is refused, also with 20270253.
    pub pays_back: Option<HashMap<String, i64>>,
    /// The answer to a read of `sales.gst_mode` alone, whatever is there. Status 0: none, the
    /// connection ends; 1: none, and it stays open.
    pub way_answer: Option<(u16, String)>,
    /// How often that was read.
    pub way_asked: u64,
    /// The server has 20270295: the last return of a bill settles the roundings, and `sales` has `gst_mode`.
    /// The server's own limit on rows in an answer (0 = none), whatever is asked for.
    pub row_limit: usize,
    /// Rows the last read would have given without its limit.
    last_total: usize,
    /// Requests for rows, by table.
    pub reads: HashMap<String, u64>,
    tick: u64,
    rng: u64,
    pub faults: Faults,
    /// (kind, id) in the order the server first did them.
    pub log: Vec<(String, String)>,
    /// (kind, id, code) for every refusal answered.
    pub refusals: Vec<(String, String, String)>,
    pub violations: Vec<String>,
    pub writes: u64,
    pub faults_hit: u64,
    pub faults_after_commit: u64,
    /// Faults on waiting-list writes only (the rate the crash test reports).
    pub write_faults: u64,
    pub requests: u64,
    pub password_logins: u64,
    /// The next sign-ins with a password get this answer, whatever the password is.
    pub sign_in_answer: Option<(u16, String)>,
    pub refreshes: u64,
    pub revocations: u64,
    pub total_differs: u64,
    /// "bill: till X server Y" for each TOTAL_DIFFERS (for the report).
    pub total_differs_seen: Vec<String>,
    /// "bill: till X server Y" for each refund that is another one on the server.
    pub refund_differs: Vec<String>,
    /// "bill: goods X booked Y" for each REFUND_CUT: more than Rs 1 above what the bill had left, or
    /// ("PAID") the money that was paid on it.
    pub refund_cuts: Vec<String>,
    pub refuse_products: HashSet<String>,
    /// Key versions stored by the till-key function (all tills).
    pub key_deposits: u64,
    /// Calls to the till-key function (any answer).
    pub key_calls: u64,
    /// Keys received that were not well formed.
    pub key_bad: u64,
    /// The RPC behind the function called directly (the till must never do that).
    pub key_rpc_direct: u64,
    /// device -> fingerprints of the keys held, version = index + 1. Never the key.
    pub key_store: HashMap<String, Vec<u64>>,
    /// The function answers 503 TILL_KEY_WRAP_KEY_MISSING (the secret is not set).
    pub wrap_key_missing: bool,
    /// Generation of the server's wrapping key (raise it to "rotate" the secret).
    pub wrap_gen: u32,
    /// device -> generation of the wrapping key its held key is wrapped under.
    pub key_wrap_gen: HashMap<String, u32>,
    /// Held keys re-wrapped under a newer wrapping key by a repeat deposit.
    pub key_rewraps: u64,
    /// The function does not answer at all.
    pub key_fn_down: bool,
    /// Faults for the next till-key calls, in order (then the usual random ones).
    pub key_script: std::collections::VecDeque<KeyFault>,
    /// An answer of the function contained the key (must stay 0).
    pub key_echoed: u64,
    /// What a return gave back, in paise.
    pub refunds: HashMap<String, i64>,
    /// shift -> its shop
    shift_shop: HashMap<String, String>,
    /// (PC, bill) of refusals that stand.
    refused_bills: HashSet<(String, String)>,
    /// PCs taken out of their shop. Their row in `devices` stays.
    pub removed: HashSet<String>,
    /// Access tokens that came from a password, not from a renewal.
    fresh: HashSet<String>,
    /// User ids that are no owners.
    pub not_owners: HashSet<String>,
    /// The server has seen something of the till that the till does not know of.
    pub has_entries: bool,
    pub unregister_calls: u64,
    /// Answers of the next `till_unregister` calls, in order, instead of doing it.
    pub unregister_script: std::collections::VecDeque<(u16, Value)>,
    /// The next answers of `till_unregister` get lost after it was done.
    pub lose_unregister: u32,
    /// The next answers of `till_process_sale` get lost after it was done.
    pub lose_sales: u32,
    /// (access token, scope) of every sign-out.
    pub sign_outs: Vec<(String, String)>,
    /// Seconds added to the real clock for `server_time` / `now`.
    pub clock_offset: i64,
}

/// Tables of the shop's copy whose `id` is a uuid on the server, not a text.
const UUID_IDS: &[&str] = &["inventory_locations", "inventory_balances", "product_batches", "price_lists", "orders"];

pub struct Mock {
    pub url: String,
    pub state: Arc<Mutex<State>>,
    stop: Arc<AtomicBool>,
    join: Option<std::thread::JoinHandle<()>>,
}

impl Drop for Mock {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

fn now_unix() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

impl State {
    fn roll(&mut self) -> u32 {
        // xorshift64*
        let mut x = self.rng;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.rng = x;
        (x.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 33) as u32 % 100
    }

    fn pick_fault(&mut self) -> Fault {
        let f = self.faults;
        let r = self.roll();
        let mut edge = 0;
        for (n, k) in [
            (f.drop_before, Fault::DropBefore),
            (f.fail_503, Fault::Fail503),
            (f.expire_401, Fault::Expire401),
            (f.drop_after, Fault::DropAfter),
            (f.fail_502_after, Fault::Fail502After),
            (f.cut_after, Fault::CutAfter),
            (f.slow_after, Fault::SlowAfter),
            (f.duplicate, Fault::Duplicate),
        ] {
            edge += n;
            if r < edge {
                return k;
            }
        }
        Fault::None
    }

    /// A server timestamp with microseconds, strictly increasing.
    fn stamp(&mut self) -> String {
        self.tick += 1;
        let s = now_unix() + self.clock_offset;
        format!("{}.{:06}+00:00", &crate::wire::iso(s, 0)[..19], self.tick % 1_000_000)
    }

    /// The server's clock, from now on.
    pub fn set_time(&mut self, unix: i64) {
        self.clock_offset = unix - now_unix();
    }

    pub fn time(&self) -> i64 {
        now_unix() + self.clock_offset
    }

    fn server_time(&self) -> String {
        crate::wire::iso(now_unix() + self.clock_offset, 0)
    }

    fn token(&mut self, p: &str) -> String {
        self.next_token += 1;
        let mut b = [0u8; 8];
        let _ = getrandom::fill(&mut b);
        format!("{p}-{}-{:x}", self.next_token, u64::from_le_bytes(b))
    }

    fn issue(&mut self, user: &str, family: u64, parent: Option<String>) -> Value {
        let access = self.token("at");
        let refresh = self.token("rt");
        self.access.insert(access.clone(), (user.to_string(), Instant::now() + self.access_ttl));
        self.refresh.insert(refresh.clone(), Rt { user: user.into(), family, parent: parent.clone(), child: None, revoked: false, rotated_at: None });
        if let Some(p) = parent {
            if let Some(rt) = self.refresh.get_mut(&p) {
                rt.child = Some(refresh.clone());
                rt.rotated_at = Some(Instant::now());
            }
        }
        json!({"access_token": access, "token_type": "bearer", "expires_in": self.access_ttl.as_secs().max(1), "refresh_token": refresh, "user": {"id": user}})
    }

    fn pair_for(&mut self, rt: &str) -> Value {
        // re-issue an access token for an existing (active) refresh token
        let user = self.refresh[rt].user.clone();
        let access = self.token("at");
        self.access.insert(access.clone(), (user.clone(), Instant::now() + self.access_ttl));
        json!({"access_token": access, "token_type": "bearer", "expires_in": self.access_ttl.as_secs().max(1), "refresh_token": rt, "user": {"id": user}})
    }

    fn active_of(&self, rt: &str) -> String {
        let mut cur = rt.to_string();
        while let Some(c) = self.refresh.get(&cur).and_then(|r| r.child.clone()) {
            cur = c;
        }
        cur
    }

    fn tenant_of(&self, user: &str) -> String {
        self.users.iter().find(|u| u.2 == user).map(|u| u.3.clone()).unwrap_or_default()
    }

    pub fn add_product(&mut self, id: &str, name: &str, price: &str, gst: &str, barcode: Option<&str>, unit: &str, stock: &str) {
        let at = self.stamp();
        let row = json!({"id": id, "tenant_id": TENANT, "name": name, "sku": id, "category": "General", "unit": unit,
            "costPrice": "0", "sellingPrice": price, "stock": stock, "taxRate": gst, "cess_rate": 0, "hsn_code": "1006",
            "barcode": barcode, "price_inclusive": false, "tax_status": "TAXABLE", "deleted_at": null, "updated_at": at});
        self.upsert("products", row);
        let bal = json!({"id": format!("bal-{id}"), "tenant_id": TENANT, "product_id": id, "location_id": "loc-1", "quantity": stock, "updated_at": self.stamp()});
        self.upsert("inventory_balances", bal);
    }

    pub fn upsert(&mut self, table: &str, mut row: Value) {
        if row.get("updated_at").map(Value::is_null).unwrap_or(true) {
            row["updated_at"] = Value::String(self.stamp());
        }
        let t = self.tables.entry(table.to_string()).or_default();
        let id = row["id"].clone();
        if let Some(r) = t.iter_mut().find(|r| r["id"] == id) {
            *r = row;
        } else {
            t.push(row);
        }
    }

    pub fn touch_product(&mut self, id: &str, field: &str, value: Value) {
        let at = self.stamp();
        if let Some(r) = self.tables.get_mut("products").and_then(|t| t.iter_mut().find(|r| r["id"] == id)) {
            r[field] = value;
            r["updated_at"] = Value::String(at);
        }
    }

    pub fn delete_balance(&mut self, id: &str) {
        if let Some(t) = self.tables.get_mut("inventory_balances") {
            t.retain(|r| r["id"] != id);
        }
        let at = self.stamp();
        self.deleted_balances.push((id.to_string(), at));
    }

    /// Deleted for good. The rows of `lines` that belong to it go without a trace.
    pub fn delete_row(&mut self, table: &str, id: &str) {
        if let Some(t) = self.tables.get_mut(table) {
            t.retain(|r| r["id"] != id);
        }
        let at = self.stamp();
        self.tombstones.push((table.into(), id.into(), at));
    }

    /// A bill with `n` lines, as other clients make them. Writing it again throws the old lines
    /// away without a trace, as the server does.
    /// Every PC is out of its shop from now on, without a question that was answered.
    pub fn remove_devices(&mut self) {
        self.removed = self.devices.keys().cloned().collect();
    }

    /// The next `till_unregister` gets a 503 and is not done.
    pub fn unregister_busy(&mut self) {
        self.unregister_script.push_back((503, json!({"message": "upstream"})));
    }

    /// `till_unregister` (20270268).
    fn unregister(&mut self, user: &str, token: &str, b: &Value) -> (u16, Value) {
        self.unregister_calls += 1;
        if let Some(a) = self.unregister_script.pop_front() {
            return a;
        }
        let dev = b["p_device_id"].as_str().unwrap_or("").to_string();
        let no = |reason: &str, registered: bool| (200, json!({"ok": false, "reason": reason, "registered": registered, "device_id": dev}));
        let tenant = self.tenant_of(user);
        let at = place(&tenant, &dev);
        let prefix = match self.devices.get(&at) {
            Some((p, _, _)) => p.clone(),
            _ => return no("device_unknown", false),
        };
        let yes = |duplicate: bool| (200, json!({"ok": true, "removed": true, "duplicate": duplicate, "device_id": dev, "prefix": prefix, "removed_at": "2026-12-24T10:00:00+00:00"}));
        if self.removed.contains(&at) {
            return yes(true);
        }
        if self.not_owners.contains(user) {
            return no("not_owner", true);
        }
        if !self.fresh.contains(token) {
            return no("reauth_required", true);
        }
        if self.has_entries || !self.sales.is_empty() || !self.shifts.is_empty() {
            return no("has_entries", true);
        }
        self.removed.insert(at);
        yes(false)
    }

    pub fn put_bill(&mut self, id: &str, n: usize, version: u64) {
        self.table_mut("sale_items").retain(|l| l["sale_id"] != id);
        for k in 0..n {
            let l = json!({"id": format!("{id}-v{version}-{k}"), "tenant_id": TENANT, "sale_id": id, "product_id": "PRD-00001", "quantity": 1.5, "updated_at": "2026-01-01T00:00:00+00:00"});
            self.table_mut("sale_items").push(l);
        }
        self.upsert("sales", json!({"id": id, "tenant_id": TENANT, "date": "2026-12-01", "totalAmount": format!("{version}.05"), "bill_no": id}));
    }

    pub fn table_mut(&mut self, table: &str) -> &mut Vec<Value> {
        self.tables.entry(table.to_string()).or_default()
    }

    fn deletions(&self, user: &str, b: &Value) -> (u16, Value) {
        if self.switched_off || self.tenant_of(user).is_empty() {
            return (403, json!({"code": "42501", "message": "Access denied"}));
        }
        let since = us(b["p_since"].as_str().unwrap_or(""));
        let asked: Vec<&str> = b["p_tables"].as_array().map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
        let most = if self.most_deletions == 0 { 2000 } else { self.most_deletions };
        let all: Vec<Value> = self.tombstones.iter().filter(|t| asked.contains(&t.0.as_str()) && us(&t.2) > since).map(|t| json!([t.0, t.1, t.2])).collect();
        (200, json!({"now": self.server_time(), "more": all.len() > most, "rows": all.into_iter().take(most).collect::<Vec<_>>()}))
    }

    /// A bill number some other till already used (for BILL_NO_TAKEN).
    pub fn take_bill_no(&mut self, no: &str) {
        self.bill_nos.insert(format!("{TENANT}/{no}"), format!("other-{no}"));
    }

    /// The other till's bill is gone again.
    pub fn free_bill_no(&mut self, no: &str) {
        self.bill_nos.remove(&format!("{TENANT}/{no}"));
    }

    fn refuse(&mut self, kind: &str, id: &str, code: &str, msg: &str) -> (u16, Value) {
        self.refusals.push((kind.into(), id.into(), code.into()));
        (200, json!({"ok": false, "refused": true, "code": code, "message": format!("{code}: {msg}"), "exception_id": self.refusals.len(), "server_time": self.server_time()}))
    }

    /// A refusal in Postgres' words, without a code in front.
    fn refuse_with(&mut self, kind: &str, id: &str, code: &str, words: &str) -> (u16, Value) {
        let (status, mut answer) = self.refuse(kind, id, code, "");
        answer["message"] = words.into();
        (status, answer)
    }

    fn ever_refused(&self, id: &str) -> bool {
        self.refusals.iter().any(|r| r.1 == id)
    }

    fn applied(&mut self, kind: &str, id: &str) {
        self.log.push((kind.into(), id.into()));
    }
}

/// One PC in one shop: the same PC can be in two.
fn place(tenant: &str, device: &str) -> String {
    format!("{tenant}/{}", device.to_ascii_lowercase())
}

fn is_uuid(s: &str) -> bool {
    s.len() == 36 && s.chars().enumerate().all(|(i, c)| if [8, 13, 18, 23].contains(&i) { c == '-' } else { c.is_ascii_hexdigit() })
}

/// `^[A-Za-z0-9][A-Za-z0-9_-]{7,63}$`
fn is_id(s: &str) -> bool {
    (8..=64).contains(&s.len()) && !s.starts_with(['-', '_']) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// `^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}`, and a time
fn moment(v: &Value) -> Option<i64> {
    v.as_str().filter(|s| s.len() >= 16).and_then(crate::wire::parse_ts)
}

fn raise(code: &str, msg: &str) -> (u16, Value) {
    (400, json!({"code": "P0001", "message": format!("{code}: {msg}"), "details": null, "hint": null}))
}

fn us(s: &str) -> i128 {
    // timestamp -> microseconds (for comparisons; formats differ in fraction digits)
    let secs = crate::wire::parse_ts(s).unwrap_or(i64::MIN / 2) as i128;
    let frac = s.get(19..).and_then(|r| r.strip_prefix('.')).map(|r| r.chars().take_while(char::is_ascii_digit).collect::<String>()).unwrap_or_default();
    let f: i128 = format!("{:0<6}", &frac[..frac.len().min(6)]).parse().unwrap_or(0);
    secs * 1_000_000 + f
}

fn qmilli(v: &Value) -> i64 {
    crate::wire::scaled(v, 3).unwrap_or(0)
}

impl State {
    /// A function of the server that the till calls, or a new row in `clients`.
    pub fn answer(&mut self, user: &str, func: &str, body: &Value) -> (u16, Value) {
        match func {
            "till_process_sale" => self.sale(user, body),
            "till_void_sale" => self.void(user, body),
            "till_process_return" => self.ret(user, body),
            "till_shift_open" => self.shift_open(user, body),
            "till_shift_close" => self.shift_close(user, body),
            "till_register" => self.register(user, body),
            "till_status" => self.status(user, body),
            "phone_sync_probe" => self.probe(user, body),
            "sync_deletions" => self.deletions(user, body),
            "clients" => self.client_insert(user, body),
            "till_key_deposit" | "till_key_fetch" => {
                self.key_rpc_direct += 1;
                (403, json!({"code": "42501", "message": "Access denied"}))
            }
            _ => (404, json!({"code": "PGRST202", "message": format!("Could not find the function public.{func}")})),
        }
    }

    /// `till_process_sale`, in its order. Not here: stock and credit limits (their flags), the plan.
    fn sale(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let Some(b) = b.get("p_bill").filter(|v| v.is_object()) else { return raise("TILL_BILL_INVALID", "the bill must be a JSON object") };
        let sid = b["sale_id"].as_str().unwrap_or("");
        if !is_id(sid) {
            return raise("TILL_BILL_INVALID", "sale_id must be 8 to 64 letters, digits, - or _");
        }
        let tenant = self.tenant_of(user);
        let dev = b["device_id"].as_str().unwrap_or("").to_ascii_lowercase();
        match self.sales.get(sid) {
            Some(s) if s.tenant == tenant => {
                return (200, json!({"ok": true, "duplicate": true, "payload_differs": s.body != *b, "sale_id": sid, "bill_no": s.bill_no, "total": crate::wire::money(s.total), "voided": s.voided, "flags": s.flags, "server_time": self.server_time()}));
            }
            Some(_) => return self.refuse("sale", sid, "TILL_SALE_ID_TAKEN", "this sale id is already used; make a new id"),
            None => {}
        }
        match self.new_sale(&tenant, &dev, sid, b) {
            Ok(answer) => {
                self.refused_bills.retain(|r| r.1 != sid);
                (200, answer)
            }
            Err((code, why)) => {
                if self.devices.contains_key(&place(&tenant, &dev)) {
                    self.refused_bills.insert((dev, sid.into()));
                }
                self.refuse("sale", sid, code, &why)
            }
        }
    }

    fn new_sale(&mut self, tenant: &str, dev: &str, sid: &str, b: &Value) -> Result<Value, (&'static str, String)> {
        let invalid = |why: &str| ("TILL_BILL_INVALID", why.to_string());
        if !is_uuid(dev) {
            return Err(invalid("device_id must be the till's device id"));
        }
        let at = place(tenant, dev);
        let prefix = match self.devices.get(&at) {
            Some((p, _, _)) if !self.removed.contains(&at) => p.clone(),
            _ => return Err(("TILL_DEVICE_UNKNOWN", "this till is not registered to this shop (till_register first)".into())),
        };
        let no = b["bill_no"].as_str().unwrap_or("").to_string();
        if !no.starts_with(&format!("{prefix}/")) {
            return Err(("TILL_BILL_SERIES_MISMATCH", format!("bill {no} is not in this till's series {prefix}")));
        }
        let billed = moment(&b["billed_at"]).ok_or_else(|| invalid("billed_at must be an ISO date and time with its offset"))?;
        if !matches!(b["offline"], Value::Bool(_) | Value::Null) {
            return Err(invalid("offline must be true or false"));
        }
        let cust = b["customer_id"].as_str().filter(|c| !c.is_empty());
        if let Some(c) = cust.filter(|c| !self.clients.contains_key(*c)) {
            if !self.ever_refused(c) {
                self.violations.push(format!("bill {no} names customer {c} before the customer was sent"));
            }
            return Err(("TILL_CUSTOMER_UNKNOWN", format!("customer {c} is not in this shop (send the customer before the bill)")));
        }
        let shift = b["shift_id"].as_str().unwrap_or("").to_string();
        if !shift.is_empty() && !is_uuid(&shift) {
            return Err(invalid("shift_id must be a uuid"));
        }
        match self.shifts.get(&shift) {
            None => self.violations.push(format!("bill {no} before its shift was opened")),
            Some((_, Some(_))) if !self.ever_refused(sid) => self.violations.push(format!("bill {no} after its shift was closed")),
            _ => {}
        }
        if let Some(l) = b["location_id"].as_str().filter(|l| !l.is_empty()) {
            if !self.tables.get("inventory_locations").is_some_and(|t| t.iter().any(|r| r["id"] == *l && r["tenant_id"] == *tenant)) {
                return Err(("TILL_LOCATION_UNKNOWN", format!("location {l} is not a stock location of this shop")));
            }
        }
        let lines = b["lines"].as_array().filter(|l| (1..=500).contains(&l.len())).ok_or_else(|| invalid("lines must hold 1 to 500 lines"))?.clone();
        let products: HashSet<&str> = self.tables.get("products").map(|t| t.iter().filter_map(|r| r["id"].as_str()).collect()).unwrap_or_default();
        let mut sold: HashMap<String, i64> = HashMap::new();
        for (i, l) in lines.iter().enumerate() {
            let pid = l["product_id"].as_str().unwrap_or("");
            if !products.contains(pid) || self.refuse_products.contains(pid) {
                return Err(("TILL_PRODUCT_UNKNOWN", format!("line {} names product {pid} which this shop does not have", i + 1)));
            }
            *sold.entry(pid.into()).or_default() += qmilli(&l["qty"]);
        }
        // The server works the bill out itself, from the prices ON THE BILL, by
        // till_bill_totals (contract s6 step 2): here the independent reference.
        let disc = reference::till_num(&b["bill_discount"]);
        if disc.is_none() && b.get("bill_discount").is_some() {
            return Err(invalid("bill_discount must be a number"));
        }
        let tot = reference::till_bill_totals(&Value::Array(lines), disc.as_ref(), &self.tax_mode).map_err(|m| invalid(m.trim_start_matches("TILL_BILL_INVALID: ")))?;
        let total = reference::paise(&tot.total).unwrap_or(i64::MIN);
        let gst = reference::paise(&tot.gst).unwrap_or(i64::MIN);
        // the tender
        let pays = match b.get("payments") {
            None => Vec::new(),
            Some(p) => p.as_array().ok_or_else(|| invalid("payments must be a list"))?.clone(),
        };
        let (mut credit, mut paid) = (false, HashMap::<String, i64>::new());
        for p in &pays {
            let method = p["method"].as_str().unwrap_or("").to_uppercase();
            let amount = reference::till_num(&p["amount"]).and_then(|a| reference::paise(&reference::round(&a, 2))).filter(|a| *a >= 0);
            let (true, Some(amount)) = (["CASH", "UPI", "CARD", "BANK", "CHEQUE", "CREDIT"].contains(&method.as_str()), amount) else {
                return Err(invalid("each payment needs a method (CASH, UPI, CARD, BANK, CHEQUE, CREDIT) and an amount of 0 or more"));
            };
            if method == "CREDIT" {
                credit = true;
            } else if amount > 0 {
                *paid.entry(method).or_default() += amount;
            }
        }
        let paid_all: i64 = paid.values().sum();
        let unpaid = (total - paid_all).max(0);
        if unpaid > 0 && cust.is_none() {
            return Err(("TILL_UNPAID_NEEDS_CUSTOMER", format!("{} of this bill is unpaid and no customer is named", crate::wire::money(unpaid))));
        }
        let theirs = reference::till_num(&b["client_total"]);
        if theirs.is_none() && !b["client_total"].is_null() {
            return Err(invalid("client_total must be a number"));
        }
        if !b["cash_tendered"].is_null() && reference::till_num(&b["cash_tendered"]).is_none_or(|t| t < reference::till_num(&json!(0)).unwrap_or(t.clone())) {
            return Err(invalid("cash_tendered must be 0 or more"));
        }
        let mut flags = Vec::new();
        if theirs.is_some_and(|t| reference::round(&t, 2) != tot.total) {
            self.total_differs += 1;
            self.total_differs_seen.push(format!("{no}: till {} server {}", b["client_total"], crate::wire::money(total)));
            flags.push("TOTAL_DIFFERS".to_string());
        }
        if paid.len() > 1 || paid_all > total || credit && unpaid > 0 && paid.keys().any(|m| m != "CASH") {
            flags.push("TENDER_BOOKED_DIFFERENTLY".into());
        }
        if billed > self.time() + 600 || billed < self.time() - 60 * 86_400 {
            flags.push("SALE_TIME_NOT_KEPT".into());
        }
        // process_sale: the number itself
        let n = no.rsplit('/').next().unwrap_or("");
        if no.len() > 16 || no.split('/').count() != 3 || n.starts_with('0') || !n.bytes().all(|b| b.is_ascii_digit()) || n.is_empty() {
            return Err(("BILL_NO_INVALID", format!("{no} is not a bill number (<device>/<yy-yy>/<n>, at most 16 characters)")));
        }
        if no.split('/').nth(1) != Some(crate::clock::Stamp::from_unix(billed, 330).fy().as_str()) {
            return Err(("BILL_NO_WRONG_YEAR", format!("bill {no} is not of the year of its date")));
        }
        if self.bill_nos.contains_key(&format!("{tenant}/{no}")) {
            return Err(("BILL_NO_TAKEN", format!("bill number {no} is already on another bill of this shop")));
        }
        // the books take no figure below zero (gl_lines_credit_check): the last step of all
        if total < 0 {
            return Err(("SERVER_REFUSED", "the total of the bill is below zero".into()));
        }
        self.bill_nos.insert(format!("{tenant}/{no}"), sid.to_string());
        let sale = Sale { bill_no: no.clone(), shift_id: shift, voided: false, sold, returned: HashMap::new(), returned_at: HashMap::new(), body: b.clone(), flags: flags.clone(), tenant: tenant.into(), total, way: self.tax_mode.clone(), voided_at: String::new() };
        self.sales.insert(sid.to_string(), sale);
        // the shop's own tables, as the web app and the copy read them
        for (i, l) in b["lines"].as_array().into_iter().flatten().enumerate() {
            self.upsert("sale_items", json!({"id": format!("{sid}-{i}"), "tenant_id": tenant, "sale_id": sid, "line_no": i + 1, "product_id": l["product_id"], "quantity": l["qty"], "rate": l["unit_price"], "deleted_at": null}));
        }
        let cut = disc.as_ref().and_then(|d| reference::paise(&reference::round(d, 2))).unwrap_or(0);
        self.upsert("sales", json!({"id": sid, "tenant_id": tenant, "date": b["billed_at"].as_str().unwrap_or("").get(..10), "bill_no": no, "totalAmount": crate::wire::money(total), "discount": crate::wire::money(cut), "shopId": cust, "paidAmount": crate::wire::money(paid_all.min(total)), "paymentStatus": if unpaid == 0 { "PAID" } else if paid_all > 0 { "PARTIAL" } else { "UNPAID" }, "voided_at": null, "deleted_at": null}));
        self.applied("sale", sid);
        Ok(json!({"ok": true, "duplicate": false, "sale_id": sid, "bill_no": no, "total": crate::wire::money(total), "gst": crate::wire::money(gst), "flags": flags, "server_time": self.server_time()}))
    }

    fn void(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let sid = b["p_sale_id"].as_str().unwrap_or("").to_string();
        if sid.is_empty() {
            return raise("TILL_BILL_INVALID", "sale_id is required");
        }
        let (tenant, now) = (self.tenant_of(user), self.server_time());
        let paid_back = self.returns.iter().any(|(r, s)| *s == sid && self.refunds.get(r).is_some_and(|a| *a > 0));
        match self.sales.get_mut(&sid).filter(|s| s.tenant == tenant) {
            None => {
                if !self.ever_refused(&sid) {
                    self.violations.push(format!("void of {sid} before its bill"));
                }
                self.refuse("void", &sid, "TILL_SALE_UNKNOWN", "the server has no such bill for this shop (send the bill first)")
            }
            Some(s) if s.voided => (200, json!({"ok": true, "duplicate": true, "sale_id": sid, "bill_no": s.bill_no, "voided_at": s.voided_at, "server_time": now})),
            // a refund to nobody by name was money: void_sale wants it undone first
            Some(s) if paid_back && s.body["customer_id"].as_str().is_none_or(str::is_empty) => {
                self.refuse_with("void", &sid, "SERVER_REFUSED", "Money was paid back on a return of this bill. Delete that refund first, then void the bill.")
            }
            Some(s) => {
                s.voided = true;
                s.voided_at = now.clone();
                let no = s.bill_no.clone();
                self.applied("void", &sid);
                if let Some(r) = self.table_mut("sales").iter_mut().find(|r| r["id"] == sid.as_str()) {
                    r["voided_at"] = json!(now);
                }
                (200, json!({"ok": true, "duplicate": false, "sale_id": sid, "bill_no": no, "voided_at": now, "server_time": now}))
            }
        }
    }

    fn ret(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let Some(r) = b.get("p_return").filter(|v| v.is_object()) else { return raise("TILL_BILL_INVALID", "the return must be a JSON object") };
        let rid = r["return_id"].as_str().unwrap_or("").to_string();
        let sid = r["sale_id"].as_str().unwrap_or("").to_string();
        if !is_id(&rid) {
            return raise("TILL_BILL_INVALID", "return_id must be 8 to 64 letters, digits, - or _");
        }
        let (tenant, now) = (self.tenant_of(user), self.server_time());
        if let Some(s) = self.returns.get(&rid) {
            if self.sales.get(s).is_some_and(|s| s.tenant != tenant) {
                return self.refuse("return", &rid, "TILL_SALE_ID_TAKEN", "this return id is already used; make a new id");
            }
            return (200, json!({"ok": true, "duplicate": true, "return_id": rid, "sale_id": s, "total_amount": crate::wire::money(self.refunds[&rid]), "server_time": now}));
        }
        let Some(s) = self.sales.get(&sid).filter(|s| s.tenant == tenant).cloned() else {
            if !self.ever_refused(&sid) {
                self.violations.push(format!("return {rid} before its bill {sid}"));
            }
            return self.refuse("return", &rid, "TILL_SALE_UNKNOWN", "the server has no such bill for this shop (send the bill first)");
        };
        if s.voided {
            return self.refuse("return", &rid, "TILL_RETURN_ON_VOID", "the bill is voided or deleted; nothing can be returned against it");
        }
        let lines = r["lines"].as_array().cloned().unwrap_or_default();
        if lines.is_empty() {
            return self.refuse("return", &rid, "TILL_BILL_INVALID", "a return needs at least one line");
        }
        let mut add: HashMap<String, i64> = HashMap::new();
        for l in &lines {
            let pid = l["product_id"].as_str().unwrap_or("").to_string();
            let q = if reference::till_num(&l["qty"]).is_some() { qmilli(&l["qty"]) } else { 0 };
            if q <= 0 {
                return self.refuse("return", &rid, "TILL_BILL_INVALID", "a return line has a bad quantity");
            }
            let Some(&sold) = s.sold.get(&pid) else { return self.refuse("return", &rid, "TILL_RETURN_NOT_ON_BILL", "the product is not on the bill") };
            let before = s.returned.get(&pid).copied().unwrap_or(0) + add.get(&pid).copied().unwrap_or(0);
            if before + q > sold {
                return self.refuse("return", &rid, "TILL_RETURN_TOO_MANY", "more than sold, less what was returned");
            }
            *add.entry(pid).or_default() += q;
        }
        // what the bill has left to give back, after every return that stands: also those of the web
        let earlier: i64 = self.tables.get("sales_returns").into_iter().flatten().filter(|x| x["sale_id"] == sid.as_str() && x["deleted_at"].is_null()).filter_map(|x| crate::wire::scaled(&x["total_amount"], 2)).sum();
        let rest = (s.total - earlier).max(0);
        let mut returned_at = s.returned_at.clone();
        let mut items = Vec::new();
        for l in &lines {
            if self.no_limit_on_returns {
                items.push(l.clone());
                continue;
            }
            for (group, q) in reference::split(&s.body["lines"], &l["product_id"], qmilli(&l["qty"]), &l["line_no"], &returned_at) {
                *returned_at.entry(group).or_default() += q;
                items.push(json!({"product_id": l["product_id"], "qty": format!("{}.{:03}", q / 1000, q % 1000), "group": group}));
            }
        }
        let mut refund = reference::refund(&s.body["lines"], &s.body["bill_discount"], &Value::Array(items.clone()), if self.bill_gst_way { &s.way } else { &self.tax_mode });
        if self.bill_gst_way && s.sold.iter().all(|(p, sold)| s.returned.get(p).copied().unwrap_or(0) + add.get(p).copied().unwrap_or(0) >= *sold) {
            if (refund - rest).abs() <= 100 {
                refund = rest;
            }
        }
        let goods = refund;
        let row = self.tables.get("sales").into_iter().flatten().find(|x| x["id"] == sid.as_str()).cloned().unwrap_or_default();
        let named = row["shopId"].as_str().filter(|c| !c.is_empty());
        let mut by_paid = false;
        if !self.no_limit_on_returns {
            refund = refund.min(rest);
            // A walk-in is paid back at once: no more than came in. Not all paid is only what the web made of the
            // bill (`edit_sale`): the till sells to a walk-in for the whole amount.
            if named.is_none() && ["UNPAID", "PARTIAL", "PENDING"].iter().any(|p| row["paymentStatus"] == *p) {
                let paid = (crate::wire::scaled(&row["paidAmount"], 2).unwrap_or(0) - earlier).max(0);
                by_paid = paid < refund;
                refund = refund.min(paid);
            }
        }
        if let (Some(owes), Some(client), Some("CASH" | "UPI" | "CARD")) = (&self.pays_back, named, r["refund_method"].as_str()) {
            let credit = (refund - owes.get(client).copied().unwrap_or(0)).max(0);
            if refund > credit {
                let words = match credit {
                    0 => "This customer holds no credit to pay back. A return on an unpaid bill only lowers what they owe.".into(),
                    c => format!("Only Rs {} can be paid back: that is the credit this customer holds.", crate::wire::money(c)),
                };
                return self.refuse("return", &rid, "REFUND_OVER_CREDIT", &words);
            }
        }
        if goods - refund > 100 {
            self.refund_cuts.push(format!("{}: goods {} booked {}{}", s.bill_no, crate::wire::money(goods), crate::wire::money(refund), if by_paid { ", PAID" } else { "" }));
        }
        if crate::wire::scaled(&r["client_total"], 2).is_some_and(|t| t != refund) {
            self.refund_differs.push(format!("{}: till {} server {}", s.bill_no, r["client_total"], crate::wire::money(refund)));
        }
        let s = self.sales.get_mut(&sid).expect("sale");
        let body = s.body.clone();
        for (k, v) in add {
            *s.returned.entry(k).or_default() += v;
        }
        s.returned_at = returned_at;
        self.upsert("sales_returns", json!({"id": rid, "tenant_id": tenant, "sale_id": sid, "total_amount": crate::wire::money(refund), "date": "2026-12-12", "deleted_at": null}));
        for (i, l) in items.iter().enumerate() {
            // the price and GST rate of the group; before 20270253 of the product's first line
            let mut on_bill = body["lines"].as_array().into_iter().flatten();
            let first = match l["group"].as_u64() {
                Some(g) => on_bill.nth(g as usize),
                None => on_bill.find(|x| x["product_id"] == l["product_id"]),
            };
            let first = first.cloned().unwrap_or_default();
            self.upsert("sales_return_items", json!({"id": format!("{rid}-{i}"), "tenant_id": tenant, "return_id": rid, "product_id": l["product_id"], "quantity": l["qty"], "rate": first["unit_price"], "tax_rate": first["gst_rate"], "deleted_at": null}));
        }
        self.returns.insert(rid.clone(), sid.clone());
        self.refunds.insert(rid.clone(), refund);
        self.applied("return", &rid);
        (200, json!({"ok": true, "duplicate": false, "return_id": rid, "sale_id": sid, "total_amount": crate::wire::money(refund), "server_time": now}))
    }

    fn shift_open(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let p = &b["p_shift"];
        let id = p["shift_id"].as_str().unwrap_or("").to_string();
        if !is_uuid(&id) {
            return raise("TILL_BILL_INVALID", "shift_id must be a uuid");
        }
        let (tenant, now) = (self.tenant_of(user), self.server_time());
        if self.shifts.contains_key(&id) {
            if self.shift_shop.get(&id) != Some(&tenant) {
                return self.refuse("shift_open", &id, "TILL_SALE_ID_TAKEN", "this shift id is already used; make a new id");
            }
            return (200, json!({"ok": true, "duplicate": true, "shift_id": id, "server_time": now}));
        }
        let at = place(&tenant, p["device_id"].as_str().unwrap_or(""));
        if !self.devices.contains_key(&at) || self.removed.contains(&at) {
            return self.refuse("shift_open", &id, "TILL_DEVICE_UNKNOWN", "this till is not registered to this shop");
        }
        if reference::till_num(&p["opening_cash"]).and_then(|c| reference::paise(&reference::round(&c, 2))).is_none_or(|c| c < 0) {
            return self.refuse("shift_open", &id, "TILL_BILL_INVALID", "opening_cash must be 0 or more");
        }
        if moment(&p["opened_at"]).is_none() {
            return self.refuse("shift_open", &id, "TILL_BILL_INVALID", "opened_at must be an ISO date and time with its offset");
        }
        self.shifts.insert(id.clone(), (true, None));
        self.shift_shop.insert(id.clone(), tenant);
        self.applied("shift_open", &id);
        (200, json!({"ok": true, "duplicate": false, "shift_id": id, "server_time": now}))
    }

    /// Not here: what the drawer should hold and the flag SHIFT_DIFFERENCE. The till reads neither.
    fn shift_close(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let p = &b["p_shift"];
        let id = p["shift_id"].as_str().unwrap_or("").to_string();
        if !is_uuid(&id) {
            return raise("TILL_BILL_INVALID", "shift_id must be a uuid");
        }
        let (tenant, now) = (self.tenant_of(user), self.server_time());
        let on_server = self.sales.values().filter(|s| s.shift_id == id).count() as i64;
        let Some((open, closed)) = self.shifts.get(&id).copied().filter(|_| self.shift_shop.get(&id) == Some(&tenant)) else {
            self.violations.push(format!("close of shift {id} before it was opened"));
            return self.refuse("shift_close", &id, "TILL_SHIFT_UNKNOWN", "the server has no such open shift for this shop (send the open first)");
        };
        // a repeat: the count of the first close stands
        let on_till = closed.unwrap_or_else(|| p["bills_on_till"].as_i64().unwrap_or(0));
        if closed.is_none() {
            let good = |v: &Value| v.is_null() || v.as_object().is_some_and(|o| {
                o.iter().all(|(m, a)| ["CASH", "UPI", "CARD", "BANK", "CHEQUE"].contains(&m.to_uppercase().as_str()) && reference::till_num(a).and_then(|a| reference::paise(&reference::round(&a, 2))).is_some_and(|a| a >= 0))
            });
            if !good(&p["counted"]) || !good(&p["expected"]) {
                return self.refuse("shift_close", &id, "TILL_BILL_INVALID", "counted and expected are {method: amount} with amounts of 0 or more");
            }
            if moment(&p["closed_at"]).is_none() {
                return self.refuse("shift_close", &id, "TILL_BILL_INVALID", "closed_at must be an ISO date and time with its offset");
            }
            self.shifts.insert(id.clone(), (open, Some(on_till)));
            self.applied("shift_close", &id);
        }
        (200, json!({"ok": true, "duplicate": closed.is_some(), "shift_id": id, "provisional": on_server < on_till, "bills_on_server": on_server, "server_time": now}))
    }

    fn client_insert(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let tenant = self.tenant_of(user);
        let id = b["id"].as_str().unwrap_or("").to_string();
        if b["tenant_id"].as_str() != Some(tenant.as_str()) {
            return (403, json!({"code": "42501", "message": "new row violates row-level security policy for table \"clients\""}));
        }
        if !self.clients.contains_key(&id) {
            let mut row = b.clone();
            row["updated_at"] = Value::String(self.stamp());
            self.clients.insert(id.clone(), row.clone());
            self.upsert("clients", row);
            self.applied("customer", &id);
        }
        (201, Value::Null)
    }

    /// The highest bill number per year of a till.
    fn series(&self, tenant: &str, prefix: &str) -> Vec<Value> {
        let mut hi: std::collections::BTreeMap<String, i64> = Default::default();
        for (no, owner) in self.bill_nos.iter().filter_map(|(k, o)| Some((k.strip_prefix(tenant)?.strip_prefix('/')?, o))) {
            if owner.starts_with("other-") {
                continue; // numbers used elsewhere (fault injection): not this till's
            }
            let parts: Vec<&str> = no.split('/').collect();
            if parts.len() == 3 && parts[0] == prefix {
                let e = hi.entry(parts[1].to_string()).or_default();
                *e = (*e).max(parts[2].parse().unwrap_or(0));
            }
        }
        hi.into_iter().map(|(fy, h)| json!({"fy": fy, "highest": h})).collect()
    }

    fn register(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let tenant = self.tenant_of(user);
        let dev = b["p_device_id"].as_str().unwrap_or("").to_string();
        if b["p_device_id"].is_null() {
            return raise("DEVICE_INVALID", "a device id is required");
        }
        if !is_uuid(&dev) {
            return (400, json!({"code": "22P02", "message": format!("invalid input syntax for type uuid: \"{dev}\"")}));
        }
        let at = place(&tenant, &dev);
        let (prefix, label) = match self.devices.get(&at) {
            Some(_) if self.removed.contains(&at) => return raise("DEVICE_INVALID", "this device was taken out of the shop"),
            Some((p, l, _)) => (p.clone(), l.clone()),
            None => {
                let n = self.devices.values().filter(|d| d.2 == tenant).count() + 1;
                let p = format!("C{n}");
                let l = b["p_label"].as_str().map(|l| l.trim().chars().take(60).collect::<String>()).filter(|l| !l.is_empty());
                self.devices.insert(at, (p.clone(), l.clone(), tenant.clone()));
                (p, l)
            }
        };
        let series = self.series(&tenant, &prefix);
        (200, json!({"device_id": dev, "kind": "DESKTOP", "prefix": prefix, "label": label, "series": series, "tenant_id": tenant, "key_versions": [], "server_time": self.server_time()}))
    }

    /// `till-key` function, action deposit (contract s9).
    fn till_key(&mut self, user: &str, b: &Value) -> (u16, Value) {
        self.key_calls += 1;
        let fail = |status: u16, code: &str| (status, json!({"ok": false, "code": code}));
        let dev = b["device_id"].as_str().unwrap_or("").to_string();
        if b["action"] != "deposit" || !is_uuid(&dev) {
            return fail(400, "TILL_KEY_BAD_REQUEST");
        }
        if self.wrap_key_missing {
            return fail(503, "TILL_KEY_WRAP_KEY_MISSING");
        }
        let key = match b["key"].as_str().and_then(b64_strict) {
            Some(k) if (16..=256).contains(&k.len()) => k,
            _ => {
                self.key_bad += 1;
                return fail(400, "TILL_KEY_BAD_KEY");
            }
        };
        let tenant = self.tenant_of(user);
        if !self.devices.contains_key(&place(&tenant, &dev)) {
            return fail(404, "TILL_KEY_DEVICE_UNKNOWN");
        }
        let fp = key_fingerprint(&dev, &key);
        let gen = self.wrap_gen.max(1);
        let held = self.key_store.entry(dev.clone()).or_default();
        if let Some(i) = held.iter().position(|f| *f == fp) {
            // a repeat deposit of a held key: re-wrapped if the wrapping key was rotated
            let g = self.key_wrap_gen.entry(dev).or_insert(gen);
            if *g < gen {
                *g = gen;
                self.key_rewraps += 1;
            }
            return (200, json!({"ok": true, "duplicate": true, "version": i + 1}));
        }
        held.push(fp);
        self.key_wrap_gen.insert(dev, gen);
        let version = held.len();
        self.key_deposits += 1;
        (200, json!({"ok": true, "duplicate": false, "version": version, "kid": "0badc0de"}))
    }

    fn status(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let tenant = self.tenant_of(user);
        let dev = b["p_device_id"].as_str().unwrap_or("");
        let at = place(&tenant, dev);
        // only refused bills: the server keeps no PC with a refused void, return or shift
        let refused = self.refused_bills.iter().filter(|r| r.0.eq_ignore_ascii_case(dev)).count();
        let device = match self.devices.get(&at) {
            Some((p, l, _)) => json!({"prefix": p, "label": l, "kind": if self.removed.contains(&at) { "REMOVED" } else { "DESKTOP" }, "series": self.series(&tenant, p), "refused_open": refused}),
            _ => Value::Null,
        };
        (200, json!({"server_time": self.server_time(), "tenant_id": tenant, "user": {"id": user, "name": "Owner"}, "plan": "PRO",
            "offline_days": self.offline_days, "offline_banner_after_hours": 24, "clock_back_limit_hours": 6, "clock_warn_minutes": 10,
            "sale_time_window": {"past_days": 60, "future_minutes": 10},
            "shop": {"tax_mode": self.tax_mode, "block_negative_stock": false, "gst_registration_type": "REGULAR", "state_code": "32"},
            "device": device}))
    }

    fn probe(&mut self, user: &str, b: &Value) -> (u16, Value) {
        let tenant = self.tenant_of(user);
        if self.switched_off || b["p_tenant_id"].as_str() != Some(tenant.as_str()) {
            return (403, json!({"code": "42501", "message": "Access denied"}));
        }
        let mut t = serde_json::Map::new();
        for (key, since) in b["p_since"].as_object().cloned().unwrap_or_default() {
            let since = us(since.as_str().unwrap_or(""));
            let rows: Vec<&Value> = self.tables.get(&key).map(|v| v.iter().filter(|r| us(r["updated_at"].as_str().unwrap_or("")) > since).collect()).unwrap_or_default();
            let m = rows.iter().filter_map(|r| r["updated_at"].as_str()).max_by_key(|s| us(s)).map(str::to_string);
            let mut a = json!({"c": rows.len().min(1000), "m": m});
            if key == "inventory_balances" {
                let d: Vec<Value> = self.deleted_balances.iter().filter(|(_, at)| us(at) > since).map(|(id, at)| json!([id, at])).collect();
                a["d"] = Value::Array(d);
            }
            t.insert(key, a);
        }
        (200, json!({"v": 2, "now": self.server_time(), "restored_at": self.restored_at, "t": t}))
    }

    fn read(&mut self, user: &str, table: &str, q: &HashMap<String, String>) -> (u16, Value) {
        let tenant = self.tenant_of(user);
        if q.get("tenant_id").map(String::as_str) != Some(&format!("eq.{tenant}")) {
            return (400, json!({"code": "PGRST100", "message": "tenant filter missing"}));
        }
        if table == "sales" && !self.bill_gst_way && q.get("select").is_some_and(|s| s.split(',').any(|c| c == "gst_mode")) {
            return (400, json!({"code": "42703", "message": "column sales.gst_mode does not exist"}));
        }
        *self.reads.entry(table.to_string()).or_default() += 1;
        if self.broken == Some(table) {
            return (400, json!({"code": "42703", "message": "a column is not there"}));
        }
        // PostgREST turns every value of a filter into the column's type first
        let empty = |v: &str| ["gt.\"\"", "eq.\"\"", "gt.,", "gt.)"].iter().any(|e| v.contains(e)) || v == "gt.";
        if UUID_IDS.contains(&table) && (q.get("and").is_some_and(|v| empty(v)) || q.get("or").is_some_and(|v| empty(v)) || q.get("id").is_some_and(|v| empty(v) || v.contains("\"\""))) {
            return (400, json!({"code": "22P02", "message": "invalid input syntax for type uuid: \"\""}));
        }
        if self.switched_off || self.hidden.contains(table) {
            self.last_total = 0;
            return (200, json!([]));
        }
        let rows = match table {
            "party_price_lists" | "item_units" | "product_categories" => Vec::new(),
            t => match self.tables.get(t) {
                Some(v) => v.clone(),
                None if matches!(t, "products" | "clients" | "inventory_balances" | "inventory_locations" | "business_profile") => Vec::new(),
                None if crate::shop::TABLES.iter().any(|x| x.name == t || x.lines.as_ref().is_some_and(|l| l.name == t)) => Vec::new(),
                None => return (404, json!({"code": "PGRST205", "message": format!("Could not find the table 'public.{t}'")})),
            },
        };
        let mut rows: Vec<Value> = rows.into_iter().filter(|r| r.get("tenant_id").and_then(Value::as_str).map(|t| t == tenant).unwrap_or(true)).collect();
        if let Some(g) = q.get("updated_at").and_then(|v| v.strip_prefix("gt.")) {
            let g = us(g);
            rows.retain(|r| us(r["updated_at"].as_str().unwrap_or("")) > g);
        }
        if let Some(or) = q.get("or") {
            // (updated_at.gt."U",and(updated_at.eq."U",id.gt."I"))
            let parts: Vec<&str> = or.split('"').collect();
            if parts.len() < 6 {
                return (400, json!({"code": "PGRST100", "message": "bad or= filter"}));
            }
            let (u, i) = (us(parts[1]), parts[5].to_string());
            rows.retain(|r| {
                let ru = us(r["updated_at"].as_str().unwrap_or(""));
                ru > u || (ru == u && r["id"].as_str().unwrap_or("") > i.as_str())
            });
        }
        if let Some(all) = q.get("and") {
            let Some(f) = logic(&format!("and{all}")) else { return (400, json!({"code": "PGRST100", "message": format!("failed to parse logic tree ({all})")})) };
            rows.retain(|r| f.holds(r));
        }
        for (k, v) in q {
            if let Some(list) = v.strip_prefix("in.") {
                let Some(ids) = in_ids(list) else { return (400, json!({"code": "PGRST100", "message": "in list"})) };
                rows.retain(|r| ids.iter().any(|i| Some(i.as_str()) == r[k].as_str()));
            }
        }
        if q.get("order").is_some_and(|o| o == "id.asc") {
            let after = q.get("id").and_then(|v| v.strip_prefix("gt.")).unwrap_or("");
            rows.retain(|r| r["id"].as_str().unwrap_or("") > after);
            rows.sort_by_key(|r| r["id"].as_str().unwrap_or("").to_string());
        } else {
            rows.sort_by(|a, b| (us(a["updated_at"].as_str().unwrap_or("")), a["id"].as_str().unwrap_or("").to_string()).cmp(&(us(b["updated_at"].as_str().unwrap_or("")), b["id"].as_str().unwrap_or("").to_string())));
        }
        self.last_total = rows.len();
        let most = if self.row_limit == 0 { usize::MAX } else { self.row_limit };
        rows.truncate(q.get("limit").and_then(|l| l.parse().ok()).unwrap_or(usize::MAX).min(most));
        if let Some(cols) = q.get("select").filter(|c| *c != "*") {
            // a test row need not have every column
            rows = rows.iter().map(|r| Value::Object(cols.split(',').map(|c| (c.to_string(), r.get(c).cloned().unwrap_or(Value::Null))).collect())).collect();
        }
        (200, Value::Array(rows))
    }
}

/// PostgREST's `and=(...)`: what the shop's copy asks with. Anything else does not parse.
enum Logic {
    And(Vec<Logic>),
    Or(Vec<Logic>),
    /// column, operator, value
    Is(String, String, String),
}

fn logic(s: &str) -> Option<Logic> {
    for (name, make) in [("and(", Logic::And as fn(Vec<Logic>) -> Logic), ("or(", Logic::Or)] {
        if let Some(inner) = s.strip_prefix(name).and_then(|r| r.strip_suffix(')')) {
            let (mut parts, mut depth, mut quoted, mut from) = (Vec::new(), 0, false, 0);
            let mut escaped = false;
            for (i, c) in inner.char_indices() {
                if escaped || c == '\\' {
                    escaped = !escaped;
                    continue;
                }
                match c {
                    '"' => quoted = !quoted,
                    '(' if !quoted => depth += 1,
                    ')' if !quoted => depth -= 1,
                    ',' if !quoted && depth == 0 => {
                        parts.push(logic(&inner[from..i])?);
                        from = i + 1;
                    }
                    _ => {}
                }
            }
            parts.push(logic(&inner[from..])?);
            return (depth == 0 && !quoted).then(|| make(parts));
        }
    }
    let mut w = s.splitn(3, '.');
    let (col, op, val) = (w.next()?, w.next()?, w.next()?);
    let known = !col.is_empty() && col.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') && ["gt", "gte", "eq", "is"].contains(&op);
    if !known {
        return None;
    }
    Some(Logic::Is(col.into(), op.into(), unquoted(val)?))
}

/// `"a\"b"` -> `a"b`; a value without quotes as it is.
fn unquoted(s: &str) -> Option<String> {
    let Some(inner) = s.strip_prefix('"') else { return Some(s.into()) };
    let mut out = String::new();
    let mut c = inner.strip_suffix('"')?.chars();
    while let Some(x) = c.next() {
        out.push(if x == '\\' { c.next()? } else { x });
    }
    Some(out)
}

/// `("a","b")`
fn in_ids(list: &str) -> Option<Vec<String>> {
    let inner = list.strip_prefix('(')?.strip_suffix(')')?;
    let (mut out, mut from, mut quoted, mut escaped) = (Vec::new(), 0, false, false);
    for (i, c) in inner.char_indices() {
        if escaped || c == '\\' {
            escaped = !escaped;
            continue;
        }
        match c {
            '"' => quoted = !quoted,
            ',' if !quoted => {
                out.push(unquoted(&inner[from..i])?);
                from = i + 1;
            }
            _ => {}
        }
    }
    out.push(unquoted(&inner[from..])?);
    Some(out)
}

impl Logic {
    fn holds(&self, r: &Value) -> bool {
        match self {
            Logic::And(all) => all.iter().all(|l| l.holds(r)),
            Logic::Or(any) => any.iter().any(|l| l.holds(r)),
            Logic::Is(col, op, val) => {
                let Some(have) = r.get(col).and_then(Value::as_str) else { return op == "is" && val == "null" };
                let order = if col == "updated_at" { us(have).cmp(&us(val)) } else { have.cmp(val.as_str()) };
                match op.as_str() {
                    "gt" => order.is_gt(),
                    "gte" => order.is_ge(),
                    "eq" => order.is_eq(),
                    _ => false,
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------- HTTP

struct Req {
    method: String,
    path: String,
    query: HashMap<String, String>,
    headers: HashMap<String, String>,
    body: String,
}

fn pct_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut o = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                o.push(v);
                i += 3;
                continue;
            }
        }
        o.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&o).into_owned()
}

fn read_req(s: &mut TcpStream) -> Option<Req> {
    s.set_read_timeout(Some(Duration::from_secs(5))).ok()?;
    let mut buf = Vec::new();
    let mut tmp = [0u8; 8192];
    let head_end;
    loop {
        let n = s.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            head_end = p + 4;
            break;
        }
        if buf.len() > 1 << 20 {
            return None;
        }
    }
    let head = String::from_utf8_lossy(&buf[..head_end]).into_owned();
    let mut lines = head.split("\r\n");
    let first = lines.next()?;
    let mut it = first.split(' ');
    let method = it.next()?.to_string();
    let target = it.next()?.to_string();
    let mut headers = HashMap::new();
    for l in lines {
        if let Some((k, v)) = l.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    let len: usize = headers.get("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
    let mut body = buf[head_end..].to_vec();
    while body.len() < len {
        let n = s.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    let (path, qs) = target.split_once('?').unwrap_or((&target, ""));
    let mut query = HashMap::new();
    for kv in qs.split('&').filter(|x| !x.is_empty()) {
        let (k, v) = kv.split_once('=').unwrap_or((kv, ""));
        query.insert(pct_decode(k), pct_decode(v));
    }
    Some(Req { method, path: path.to_string(), query, headers, body: String::from_utf8_lossy(&body).into_owned() })
}

fn write_resp(s: &mut TcpStream, code: u16, body: &Value, cut: bool) {
    write_page(s, code, body, cut, None)
}

/// `total`: the count that `Prefer: count=exact` asked for.
fn write_page(s: &mut TcpStream, code: u16, body: &Value, cut: bool, total: Option<usize>) {
    let text = if body.is_null() { String::new() } else { body.to_string() };
    let reason = match code {
        200 => "OK",
        201 => "Created",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        _ => "Status",
    };
    let range = total.map(|t| format!("Content-Range: 0-{}/{t}\r\n", body.as_array().map_or(0, Vec::len).saturating_sub(1))).unwrap_or_default();
    let head = format!("HTTP/1.1 {code} {reason}\r\n{range}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", text.len());
    let _ = s.write_all(head.as_bytes());
    if cut {
        let _ = s.write_all(&text.as_bytes()[..text.len() / 2]);
        let _ = s.flush();
        let _ = s.shutdown(std::net::Shutdown::Both);
        return;
    }
    let _ = s.write_all(text.as_bytes());
    let _ = s.flush();
}

fn handle(state: &Arc<Mutex<State>>, mut s: TcpStream) {
    let Some(req) = read_req(&mut s) else { return };
    let mut st = state.lock().unwrap_or_else(|p| p.into_inner());
    st.requests += 1;
    if req.headers.get("apikey").map(String::as_str) != Some(ANON) {
        drop(st);
        return write_resp(&mut s, 401, &json!({"message": "Invalid API key"}), false);
    }
    // ---- auth
    if req.path == "/auth/v1/token" {
        let b: Value = serde_json::from_str(&req.body).unwrap_or(Value::Null);
        let grant = req.query.get("grant_type").cloned().unwrap_or_default();
        let (code, out, fault) = if grant == "password" {
            let email = b["email"].as_str().unwrap_or("");
            let pw = b["password"].as_str().unwrap_or("");
            let set = st.sign_in_answer.clone();
            match st.users.iter().find(|u| u.0 == email && u.1 == pw).cloned() {
                _ if set.is_some() => {
                    let (code, v) = set.unwrap_or_default();
                    (code, serde_json::from_str(&v).unwrap_or(Value::Null), Fault::None)
                }
                Some(u) => {
                    st.password_logins += 1;
                    st.next_family += 1;
                    let fam = st.next_family;
                    let pair = st.issue(&u.2, fam, None);
                    let t = pair["access_token"].as_str().unwrap_or("").to_string();
                    st.fresh.insert(t);
                    (200, pair, Fault::None)
                }
                None => (400, json!({"error": "invalid_grant", "error_description": "Invalid login credentials", "error_code": "invalid_credentials"}), Fault::None),
            }
        } else if grant == "refresh_token" {
            let rt = b["refresh_token"].as_str().unwrap_or("").to_string();
            let f = st.pick_fault();
            let f = if matches!(f, Fault::DropBefore | Fault::Fail503 | Fault::DropAfter) { f } else { Fault::None };
            if matches!(f, Fault::DropBefore | Fault::Fail503) {
                st.faults_hit += 1;
                drop(st);
                if f == Fault::Fail503 {
                    write_resp(&mut s, 503, &json!({"message": "upstream"}), false);
                }
                return;
            }
            st.refreshes += 1;
            let ans = match st.refresh.get(&rt).cloned() {
                None => (400, json!({"error": "invalid_grant", "error_code": "refresh_token_not_found", "error_description": "Invalid Refresh Token: Refresh Token Not Found"})),
                Some(r) if r.revoked => (400, json!({"error": "invalid_grant", "error_code": "refresh_token_already_used", "error_description": "Invalid Refresh Token: Already Used"})),
                Some(r) if r.child.is_none() => {
                    let p = Some(rt.clone());
                    (200, st.issue(&r.user, r.family, p))
                }
                Some(r) => {
                    let active = st.active_of(&rt);
                    let in_window = r.rotated_at.map(|t| t.elapsed() <= st.reuse_window).unwrap_or(false);
                    let parent_of_active = st.refresh.get(&active).and_then(|a| a.parent.clone()) == Some(rt.clone());
                    if in_window || parent_of_active {
                        (200, st.pair_for(&active))
                    } else {
                        st.revocations += 1;
                        let fam = r.family;
                        for v in st.refresh.values_mut() {
                            if v.family == fam {
                                v.revoked = true;
                            }
                        }
                        (400, json!({"error": "invalid_grant", "error_code": "refresh_token_already_used", "error_description": "Invalid Refresh Token: Already Used"}))
                    }
                }
            };
            (ans.0, ans.1, f)
        } else {
            (400, json!({"error": "unsupported_grant_type"}), Fault::None)
        };
        if fault == Fault::DropAfter {
            st.faults_hit += 1;
            st.faults_after_commit += 1;
            return;
        }
        drop(st);
        return write_resp(&mut s, code, &out, false);
    }
    if req.path == "/auth/v1/logout" {
        let t = req.headers.get("authorization").and_then(|v| v.strip_prefix("Bearer ")).unwrap_or("").to_string();
        st.sign_outs.push((t, req.query.get("scope").cloned().unwrap_or_default()));
        drop(st);
        return write_resp(&mut s, 204, &Value::Null, false);
    }
    // ---- PostgREST: the access token
    let bearer = req.headers.get("authorization").and_then(|v| v.strip_prefix("Bearer ")).unwrap_or("").to_string();
    let user = match st.access.get(&bearer) {
        Some((u, until)) if Instant::now() < *until => u.clone(),
        _ => {
            drop(st);
            return write_resp(&mut s, 401, &json!({"code": "PGRST301", "message": "JWT expired"}), false);
        }
    };
    let body: Value = serde_json::from_str(&req.body).unwrap_or(Value::Null);
    let write_fn = req.path.strip_prefix("/rest/v1/rpc/").filter(|f| f.starts_with("till_") && *f != "till_status" && *f != "till_register");
    let key_fn = req.path == KEY_FN;
    let is_write = write_fn.is_some() || (req.method == "POST" && req.path == "/rest/v1/clients") || key_fn;
    let scripted = if key_fn { st.key_script.pop_front() } else { None };
    let fault = if key_fn && st.key_fn_down {
        st.key_calls += 1;
        Fault::DropBefore
    } else if let Some(k) = scripted {
        match k {
            KeyFault::DropBefore => {
                st.key_calls += 1;
                Fault::DropBefore
            }
            KeyFault::DropAfter => Fault::DropAfter,
            KeyFault::BadGateway => {
                st.key_calls += 1;
                drop(st);
                return write_resp(&mut s, 502, &json!({"message": "Bad Gateway"}), false);
            }
        }
    } else if write_fn == Some("till_unregister") && st.lose_unregister > 0 {
        st.lose_unregister -= 1;
        Fault::DropAfter
    } else if write_fn == Some("till_process_sale") && st.lose_sales > 0 {
        st.lose_sales -= 1;
        Fault::DropAfter
    } else if is_write {
        st.writes += 1;
        st.pick_fault()
    } else {
        // reads: only "no answer" and 503
        match st.pick_fault() {
            f @ (Fault::DropBefore | Fault::Fail503) => f,
            _ => Fault::None,
        }
    };
    if is_write && fault != Fault::None {
        st.write_faults += 1;
    }
    match fault {
        Fault::DropBefore => {
            st.faults_hit += 1;
            return;
        }
        Fault::Fail503 => {
            st.faults_hit += 1;
            drop(st);
            return write_resp(&mut s, 503, &json!({"code": "PGRST003", "message": "Timed out acquiring connection from connection pool."}), false);
        }
        Fault::Expire401 => {
            st.faults_hit += 1;
            st.access.remove(&bearer);
            drop(st);
            return write_resp(&mut s, 401, &json!({"code": "PGRST301", "message": "JWT expired"}), false);
        }
        _ => {}
    }
    let run = |st: &mut State| -> (u16, Value) {
        if let Some(f) = req.path.strip_prefix("/rest/v1/rpc/") {
            match f {
                "till_unregister" => st.unregister(&user, &bearer, &body),
                f => st.answer(&user, f, &body),
            }
        } else if req.method == "POST" && req.path == "/rest/v1/clients" {
            st.answer(&user, "clients", &body)
        } else if req.method == "POST" && req.path == KEY_FN {
            st.till_key(&user, &body)
        } else if req.method == "GET" {
            let t = req.path.strip_prefix("/rest/v1/").unwrap_or("");
            st.read(&user, t, &req.query)
        } else {
            (404, json!({"message": "not found"}))
        }
    };
    if req.method == "GET" && req.path == "/rest/v1/sales" && req.query.get("select").is_some_and(|s| s == "gst_mode") {
        st.way_asked += 1;
        if let Some((code, text)) = st.way_answer.clone() {
            drop(st);
            match code {
                0 => {}
                1 => std::thread::sleep(Duration::from_secs(20)),
                _ => {
                    let _ = s.write_all(format!("HTTP/1.1 {code} Status\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}", text.len()).as_bytes());
                    let _ = s.flush();
                }
            }
            return;
        }
    }
    if let Some(mut f) = st.before.take() {
        f(&mut st, &req.path);
        st.before = Some(f);
    }
    let (mut code, mut out) = run(&mut st);
    let func = req.path.strip_prefix("/rest/v1/rpc/").filter(|f| f.starts_with("till_")).or((is_write && req.path == "/rest/v1/clients").then_some("clients"));
    if let (Some(h), Some(f)) = (&mut st.heard, func) {
        h.push((user.clone(), f.into(), body.clone(), (code, out.clone())));
    }
    if fault == Fault::Duplicate {
        // delivered twice (a proxy retried): the second answer is the one that arrives
        st.faults_hit += 1;
        let again = run(&mut st);
        code = again.0;
        out = again.1;
    }
    if !matches!(fault, Fault::None | Fault::Duplicate) {
        st.faults_hit += 1;
        st.faults_after_commit += 1;
    }
    if key_fn {
        // never echo the key, in any answer
        if let Some(k) = body["key"].as_str().filter(|k| !k.is_empty()) {
            if out.to_string().contains(k) {
                st.key_echoed += 1;
                out = json!({"ok": false, "code": "TILL_KEY_SERVER_ERROR"});
                code = 500;
            }
        }
    }
    let slow = st.faults.slow_ms;
    let late = st.late.filter(|(t, _)| req.method == "GET" && req.path.trim_start_matches("/rest/v1/") == *t);
    let total = req.headers.get("prefer").filter(|p| p.contains("count=exact") && code == 200).map(|_| st.last_total);
    if total.is_some_and(|t| t > out.as_array().map_or(0, Vec::len)) {
        code = 206; // as PostgREST: this is a part of it
    }
    drop(st);
    if let Some((_, ms)) = late {
        std::thread::sleep(Duration::from_millis(ms));
    }
    match fault {
        Fault::DropAfter => {}
        Fault::Fail502After => write_resp(&mut s, 502, &json!({"message": "Bad Gateway"}), false),
        Fault::CutAfter => write_page(&mut s, code, &out, true, total),
        Fault::SlowAfter => {
            std::thread::sleep(Duration::from_millis(slow));
            write_page(&mut s, code, &out, false, total)
        }
        _ => write_page(&mut s, code, &out, false, total),
    }
}

impl Mock {
    /// Starts the mock on a free loopback port.
    pub fn start(seed: u64) -> Mock {
        let l = TcpListener::bind("127.0.0.1:0").expect("bind 127.0.0.1");
        l.set_nonblocking(true).expect("nonblocking");
        let url = format!("http://{}", l.local_addr().expect("addr"));
        let mut st = State { access_ttl: Duration::from_secs(3600), reuse_window: Duration::from_secs(10), tax_mode: "EXCLUSIVE".into(), offline_days: 30, rng: seed | 1, ..Default::default() };
        st.users.push((EMAIL.into(), PASSWORD.into(), "aaaaaaaa-0000-4000-8000-000000000001".into(), TENANT.into()));
        st.users.push((OTHER_EMAIL.into(), PASSWORD.into(), "aaaaaaaa-0000-4000-8000-000000000002".into(), OTHER_TENANT.into()));
        st.upsert("inventory_locations", json!({"id": "loc-1", "tenant_id": TENANT, "type": "WAREHOUSE", "created_at": "2026-01-01T00:00:00+00:00"}));
        st.upsert("business_profile", json!({"id": TENANT, "tenant_id": TENANT, "name": "Mock Kirana", "tax_mode": "EXCLUSIVE"}));
        let state = Arc::new(Mutex::new(st));
        let stop = Arc::new(AtomicBool::new(false));
        let (s2, stop2) = (state.clone(), stop.clone());
        let join = std::thread::spawn(move || {
            while !stop2.load(Ordering::SeqCst) {
                match l.accept() {
                    Ok((sock, _)) => {
                        let _ = sock.set_nonblocking(false);
                        let s3 = s2.clone();
                        std::thread::spawn(move || handle(&s3, sock));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => std::thread::sleep(Duration::from_millis(2)),
                    Err(_) => std::thread::sleep(Duration::from_millis(10)),
                }
            }
        });
        Mock { url, state, stop, join: Some(join) }
    }

    pub fn with<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        f(&mut self.state.lock().unwrap_or_else(|p| p.into_inner()))
    }

    /// `n` rows in every table of the shop's copy that `seed_catalogue` does not fill.
    pub fn seed_shop(&self, n: usize) {
        self.with(|s| {
            for t in crate::shop::TABLES.iter().filter(|t| !["products", "inventory_balances", "business_profile", "sales"].contains(&t.name)) {
                for i in 0..n {
                    let mut r = json!({"id": format!("{}-{i:04}", t.name), "tenant_id": TENANT});
                    if let Some(d) = t.day {
                        r[d] = json!("2026-11-02");
                    }
                    s.upsert(t.name, r);
                }
            }
            for i in 0..n {
                s.put_bill(&format!("S{i:04}"), 1 + i % 4, 1);
            }
        });
    }

    /// People of the shop: id, name, role.
    pub fn seed_people(&self, people: &[(&str, &str, &str)]) {
        self.with(|s| {
            for (id, name, role) in people {
                s.upsert("users", json!({"id": id, "tenant_id": TENANT, "name": name, "roles": [role], "status": "ACTIVE", "permissions": null, "deleted_at": null}));
            }
        });
    }

    /// A small catalogue: whole packets and one loose item, 0/5/12/18% GST.
    pub fn seed_catalogue(&self, n: usize) {
        self.with(|s| {
            let rates = ["0", "5", "12", "18"];
            for i in 0..n {
                let (unit, price) = if i % 7 == 3 { ("kg", format!("{}.{:02}", 40 + i % 60, (i * 37) % 100)) } else { ("pcs", format!("{}.{:02}", 10 + i % 90, (i * 13) % 100)) };
                s.add_product(&format!("PRD-{i:05}"), &format!("Item {i}"), &price, rates[i % 4], Some(&format!("890{i:010}")), unit, "100");
            }
        });
    }
}

// ---------------------------------------------------------------------------- checks

#[derive(Debug, Default)]
pub struct Verdict {
    pub problems: Vec<String>,
    pub sent: usize,
    pub refused: usize,
    pub held: usize,
}

/// Compares the till's file with what the mock recorded. Called when the till says
/// nothing is owed any more.
pub fn verify(mock: &Mock, c: &rusqlite::Connection) -> Verdict {
    let mut v = Verdict::default();
    let st = mock.state.lock().unwrap_or_else(|p| p.into_inner());
    let mut rows: Vec<(i64, String, String, String, String, Option<String>)> = Vec::new();
    {
        let mut q = c.prepare("SELECT seq, op_id, kind, ref_id, state, code FROM outbox ORDER BY seq").expect("outbox");
        let it = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?))).expect("rows");
        for r in it {
            rows.push(r.expect("row"));
        }
    }
    let key = |kind: &str, op: &str, rf: &str| -> String {
        match kind {
            "void" | "shift_open" | "shift_close" => rf.to_string(),
            _ => op.to_string(),
        }
    };
    let mut seq_of: HashMap<(String, String), i64> = HashMap::new();
    for (seq, op, kind, rf, state, code) in &rows {
        let k = key(kind, op, rf);
        seq_of.insert((kind.clone(), k.clone()), *seq);
        let on_server = match kind.as_str() {
            "sale" => st.sales.contains_key(&k),
            "void" => st.sales.get(&k).map(|s| s.voided).unwrap_or(false),
            "return" => st.returns.contains_key(&k),
            "shift_open" => st.shifts.contains_key(&k),
            "shift_close" => st.shifts.get(&k).map(|s| s.1.is_some()).unwrap_or(false),
            "customer" => st.clients.contains_key(&k),
            _ => false,
        };
        match state.as_str() {
            "sent" => {
                v.sent += 1;
                if !on_server {
                    v.problems.push(format!("{kind} {k} is marked sent but the server does not have it"));
                }
            }
            "refused" => {
                v.refused += 1;
                if on_server {
                    v.problems.push(format!("{kind} {k} is marked refused but the server has it"));
                }
                if code.as_deref().unwrap_or("").is_empty() {
                    v.problems.push(format!("{kind} {k} is refused without a code"));
                }
                if !st.refusals.iter().any(|r| r.1 == k) {
                    v.problems.push(format!("{kind} {k} is refused on the till but the server never refused it"));
                }
            }
            "waiting" | "unconfirmed" => v.held += 1,
            other => v.problems.push(format!("{kind} {k} is in state {other}")),
        }
    }
    // Everything the server did came from this till, once, under the same bill number.
    let local_bills: HashMap<String, String> = {
        let mut q = c.prepare("SELECT id, number FROM bills").expect("bills");
        q.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).expect("rows").map(|r| r.expect("row")).collect()
    };
    for (id, s) in &st.sales {
        match local_bills.get(id) {
            None => v.problems.push(format!("the server has a sale {id} this till never made")),
            Some(n) if *n != s.bill_no => v.problems.push(format!("sale {id}: till number {n}, server number {}", s.bill_no)),
            _ => {}
        }
    }
    let mut seen = HashSet::new();
    for e in &st.log {
        if !seen.insert(e.clone()) {
            v.problems.push(format!("the server did {} {} twice", e.0, e.1));
        }
    }
    // Strict FIFO: first applications in waiting-list order (a refused row sent again
    // later by the owner is the only exception).
    let mut last = 0i64;
    for (kind, id) in &st.log {
        let Some(&seq) = seq_of.get(&(kind.clone(), id.clone())) else { continue };
        // what this row waited behind: its own refusal, its bill's, its customer's
        let mut roots = vec![id.clone()];
        if let Some(sale) = st.returns.get(id) {
            roots.push(sale.clone());
        }
        if let Some(cu) = st.sales.get(id).and_then(|s| s.body["customer_id"].as_str().map(str::to_string)) {
            roots.push(cu);
        }
        if st.refusals.iter().any(|r| roots.contains(&r.1)) {
            continue;
        }
        if seq < last {
            v.problems.push(format!("{kind} {id} (#{seq}) reached the server after #{last}"));
        }
        last = last.max(seq);
    }
    for x in &st.violations {
        v.problems.push(format!("contract order: {x}"));
    }
    v
}
