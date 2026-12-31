//! Linking this PC to a shop: what `till_register` and `till_status` (contract s4) give
//! back, applied to the local store.
//!
//! Rules (each one stops with a clear reason rather than guessing):
//! * One shop per data file. If the file is linked to a shop and a different shop signs
//!   in, nothing is linked and nothing is sent: the first shop's bills stay where they are.
//! * The first link replaces the sample catalogue. It is refused while the file holds
//!   bills, returns or shifts made before linking (they name sample products the server
//!   does not have): start the till with a fresh data folder instead.
//! * Bill numbers already issued are never renumbered. The till takes the series the
//!   server hands it (`C1`, `C2`, ...). If the server gives a DIFFERENT series than the
//!   one this file already numbered bills under, linking stops with that message.
//! * The local counter is raised to the server's `series[].highest` for each year (never
//!   lowered), so the next number cannot clash with one the server already has.

use crate::bill::TaxMode;
use crate::store::SqlStore;
use crate::wire::{parse_ts, scaled};
use rusqlite::{params, OptionalExtension};
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Registered {
    pub device_id: String,
    pub prefix: String,
    pub label: String,
    pub tenant_id: String,
    /// (financial year "26-27", highest number the server has from this till)
    pub series: Vec<(String, i64)>,
    pub server_time: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LinkError {
    /// This file belongs to another shop.
    OtherShop,
    /// The server handed a different series than the one bills were numbered under.
    SeriesChanged { old: String, new: String, bills: i64 },
    /// Bills made before linking (sample data) are on this PC.
    UnlinkedBills(i64),
    /// The answer was not the contract's shape.
    BadAnswer(String),
    Db(String),
}

impl std::fmt::Display for LinkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LinkError::OtherShop => write!(f, "this PC's till data belongs to another shop"),
            LinkError::SeriesChanged { old, new, bills } => write!(f, "the server gave series {new}, but {bills} bills on this PC are numbered {old}"),
            LinkError::UnlinkedBills(n) => write!(f, "{n} bills, returns or shifts were made on this PC before it was linked"),
            LinkError::BadAnswer(m) => write!(f, "the server's answer could not be read: {m}"),
            LinkError::Db(m) => write!(f, "{m}"),
        }
    }
}

fn db(e: rusqlite::Error) -> LinkError {
    LinkError::Db(e.to_string())
}

pub fn parse_register(v: &Value) -> Result<Registered, LinkError> {
    let s = |k: &str| v.get(k).and_then(Value::as_str).map(str::to_string);
    let prefix = s("prefix").ok_or_else(|| LinkError::BadAnswer("no prefix".into()))?;
    if prefix.is_empty() || prefix.len() > 6 || !prefix.chars().all(|c| c.is_ascii_alphanumeric()) {
        return Err(LinkError::BadAnswer(format!("prefix {prefix:?}")));
    }
    let mut series = Vec::new();
    if let Some(list) = v.get("series").and_then(Value::as_array) {
        for x in list {
            let fy = x.get("fy").and_then(Value::as_str).unwrap_or("").to_string();
            let hi = x.get("highest").and_then(|h| scaled(h, 0)).unwrap_or(0);
            if !fy.is_empty() {
                series.push((fy, hi));
            }
        }
    }
    Ok(Registered {
        device_id: s("device_id").unwrap_or_default(),
        label: s("label").unwrap_or_default(),
        tenant_id: s("tenant_id").ok_or_else(|| LinkError::BadAnswer("no tenant_id".into()))?,
        server_time: s("server_time").as_deref().and_then(parse_ts),
        prefix,
        series,
    })
}

/// This PC's device id: made once, kept in the file (contract: "the till makes
/// device_id once and keeps it").
pub fn device_id(store: &mut SqlStore) -> Result<String, String> {
    if let Some(d) = store.setting("device_id").filter(|d| !d.is_empty()) {
        return Ok(d);
    }
    let d = uuid::Uuid::new_v4().to_string();
    store.set_setting("device_id", &d).map_err(|e| e.to_string())?;
    Ok(d)
}

pub fn linked_tenant(store: &SqlStore) -> Option<String> {
    store.setting("link_tenant").filter(|t| !t.is_empty())
}

/// Before any request on behalf of a sign-in: may this file be used with `tenant`?
pub fn check_tenant(store: &SqlStore, tenant: &str) -> Result<(), LinkError> {
    match linked_tenant(store) {
        Some(t) if t != tenant => Err(LinkError::OtherShop),
        _ => Ok(()),
    }
}

