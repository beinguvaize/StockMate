//! Pulling the shop's data: products, prices, customers, stock (contract s11).
//!
//! 1. `phone_sync_probe(p_tenant_id, p_since)` asks, per table, "how many rows changed
//!    after my watermark, and what is the newest updated_at", plus ids deleted since
//!    (inventory_balances), the server clock (`now`) and the last shop restore.
//! 2. Each table with changes is read with
//!    `GET /rest/v1/<t>?tenant_id=eq.<t>&updated_at=gt.<since>&order=updated_at.asc,id.asc&limit=N`,
//!    paged by a keyset cursor (updated_at, id), so equal timestamps are never skipped.
//! 3. Tables the probe does not list (price_lists, party_price_lists, item_units,
//!    product_categories) are read the same way, without a probe; the till keeps their
//!    rows as they came (`server_rows`) for later use.
//!
//! Each page is applied in ONE local transaction together with its cursor, so a kill
//! loses at most the page in flight and the next round resumes after the last page
//! saved. Watermarks are SERVER times (`now` minus an overlap), never this PC's clock;
//! re-reading the overlap is harmless (rows are upserted).
//!
//! A bill line's stored price is never touched: the pull writes `products`, never
//! `bill_lines` / `held_lines`.
//!
//! Prices: the till stores each product's price as it is billed in the shop's tax mode.
//! A product whose `price_inclusive` flag differs from the shop's mode is converted
//! (× or ÷ (1 + GST)), rounded half away from zero to the paisa.

use crate::api::{reason, Api, Reply};
use crate::store::{SqlStore, TillStore, CUSTOMERS_READ};
use crate::units::loose;
use crate::wire::{iso, js, parse_ts, scaled};
use crate::bill::TaxMode;
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::Value;

/// Setting: when the shop's settings were last changed, as far as this PC has read them.
pub const SHOP_ROW_AT: &str = "shop_row_at";
/// Tables read through the probe, in apply order.
pub const PROBED: &[&str] = &["business_profile", "inventory_locations", "products", "clients", "inventory_balances"];
/// Tables read without a probe (contract s11 step 3).
pub const UNPROBED: &[&str] = &["price_lists", "party_price_lists", "item_units", "product_categories"];
pub const EPOCH: &str = "1970-01-01T00:00:00+00:00";
/// Re-read this much before the server's `now`, so a row whose transaction began
/// before the watermark but committed after it is still seen.
pub const OVERLAP_SECS: i64 = 120;

#[derive(Debug, Clone, PartialEq)]
pub enum PullError {
    /// The access token was not accepted.
    Auth(String),
    /// No answer, or a server error: try again next round.
    Transport(String),
    /// This PC's disk is full: nothing was written.
    DiskFull,
    /// Anything else, with the reason.
    Other(String),
}

impl std::fmt::Display for PullError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PullError::Auth(m) | PullError::Transport(m) | PullError::Other(m) => write!(f, "{m}"),
            PullError::DiskFull => write!(f, "the disk of this PC is full"),
        }
    }
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct PullReport {
    /// (table, rows applied)
    pub rows: Vec<(String, usize)>,
    /// Tables that could not be read this round, with the server's reason.
    /// As `faults::part` says it, for the log.
    pub skipped: Vec<String>,
    pub server_now: Option<i64>,
}

pub(crate) fn answer(reply: Reply) -> Result<Value, PullError> {
    match reply {
        // 206: PostgREST's word for a page of a counted list
        Reply::Http(200 | 206, b) => serde_json::from_str(&b).map_err(|e| PullError::Transport(format!("unreadable answer: {e}"))),
        Reply::Http(401, b) => Err(PullError::Auth(format!("HTTP 401: {}", reason(&b)))),
        Reply::Http(s, b) if s == 408 || s == 429 || s >= 500 => Err(PullError::Transport(format!("HTTP {s}: {}", reason(&b)))),
        Reply::Http(s, b) => {
            let v: Value = serde_json::from_str(&b).unwrap_or(Value::Null);
            if v["code"].as_str() == Some("PGRST301") {
                return Err(PullError::Auth(format!("HTTP {s}: {}", reason(&b))));
            }
            Err(PullError::Other(format!("HTTP {s}: {}", reason(&b))))
        }
        Reply::NoConnect(w) | Reply::Lost(w) => Err(PullError::Transport(w)),
    }
}