pub fn apply_register(store: &mut SqlStore, r: &Registered) -> Result<(), LinkError> {
    check_tenant(store, &r.tenant_id)?;
    let first = linked_tenant(store).is_none();
    let c = store.conn();
    let count = |sql: &str| -> Result<i64, LinkError> { c.query_row(sql, [], |x| x.get(0)).map_err(db) };
    let bills = count("SELECT COUNT(*) FROM bills")?;
    if first {
        let made = bills + count("SELECT COUNT(*) FROM returns")? + count("SELECT COUNT(*) FROM shifts")? + count("SELECT COUNT(*) FROM outbox")?;
        if made > 0 {
            return Err(LinkError::UnlinkedBills(made));
        }
    } else {
        let old = store.setting("till_prefix").unwrap_or_default();
        if !old.is_empty() && old != r.prefix {
            let numbered = count(&format!("SELECT COUNT(*) FROM bills WHERE series = '{}'", old.replace('\'', "")))?;
            if numbered > 0 {
                return Err(LinkError::SeriesChanged { old, new: r.prefix.clone(), bills: numbered });
            }
        }
    }
    let tx = store.conn_mut().transaction_with_behavior(rusqlite::TransactionBehavior::Immediate).map_err(db)?;
    if first {
        // The sample catalogue goes; the shop's own comes with the first pull.
        tx.execute("DELETE FROM products WHERE server_id IS NULL", []).map_err(db)?;
        tx.execute("DELETE FROM customers WHERE from_server = 0", []).map_err(db)?;
        tx.execute("DELETE FROM held", []).map_err(db)?;
        tx.execute("DELETE FROM settings WHERE key = 'last_close_cash'", []).map_err(db)?;
        tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES ('seeded', 'server')", []).map_err(db)?;
        tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES ('shop_name', '')", []).map_err(db)?;
    }
    for (k, v) in [("link_tenant", r.tenant_id.as_str()), ("till_prefix", r.prefix.as_str()), ("till_label", r.label.as_str())] {
        tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![k, v]).map_err(db)?;
    }
    for (fy, hi) in &r.series {
        // Raise, never lower; never renumber a bill.
        tx.execute(
            "INSERT INTO series (series, fy, last_n) VALUES (?1, ?2, ?3) ON CONFLICT (series, fy) DO UPDATE SET last_n = MAX(last_n, excluded.last_n)",
            params![r.prefix, fy, hi],
        )
        .map_err(db)?;
    }
    tx.commit().map_err(db)?;
    Ok(())
}

/// What `till_status` says that the till keeps.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Status {
    pub tenant_id: String,
    pub plan: String,
    pub offline_days: i64,
    pub banner_after_hours: i64,
    pub clock_back_limit_hours: i64,
    pub clock_warn_minutes: i64,
    pub tax_mode: String,
    pub server_time: Option<i64>,
    pub refused_open: i64,
    pub user_name: String,
}

pub fn parse_status(v: &Value) -> Result<Status, LinkError> {
    let i = |p: &str, d: i64| v.pointer(p).and_then(|x| scaled(x, 0)).unwrap_or(d);
    let st = |p: &str| v.pointer(p).and_then(Value::as_str).unwrap_or("").to_string();
    let tenant = st("/tenant_id");
    if tenant.is_empty() {
        return Err(LinkError::BadAnswer("till_status has no tenant_id".into()));
    }
    Ok(Status {
        tenant_id: tenant,
        plan: st("/plan"),
        offline_days: i("/offline_days", 7).clamp(1, 365),
        banner_after_hours: i("/offline_banner_after_hours", 24),
        clock_back_limit_hours: i("/clock_back_limit_hours", 6),
        clock_warn_minutes: i("/clock_warn_minutes", 10),
        tax_mode: st("/shop/tax_mode"),
        server_time: v.pointer("/server_time").and_then(Value::as_str).and_then(parse_ts),
        refused_open: i("/device/refused_open", 0),
        user_name: st("/user/name"),
    })
}