/// Percent-encodes a query value (PostgREST filters: `+` in a time must not become a space).
pub fn enc(s: &str) -> String {
    let mut o = String::with_capacity(s.len() * 3);
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
            o.push(b as char);
        } else {
            o.push_str(&format!("%{b:02X}"));
        }
    }
    o
}

struct Mark {
    since: String,
    cur: Option<(String, String)>,
}

fn mark(store: &SqlStore, tbl: &str) -> Mark {
    store
        .conn()
        .query_row("SELECT since, cur_upd, cur_id FROM sync_marks WHERE tbl = ?1", [tbl], |r| {
            let (s, u, i): (String, Option<String>, Option<String>) = (r.get(0)?, r.get(1)?, r.get(2)?);
            Ok(Mark { since: s, cur: u.zip(i) })
        })
        .optional()
        .ok()
        .flatten()
        .unwrap_or(Mark { since: EPOCH.into(), cur: None })
}

fn mode_of(store: &SqlStore) -> TaxMode {
    store.tax_mode()
}

/// Price in paise as billed in the shop's mode.
fn billed_price(price: i64, bp: i64, price_inclusive: bool, mode: TaxMode) -> i64 {
    let r = |n: i128, d: i128| crate::money::round_div(n, d);
    match (mode, price_inclusive) {
        (TaxMode::Inclusive, false) if bp > 0 => r(price as i128 * (10_000 + bp as i128), 10_000),
        (TaxMode::Exclusive, true) if bp > 0 => r(price as i128 * 10_000, 10_000 + bp as i128),
        _ => price,
    }
}