/// Ok(false): the shop has another GST way, and it waits: a file from before data version 10 has not
/// read all prices again yet. Ask once more after the next read.
pub fn apply_status(store: &mut SqlStore, s: &Status, now_unix: i64) -> Result<bool, LinkError> {
    check_tenant(store, &s.tenant_id)?;
    let mode = if s.tax_mode.is_empty() { "INCLUSIVE".to_string() } else { s.tax_mode.to_ascii_uppercase() };
    let mut kv: Vec<(&str, String)> = vec![
        ("plan", s.plan.clone()),
        ("plan_offline_days", s.offline_days.to_string()),
        ("offline_banner_after_hours", s.banner_after_hours.to_string()),
        ("clock_back_limit_hours", s.clock_back_limit_hours.to_string()),
        ("clock_warn_minutes", s.clock_warn_minutes.to_string()),
        ("refused_open_server", s.refused_open.to_string()),
    ];
    let tx = store.conn_mut().transaction_with_behavior(rusqlite::TransactionBehavior::Immediate).map_err(db)?;
    if let Some(t) = s.server_time {
        bookledger_store::store::note_contact(&tx, t, now_unix).map_err(db)?;
    }
    // The rates are kept as they are billed (pull.rs `billed_price`), so in another GST way every one
    // of them is another: the way and all rates change together, or not yet.
    let old: Option<String> = tx.query_row("SELECT value FROM settings WHERE key = 'tax_mode'", [], |r| r.get(0)).optional().map_err(db)?;
    let other = TaxMode::parse(&mode) != old.map(|m| TaxMode::parse(&m)).unwrap_or_default();
    let unread: bool = tx
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM products WHERE server_id IS NOT NULL AND deleted = 0 AND price IS NULL)
                AND NOT EXISTS (SELECT 1 FROM sync_marks WHERE tbl = 'products' AND cur_id IS NULL)",
            [],
            |r| r.get(0),
        )
        .map_err(db)?;
    let now = !(other && unread);
    kv.push((bookledger_store::store::GST_WAITS, i32::from(!now).to_string()));
    if now {
        if other {
            crate::pull::price_all(&tx, TaxMode::parse(&mode)).map_err(db)?;
        }
        tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES ('tax_mode', ?1)", [&mode]).map_err(db)?;
    }
    for (k, v) in kv {
        tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![k, v]).map_err(db)?;
    }
    tx.commit().map_err(db)?;
    Ok(now)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bill::{Bill, Line, TaxMode, MILLI};
    use crate::clock::Stamp;
    use crate::store::{MemoryStore, Method, Shift, TillStore};
    use serde_json::json;

    fn reg(prefix: &str, tenant: &str, highest: i64) -> Registered {
        parse_register(&json!({"device_id":"d","kind":"DESKTOP","prefix":prefix,"label":"Till 1","series":[{"fy":"26-27","highest":highest}],"tenant_id":tenant,"key_versions":1,"server_time":"2026-12-12T05:11:00Z"})).unwrap()
    }

    fn fresh() -> SqlStore {
        let mut s = MemoryStore::sample();
        s.conn().execute("DELETE FROM settings WHERE key = 'last_close_cash'", []).unwrap();
        s.set_setting("x", "y").unwrap();
        s
    }

    #[test]
    fn another_gst_way_and_all_its_rates_come_together() {
        let mut s = fresh();
        apply_register(&mut s, &reg("C3", "t1", 0)).unwrap();
        let status = |mode: &str| parse_status(&json!({"tenant_id":"t1","shop":{"tax_mode":mode}})).unwrap();
        assert_eq!(apply_status(&mut s, &status("EXCLUSIVE"), 0), Ok(true), "no products yet");
        // 100 without GST and 118 with it, at 18 %; and one of data version 9, whose price nobody kept
        s.conn().execute_batch("INSERT INTO products (server_id, name, rate, tax_bp, price, price_inclusive) VALUES ('a', 'A', 10000, 1800, 10000, 0), ('b', 'B', 10000, 1800, 11800, 1), ('c', 'C', 500, 0, NULL, 0)").unwrap();
        let rates = |s: &SqlStore| -> Vec<i64> {
            let mut st = s.conn().prepare("SELECT rate FROM products ORDER BY server_id").unwrap();
            let r = st.query_map([], |r| r.get(0)).unwrap();
            r.map(Result::unwrap).collect()
        };
        assert_eq!(apply_status(&mut s, &status("INCLUSIVE"), 0), Ok(false), "not before every price is known");
        assert_eq!((s.tax_mode(), rates(&s), s.gst_waits()), (TaxMode::Exclusive, vec![10_000, 10_000, 500], true));
        // in the middle of reading them, still not
        s.conn().execute("INSERT INTO sync_marks (tbl, since, cur_upd, cur_id) VALUES ('products', 'x', 'y', 'b')", []).unwrap();
        assert_eq!(apply_status(&mut s, &status("INCLUSIVE"), 0), Ok(false));
        assert_eq!(apply_status(&mut s, &status("EXCLUSIVE"), 0), Ok(true), "the same way needs nothing");
        s.conn().execute_batch("UPDATE products SET price = 500 WHERE server_id = 'c'; UPDATE sync_marks SET cur_upd = NULL, cur_id = NULL").unwrap();
        for (way, mode, want) in [
            ("INCLUSIVE", TaxMode::Inclusive, vec![11_800, 11_800, 500]),
            ("NONE", TaxMode::None, vec![10_000, 11_800, 500]),
            ("exclusive", TaxMode::Exclusive, vec![10_000, 10_000, 500]),
        ] {
            assert_eq!(apply_status(&mut s, &status(way), 0), Ok(true));
            assert_eq!((s.tax_mode(), rates(&s), s.gst_waits()), (mode, want, false), "{way}");
        }
    }

    #[test]
    fn first_link_replaces_the_sample_and_takes_the_series() {
        let mut s = fresh();
        apply_register(&mut s, &reg("C3", "t1", 194)).unwrap();
        assert_eq!(s.product_count(), 0, "sample catalogue removed");
        assert_eq!(s.till_code(), "C3");
        let at = Stamp::civil(2026, 12, 12, 9, 2, 330);
        assert_eq!(s.peek_bill_number(&at), "C3/26-27/195", "never below what the server has");
        // same answer again: nothing changes
        apply_register(&mut s, &reg("C3", "t1", 10)).unwrap();
        assert_eq!(s.peek_bill_number(&at), "C3/26-27/195");
        // another shop: refused
        assert_eq!(apply_register(&mut s, &reg("C1", "t2", 0)), Err(LinkError::OtherShop));
    }

    #[test]
    fn bills_made_before_linking_stop_the_link() {
        let mut s = fresh();
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: Stamp::civil(2026, 12, 12, 9, 0, 330), opening_cash: 0, count_skipped: false }).unwrap();
        assert!(matches!(apply_register(&mut s, &reg("C1", "t1", 0)), Err(LinkError::UnlinkedBills(_))));
        assert!(s.product_count() > 0, "nothing changed");
    }

    #[test]
    fn a_different_series_with_bills_stops() {
        let mut s = fresh();
        apply_register(&mut s, &reg("C1", "t1", 0)).unwrap();
        s.conn().execute("INSERT INTO products (id, name, code, rate, tax_bp, server_id) VALUES (1, 'Rice', 'R', 6200, 500, 'PRD-1')", []).unwrap();
        let at = Stamp::civil(2026, 12, 12, 9, 2, 330);
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at, opening_cash: 0, count_skipped: false }).unwrap();
        let p = s.product(1).unwrap();
        let b = Bill { lines: vec![Line { product_id: 1, name: p.name, code: p.code, qty: MILLI, loose: false, rate: 6200, tax_bp: 500, cost: 0 }], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        assert_eq!(s.save_bill(at, b, vec![(Method::Cash, 6200)], 0).unwrap().number, "C1/26-27/1");
        assert_eq!(apply_register(&mut s, &reg("C2", "t1", 0)), Err(LinkError::SeriesChanged { old: "C1".into(), new: "C2".into(), bills: 1 }));
        assert_eq!(s.till_code(), "C1", "not renumbered");
    }

    #[test]
    fn status_sets_plan_mode_and_clock() {
        let mut s = fresh();
        apply_register(&mut s, &reg("C1", "t1", 0)).unwrap();
        let st = parse_status(&json!({"server_time":"2026-12-12T05:11:00Z","tenant_id":"t1","plan":"PRO","offline_days":30,"offline_banner_after_hours":24,
            "clock_back_limit_hours":6,"clock_warn_minutes":10,"shop":{"tax_mode":"EXCLUSIVE"},"device":{"refused_open":2}})).unwrap();
        apply_status(&mut s, &st, st.server_time.unwrap() - 600).unwrap();
        assert_eq!(s.tax_mode(), TaxMode::Exclusive);
        assert_eq!(s.offline_clock().plan_days, 30);
        assert_eq!(s.setting("server_offset_secs").as_deref(), Some("600"));
        let other = Status { tenant_id: "t9".into(), ..st };
        assert_eq!(apply_status(&mut s, &other, 0), Err(LinkError::OtherShop));
    }
}