/// Every product's rate for another GST way, from the price as the shop typed it. In the transaction
/// that changes the way, so that no rate of the one way is ever read beside the other.
pub(crate) fn price_all(tx: &Transaction, mode: TaxMode) -> rusqlite::Result<()> {
    let mut read = tx.prepare("SELECT id, price, tax_bp, price_inclusive, rate FROM products WHERE price IS NOT NULL")?;
    let mut write = tx.prepare("UPDATE products SET rate = ?2 WHERE id = ?1")?;
    let rows: Vec<(i64, i64, i64)> = read
        .query_map([], |r| Ok((r.get(0)?, billed_price(r.get(1)?, r.get(2)?, r.get(3)?, mode), r.get(4)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (id, rate, _) in rows.iter().filter(|(_, new, old)| new != old) {
        write.execute(params![id, rate])?;
    }
    Ok(())
}

fn apply_row(tx: &Transaction, tbl: &str, v: &Value, mode: TaxMode) -> rusqlite::Result<()> {
    let s = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let deleted = !v.get("deleted_at").map(Value::is_null).unwrap_or(true);
    match tbl {
        "products" => {
            let bp = v.get("taxRate").and_then(|x| scaled(x, 2)).unwrap_or(0).clamp(0, 10_000);
            let price = v.get("sellingPrice").and_then(|x| scaled(x, 2)).unwrap_or(0);
            let incl = v.get("price_inclusive").and_then(Value::as_bool).unwrap_or(false);
            let rate = billed_price(price, bp, incl, mode);
            let cost = v.get("costPrice").and_then(|x| scaled(x, 2)).unwrap_or(0);
            let barcode = s("barcode");
            tx.execute(
                "INSERT INTO products (server_id, name, code, barcode, rate, tax_bp, stock_milli, cost, loose, hsn, deleted, price, price_inclusive, unit)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
                 ON CONFLICT (server_id) WHERE server_id IS NOT NULL DO UPDATE SET
                   name = excluded.name, code = excluded.code, barcode = excluded.barcode, rate = excluded.rate,
                   tax_bp = excluded.tax_bp, cost = excluded.cost, loose = excluded.loose, hsn = excluded.hsn, deleted = excluded.deleted,
                   price = excluded.price, price_inclusive = excluded.price_inclusive, unit = excluded.unit",
                params![s("id"), s("name"), s("sku"), if barcode.is_empty() { None } else { Some(barcode) }, rate, bp, cost, loose(&s("unit")), s("hsn_code"), deleted, price, incl, s("unit").trim()],
            )?;
        }
        "clients" => {
            let digits: String = s("phone").chars().filter(char::is_ascii_digit).collect();
            let last4 = digits[digits.len().saturating_sub(4)..].to_string();
            let owes = v.get("outstanding_balance").and_then(|x| scaled(x, 2)).or_else(|| v.get("balance").and_then(|x| scaled(x, 2))).unwrap_or(0);
            tx.execute(
                "INSERT INTO customers (uid, name, phone_last4, gstin, owes, deleted, from_server) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1)
                 ON CONFLICT (uid) DO UPDATE SET name = excluded.name, phone_last4 = excluded.phone_last4, gstin = excluded.gstin,
                   owes = excluded.owes, deleted = excluded.deleted, from_server = 1",
                params![s("id"), s("name"), last4, s("gstin").to_uppercase(), owes, deleted],
            )?;
        }
        "inventory_locations" => {
            tx.execute(
                "INSERT OR REPLACE INTO stock_locations (id, type, created_at, deleted) VALUES (?1, ?2, ?3, ?4)",
                params![s("id"), s("type"), s("created_at"), deleted],
            )?;
        }
        "inventory_balances" => {
            let q = v.get("quantity").and_then(|x| scaled(x, 3)).unwrap_or(0);
            if deleted {
                tx.execute("DELETE FROM stock_balances WHERE id = ?1", [s("id")])?;
            } else {
                tx.execute(
                    "INSERT OR REPLACE INTO stock_balances (id, product_sid, location_id, qty_milli) VALUES (?1, ?2, ?3, ?4)",
                    params![s("id"), s("product_id"), v.get("location_id").and_then(Value::as_str), q],
                )?;
            }
        }
        "business_profile" => {
            let name = s("name");
            if !name.is_empty() {
                tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES ('shop_name', ?1)", [name])?;
            }
            // what the slip prints of the shop, and how
            for (key, val) in std::iter::once((SHOP_ROW_AT, s("updated_at"))).chain(bookledger_store::slip_shop::rows(v)) {
                tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![key, val])?;
            }
        }
        _ => {
            tx.execute(
                "INSERT OR REPLACE INTO server_rows (tbl, id, updated_at, deleted, row) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![tbl, s("id"), s("updated_at"), deleted, v.to_string()],
            )?;
        }
    }
    Ok(())
}

/// `+`: see `outbox::RECHECKS`.
pub(crate) const STOCK: &str = "WITH pend(pid, q) AS (
            SELECT l.product_id, l.qty_milli FROM bill_lines l JOIN bills b ON b.id = l.bill_id
              JOIN outbox o ON o.op_id = b.id AND o.kind = 'sale'
             WHERE b.status = 'saved' AND o.state <> 'sent'
            UNION ALL
            SELECT l.product_id, -l.qty_milli FROM bill_lines l JOIN bills b ON b.id = l.bill_id
              JOIN outbox o ON o.op_id = b.id AND o.kind = 'sale'
              JOIN outbox v ON v.ref_id = b.id AND v.kind = 'void'
             WHERE b.status = 'void' AND +o.state = 'sent' AND v.state <> 'sent'
            UNION ALL
            SELECT bl.product_id, -rl.qty_milli FROM return_lines rl JOIN returns r ON r.id = rl.return_id
              JOIN bill_lines bl ON bl.bill_id = r.bill_id AND bl.line_no = rl.line_no
              JOIN outbox o ON o.op_id = r.id AND o.kind = 'return'
             WHERE o.state <> 'sent'),
         srv(sid, q) AS (
            SELECT product_sid, SUM(qty_milli) FROM stock_balances WHERE (?1 IS NULL OR location_id = ?1) GROUP BY product_sid)
         UPDATE products SET
           server_stock_milli = COALESCE((SELECT q FROM srv WHERE srv.sid = products.server_id), 0),
           stock_milli = COALESCE((SELECT q FROM srv WHERE srv.sid = products.server_id), 0)
                       - COALESCE((SELECT SUM(q) FROM pend WHERE pend.pid = products.id), 0)
         WHERE server_id IS NOT NULL";

/// Recomputes the till's stock figures: the server's balance at the till's location
/// minus what this till sold that the server has not booked yet (plus unsent returns,
/// and voids of sent bills that are not sent yet).
pub fn recompute_stock(store: &SqlStore) -> rusqlite::Result<usize> {
    let loc: Option<String> = store
        .conn()
        .query_row("SELECT id FROM stock_locations WHERE type = 'WAREHOUSE' AND deleted = 0 ORDER BY created_at ASC, id LIMIT 1", [], |r| r.get(0))
        .optional()?;
    store.conn().execute(
        STOCK,
        params![loc],
    )
}

/// One page and where to go on from, in one transaction.
fn save_page(store: &mut SqlStore, tbl: &str, rows: &[Value], (since, cur): (&str, Option<(String, String)>)) -> rusqlite::Result<()> {
    let mode = mode_of(store);
    // Immediate: it waits for its turn. One that begins as a reader is refused at once when
    // it goes on to write while a bill is being saved.
    let tx = store.conn_mut().transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    for r in rows {
        apply_row(&tx, tbl, r, mode)?;
    }
    let (u, i) = cur.unzip();
    tx.execute("INSERT OR REPLACE INTO sync_marks (tbl, since, cur_upd, cur_id) VALUES (?1, ?2, ?3, ?4)", params![tbl, since, u, i])?;
    tx.commit()
}

/// Reads one table from `since` (or its saved cursor) to the end, a page at a time.
/// `at_least`: so many rows changed since `since`. With fewer, some did not come (this login may not see them,
/// or not now): the next round asks for them again.
async fn read_table(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, tbl: &str, page: usize, next_since: &str, at_least: usize) -> Result<usize, PullError> {
    let m = mark(store, tbl);
    let keyset = tbl != "business_profile"; // one row per shop, keyed by tenant_id
    let mut cur = m.cur;
    let mut total = 0usize;
    loop {
        let filter = match (&cur, keyset) {
            (Some((u, i)), true) => format!("or={}", enc(&format!("(updated_at.gt.\"{u}\",and(updated_at.eq.\"{u}\",id.gt.\"{i}\"))"))),
            _ => format!("updated_at=gt.{}", enc(&m.since)),
        };
        let order = if keyset { "updated_at.asc,id.asc" } else { "updated_at.asc" };
        let q = format!("{tbl}?select=*&tenant_id=eq.{}&{filter}&order={order}&limit={page}", enc(tenant));
        let rows = answer(api.get(token, &q).await)?;
        let rows = rows.as_array().ok_or_else(|| PullError::Other(format!("{tbl}: the answer is not a list")))?;
        let last = rows.last().map(|r| (r["updated_at"].as_str().unwrap_or("").to_string(), r["id"].as_str().unwrap_or("").to_string()));
        let done = rows.len() < page || !keyset;
        // Finished: the next round starts from the server's now (minus the overlap).
        let next = if done { (if total + rows.len() < at_least { &m.since } else { next_since }, None) } else { (m.since.as_str(), Some(last.clone().unwrap_or_default())) };
        save_page(store, tbl, rows, next).map_err(|e| PullError::Other(format!("{tbl}: {e}")))?;
        total += rows.len();
        if done {
            return Ok(total);
        }
        cur = last;
    }
}

/// One pull round. `page` = rows per request (1000 in the till).
pub async fn pull(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, page: usize) -> Result<PullReport, PullError> {
    let answers = crate::outbox::answers(store.conn()).map_err(|e| PullError::Other(e.to_string()))?;
    let mut since = serde_json::Map::new();
    for t in PROBED {
        since.insert((*t).to_string(), Value::String(mark(store, t).since));
    }
    let body = format!("{{\"p_tenant_id\":{},\"p_since\":{}}}", js(tenant), Value::Object(since));
    let probe = answer(api.rpc(token, "phone_sync_probe", &body).await)?;
    let now = probe.get("now").and_then(Value::as_str).and_then(parse_ts).ok_or_else(|| PullError::Other("the probe gave no server time".into()))?;
    // A shop restore: everything is read again.
    let restored = probe.get("restored_at").and_then(Value::as_str).unwrap_or("").to_string();
    if !restored.is_empty() && store.setting("restored_at").as_deref() != Some(restored.as_str()) {
        if store.setting("restored_at").is_some() {
            store.conn().execute("DELETE FROM sync_marks", []).map_err(|e| PullError::Other(e.to_string()))?;
        }
        store.set_setting("restored_at", &restored).map_err(|e| PullError::Other(e.to_string()))?;
    }
    // The probe's per-table answers are under "t" (v2); older probes answered at the top.
    let t = probe.get("t").cloned().unwrap_or_else(|| probe.clone());
    let next_since = iso(now - OVERLAP_SECS, 0);
    let mut rep = PullReport { server_now: Some(now), ..Default::default() };
    let mut stock_changed = false;
    // All of a table is here, or the server has said that nothing in it changed.
    let read = |store: &mut SqlStore, tbl: &str| match tbl {
        "clients" => store.set_setting(CUSTOMERS_READ, &answers.to_string()).map_err(|e| PullError::Other(e.to_string())),
        _ => Ok(()),
    };
    for tbl in PROBED {
        let ans = &t[*tbl];
        // hard-deleted ids (inventory_balances)
        if let Some(d) = ans.get("d").and_then(Value::as_array) {
            for x in d {
                if let Some(id) = x.get(0).and_then(Value::as_str) {
                    store.conn().execute("DELETE FROM stock_balances WHERE id = ?1", [id]).map_err(|e| PullError::Other(e.to_string()))?;
                    stock_changed = true;
                }
            }
        }
        let changes = ans.get("c").and_then(|c| scaled(c, 0)).unwrap_or(0);
        let changed = changes > 0;
        let resuming = mark(store, tbl).cur.is_some();
        if !changed && !resuming {
            // Nothing new: move the watermark forward.
            let m = mark(store, tbl);
            if m.since.as_str() < next_since.as_str() || m.since == EPOCH {
                store.conn().execute("INSERT OR REPLACE INTO sync_marks (tbl, since, cur_upd, cur_id) VALUES (?1, ?2, NULL, NULL)", params![tbl, next_since]).ok();
            }
            read(store, tbl)?;
            continue;
        }
        // Some customer changed: what they owe is not known until every one that changed has come.
        let at_least = if *tbl == "clients" && !resuming { usize::try_from(changes).unwrap_or(0) } else { 0 };
        if *tbl == "clients" {
            store.set_setting(CUSTOMERS_READ, "").map_err(|e| PullError::Other(e.to_string()))?;
        }
        let n = read_table(api, token, store, tenant, tbl, page, &next_since, at_least).await?;
        if n >= at_least {
            read(store, tbl)?;
        }
        if matches!(*tbl, "products" | "inventory_balances" | "inventory_locations") {
            stock_changed = true;
        }
        rep.rows.push((tbl.to_string(), n));
    }
    for tbl in UNPROBED {
        match read_table(api, token, store, tenant, tbl, page, &next_since, 0).await {
            Ok(n) => rep.rows.push((tbl.to_string(), n)),
            Err(PullError::Auth(m)) => return Err(PullError::Auth(m)),
            Err(PullError::Transport(m)) => return Err(PullError::Transport(m)),
            Err(PullError::DiskFull) => return Err(PullError::DiskFull),
            // A table this server does not have (or cannot be read by updated_at): skip it.
            Err(PullError::Other(m)) => rep.skipped.push(crate::faults::part(tbl, &m)),
        }
    }
    if stock_changed {
        recompute_stock(store).map_err(|e| PullError::Other(e.to_string()))?;
    }
    store.fold_in_when_long();
    Ok(rep)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::{Method, Shift};
    use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
    use std::time::{Duration, Instant};

    /// The guarantee of `turn` (store): however fast the server link writes, a bill waits for
    /// the one write that is running, and is never refused. The link's own functions, without
    /// the network in between. `TILL_RACE_SECS=60` for a long run.
    #[test]
    fn bills_are_never_refused_while_the_server_link_writes_at_full_speed() {
        let _alone = crate::alone();
        let secs = std::env::var("TILL_RACE_SECS").ok().and_then(|n| n.parse().ok()).unwrap_or(6u64);
        let dir = std::env::temp_dir().join(format!("till-pull-race-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let src = crate::synccheck::key_source(&dir);
        let mut s = crate::secure::open_till_store(&dir, &src, 0).unwrap();
        let mut link = crate::secure::open_till_store(&dir, &src, 0).unwrap();
        link.let_bills_go_first().unwrap();
        let at = crate::clock::Stamp::civil(2026, 12, 1, 12, 0, 330);
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at, opening_cash: 0, count_skipped: false }).unwrap();
        let p = s.search_products("sugar 1", 1).0.remove(0);
        let rows: Vec<Value> = (0..3_000)
            .map(|i| serde_json::json!({"id": format!("p{i}"), "name": format!("Item {i}"), "sku": format!("S{i}"), "unit": "pcs", "sellingPrice": 10, "costPrice": 5, "taxRate": 5, "updated_at": "2026-12-01T00:00:00Z"}))
            .collect();
        let stop = AtomicBool::new(false);
        let short = std::sync::atomic::AtomicU64::new(0);
        let (mut times, mut refused, mut writes, mut longest) = (vec![], vec![], 0u64, Duration::ZERO);
        std::thread::scope(|t| {
            let w = t.spawn(|| {
                let (mut n, mut longest) = (0u64, Duration::ZERO);
                while !stop.load(Relaxed) {
                    for page in rows.chunks(1000) {
                        let t = Instant::now();
                        save_page(&mut link, "products", page, (EPOCH, None)).unwrap();
                        longest = longest.max(t.elapsed());
                    }
                    let t = Instant::now();
                    recompute_stock(&link).unwrap();
                    longest = longest.max(t.elapsed());
                    // and many short ones, as when bills are sent
                    for _ in 0..200 {
                        link.set_setting("last_sync_unix", &n.to_string()).unwrap();
                        n += 1;
                    }
                    short.store(n, Relaxed);
                    link.fold_in_when_long();
                }
                (n, longest)
            });
            // on a slow PC one round of the link can take all of the time: then longer, until
            // there was something to wait for, but not for ever
            let began = Instant::now();
            while began.elapsed().as_secs() < secs || ((short.load(Relaxed) <= 200 || times.len() <= 20) && began.elapsed().as_secs() < 60) {
                let line = crate::bill::Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: crate::bill::MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
                let b = crate::bill::Bill { lines: vec![line], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
                let total = b.totals().total;
                let t = Instant::now();
                if let Err(e) = s.save_bill(at, b, vec![(Method::Cash, total)], 0) {
                    refused.push(format!("{e:?}"));
                }
                times.push(t.elapsed());
                std::thread::sleep(Duration::from_millis(times.len() as u64 % 7));
            }
            stop.store(true, Relaxed);
            (writes, longest) = w.join().unwrap();
        });
        times.sort();
        let wal = std::fs::metadata(dir.join("till.db-wal")).unwrap().len() >> 10;
        println!(
            "{} bills beside {writes} short and many long writes: {} refused, median {:?}, 99% {:?}, longest {:?}; longest write of the link {longest:?}; -wal {wal} KB",
            times.len(), refused.len(), times[times.len() / 2], times[times.len() * 99 / 100], times[times.len() - 1]
        );
        assert_eq!(refused, Vec::<String>::new());
        // on Windows runners the longest was 0.5 s
        assert!(times[times.len() - 1] < Duration::from_secs(3), "a bill took {:?}", times[times.len() - 1]);
        assert!(writes > 200 && times.len() > 20, "{writes} writes, {} bills", times.len());
        // The cashier's search, on the connection that was open all the time, finds what a new
        // one finds.
        let s2 = crate::secure::open_till_store(&dir, &src, 0).unwrap();
        for q in ["sugar 1", "Item", "Item 29", "Item 2999", "S17", "tem 5", "rice", "zzz"] {
            let find = |s: &SqlStore| {
                let (found, all) = s.search_products(q, 5_000);
                (all, found.into_iter().map(|p| format!("{p:?}")).collect::<Vec<_>>())
            };
            let (old, new) = (find(&s), find(&s2));
            assert!(old == new, "{q}: {} and {} found", old.0, new.0);
            assert!((new.0 > 0) == (q != "zzz"), "{q}: {} found", new.0);
        }
        drop((s, s2, link));
        // a new connection: SQLite's check of the search index gives a false alarm in one that
        // read the index before others wrote it
        let s = crate::secure::open_till_store(&dir, &src, 0).unwrap();
        assert_eq!(crate::store::integrity_problems(s.conn()), Vec::<String>::new());
        drop(s);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The unit is kept as the shop typed it, and a product whose unit changes in the shop changes here.
    #[test]
    fn the_unit_of_a_product_comes_with_it() {
        let mut s = crate::store::MemoryStore::sample();
        let row = |id: &str, unit: Value| serde_json::json!({"id": id, "name": id, "sku": id, "unit": unit, "sellingPrice": 10, "costPrice": 5, "taxRate": 5, "updated_at": "2026-12-01T00:00:00Z"});
        let rows = [row("a", "kg".into()), row("b", " LITRE ".into()), row("c", "Ps".into()), row("d", Value::Null)];
        save_page(&mut s, "products", &rows, (EPOCH, None)).unwrap();
        let units = |s: &crate::store::SqlStore| -> Vec<(String, bool)> {
            let mut st = s.conn().prepare("SELECT unit, loose FROM products WHERE server_id IS NOT NULL ORDER BY server_id").unwrap();
            let r = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(Result::unwrap).collect();
            r
        };
        assert_eq!(units(&s), [("kg".into(), true), ("LITRE".into(), true), ("Ps".into(), false), (String::new(), false)]);
        save_page(&mut s, "products", &[row("a", "PCS".into())], (EPOCH, None)).unwrap();
        assert_eq!(units(&s)[0], ("PCS".into(), false));
    }

    #[test]
    fn prices_follow_the_shop_mode() {
        // ₹100 + 18% shown in an inclusive till as ₹118
        assert_eq!(billed_price(10_000, 1800, false, TaxMode::Inclusive), 11_800);
        assert_eq!(billed_price(11_800, 1800, true, TaxMode::Inclusive), 11_800);
        // an inclusive price in an exclusive shop: 65.625 -> 62.50
        assert_eq!(billed_price(6_563, 500, true, TaxMode::Exclusive), 6_250);
        assert_eq!(billed_price(6_250, 500, false, TaxMode::Exclusive), 6_250);
        assert_eq!(billed_price(6_250, 0, false, TaxMode::Inclusive), 6_250);
        assert_eq!(enc("2026-12-12T05:11:00+00:00"), "2026-12-12T05%3A11%3A00%2B00%3A00");
    }
}
