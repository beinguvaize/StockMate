//! The shop's own data on this PC, as the server has it: products, bills, purchases,
//! payments, the cash book, stock. For looking at without the internet. Only the download
//! (`shopcopy`) writes here; bills made on this PC stay in their own tables
//! and are not in it until the server has them and they come back.
//!
//! How each table is kept the same as the server's:
//! * **Changes**: rows whose `updated_at` is newer than the last time. A deleted row of most
//!   tables is still there with a `deleted_at`, so that is a change too.
//! * **Deletions**: a few tables lose rows for good. The server keeps their ids for 14 days
//!   (`sync_deletions`).
//! * **Lines** (of a bill, of a return) are thrown away and written again when the bill is
//!   edited, and nothing tells which. So they always come with their bill, all of them.
//! * **Whole**: every row is read again, and what is not there any more goes. At the first
//!   time, after a restore of the shop, after too long offline, and now and then for tables
//!   where the server does not mark every change.
//!
//! Not here: the general ledger (`gl_journals`, `gl_lines`). The server deletes and posts it
//! again without leaving a trace, so a copy would be wrong without anyone seeing it.
//!
//! A decimal is kept as a whole number of millionths. Never a float.

use crate::store::{SqlStore, StoreError};
use crate::wire::scaled;
use rusqlite::types::Value as Sql;
use rusqlite::{params, params_from_iter, OptionalExtension, Transaction, TransactionBehavior};
use serde_json::Value;

/// `gt.` this = everything.
pub const EPOCH: &str = "1970-01-01T00:00:00+00:00";
/// Decimal places of a DEC_INT.
pub const PLACES: u32 = 6;
const HOUR: i64 = 3600;

/// The lines of a document: read with it, never alone.
#[derive(Debug, PartialEq, Eq)]
pub struct Lines {
    pub name: &'static str,
    /// The column that names the document.
    pub of: &'static str,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Table {
    /// On the server. Here it is `shop_<name>`.
    pub name: &'static str,
    /// The column with the document's day: only this and the last financial year are kept.
    /// None = all of it.
    pub day: Option<&'static str>,
    /// Rows can be deleted for good, and `sync_deletions` tells which.
    pub deletions: bool,
    /// `phone_sync_probe` can tell whether anything changed.
    pub probed: bool,
    pub lines: Option<Lines>,
    /// Read whole again after this many seconds: the server does not mark every change.
    pub whole_every: Option<i64>,
}

const PLAIN: Table = Table { name: "", day: None, deletions: false, probed: false, lines: None, whole_every: None };

/// In the order they are read. First what the counter needs: the shop, its staff, products, customers
/// and stock; the long history of bills last.
pub const TABLES: &[Table] = &[
    Table { name: "business_profile", deletions: true, probed: true, ..PLAIN },
    Table { name: "users", deletions: true, probed: true, ..PLAIN },
    Table { name: "inventory_locations", probed: true, ..PLAIN },
    Table { name: "products", probed: true, ..PLAIN },
    Table { name: "price_lists", whole_every: Some(6 * HOUR), ..PLAIN },
    Table { name: "clients", probed: true, ..PLAIN },
    Table { name: "inventory_balances", deletions: true, probed: true, ..PLAIN },
    Table { name: "product_batches", deletions: true, probed: true, ..PLAIN },
    Table { name: "suppliers", probed: true, ..PLAIN },
    // a handful of rows, often without an `updated_at`: whole every time
    Table { name: "accounts", whole_every: Some(0), ..PLAIN },
    Table { name: "client_payments", day: Some("date"), deletions: true, probed: true, ..PLAIN },
    Table { name: "purchases", day: Some("date"), probed: true, ..PLAIN },
    Table { name: "purchase_returns", day: Some("date"), deletions: true, probed: true, ..PLAIN },
    Table { name: "supplier_payments", day: Some("date"), whole_every: Some(6 * HOUR), ..PLAIN },
    Table { name: "expenses", day: Some("date"), probed: true, whole_every: Some(24 * HOUR), ..PLAIN },
    // whole: a balance is the sum of all of it
    Table { name: "account_transactions", deletions: true, ..PLAIN },
    Table { name: "day_book", day: Some("date"), deletions: true, probed: true, ..PLAIN },
    Table { name: "estimates", day: Some("created_at"), whole_every: Some(6 * HOUR), ..PLAIN },
    Table { name: "orders", day: Some("created_at"), whole_every: Some(6 * HOUR), ..PLAIN },
    Table { name: "sales_returns", day: Some("date"), deletions: true, lines: Some(Lines { name: "sales_return_items", of: "return_id" }), ..PLAIN },
    Table { name: "sales", day: Some("date"), probed: true, lines: Some(Lines { name: "sale_items", of: "sale_id" }), ..PLAIN },
    Table { name: "invoices", day: Some("date"), probed: true, ..PLAIN },
    Table { name: "movement_log", day: Some("date"), ..PLAIN },
];

pub fn table(name: &str) -> Option<&'static Table> {
    TABLES.iter().find(|t| t.name == name)
}

/// Where the reading of a table stands.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Mark {
    /// Changes after this server time are still to be read. None = it was never read to the end.
    pub since: Option<String>,
    /// The last row of a read that is not finished: (updated_at, id). A whole read goes by the id
    /// alone: a row without an `updated_at` is read too.
    pub cursor: Option<(String, String)>,
    pub gen: i64,
    pub whole: Whole,
    /// When the last whole read began (server time). What changed since then is read after it.
    pub whole_unix: Option<i64>,
    /// Of the running or last whole read: rows it has brought, and all there were when it began.
    pub seen: i64,
    pub total: Option<i64>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Whole {
    /// Only changes are read.
    #[default]
    No,
    /// Every row is being read again.
    Reading,
    /// All are read; those that no read saw have to go.
    Sweeping,
}

/// One column: its name and how it is kept (the declared type in `shop.sql`).
pub(crate) type Column = (String, String);

/// Values as SQLite keeps them. An error names the column: a value that is not understood is
/// never dropped without a word.
pub(crate) fn to_sql((name, kind): &Column, v: Option<&Value>) -> Result<Sql, String> {
    let bad = |v: &Value| Err(format!("{name}: {} cannot be kept as {kind}", v.to_string().chars().take(60).collect::<String>()));
    let v = match v {
        None => return Err(format!("{name} is not in the answer")),
        Some(Value::Null) => return Ok(Sql::Null),
        Some(v) => v,
    };
    Ok(match (kind.as_str(), v) {
        ("DEC_INT", _) => match scaled(v, PLACES) {
            Some(n) => Sql::Integer(n),
            None => return bad(v),
        },
        ("INTEGER", _) => match scaled(v, 0) {
            Some(n) => Sql::Integer(n),
            None => return bad(v),
        },
        ("BOOL_INT", Value::Bool(b)) => Sql::Integer(i64::from(*b)),
        ("BOOL_INT", _) => return bad(v),
        ("JSON_TEXT", _) => Sql::Text(v.to_string()),
        (_, Value::String(s)) => Sql::Text(s.clone()),
        _ => Sql::Text(v.to_string()),
    })
}

fn str_of<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn bad(e: impl std::fmt::Display) -> StoreError {
    StoreError::Db(e.to_string())
}

fn other(e: rusqlite::Error) -> StoreError {
    match e.sqlite_error_code() {
        Some(rusqlite::ErrorCode::DiskFull) => StoreError::DiskFull,
        _ => bad(e),
    }
}

/// Writes rows of one table, ready made for its columns.
struct Writer<'a> {
    tx: &'a Transaction<'a>,
    table: &'static str,
    columns: Vec<Column>,
    sql: String,
}

impl<'a> Writer<'a> {
    fn new(tx: &'a Transaction<'a>, table: &'static str) -> rusqlite::Result<Writer<'a>> {
        let columns = columns_of(tx, table)?;
        let names: Vec<String> = columns.iter().map(|c| format!("\"{}\"", c.0)).collect();
        let marks = vec!["?"; columns.len() + 1].join(", ");
        let set: Vec<String> = names.iter().chain([&"gen".to_string()]).map(|n| format!("{n} = excluded.{n}")).collect();
        let sql = format!("INSERT INTO shop_{table} ({}, gen) VALUES ({marks}) ON CONFLICT (id) DO UPDATE SET {}", names.join(", "), set.join(", "));
        Ok(Writer { tx, table, columns, sql })
    }

    fn put(&self, row: &Value, gen: i64) -> Result<(), StoreError> {
        let mut values = Vec::with_capacity(self.columns.len() + 1);
        for c in &self.columns {
            values.push(to_sql(c, row.get(&c.0)).map_err(|e| bad(format!("{} {}: {e}", self.table, str_of(row, "id"))))?);
        }
        values.push(Sql::Integer(gen));
        self.tx.prepare_cached(&self.sql).and_then(|mut s| s.execute(params_from_iter(values))).map_err(other)?;
        Ok(())
    }
}

pub(crate) fn columns_of(c: &rusqlite::Connection, table: &str) -> rusqlite::Result<Vec<Column>> {
    c.prepare_cached("SELECT name, type FROM pragma_table_info('shop_' || ?1) WHERE name <> 'gen' ORDER BY cid")?.query_map([table], |r| Ok((r.get(0)?, r.get(1)?)))?.collect()
}

/// The columns to ask the server for.
pub fn columns(s: &SqlStore, table: &str) -> Result<Vec<String>, StoreError> {
    Ok(columns_of(s.conn(), table).map_err(other)?.into_iter().map(|c| c.0).collect())
}

pub fn mark(s: &SqlStore, table: &str) -> Result<Mark, StoreError> {
    let found = s
        .conn()
        .query_row("SELECT since, cur_upd, cur_id, gen, whole, whole_unix, seen, total FROM shop_marks WHERE tbl = ?1", [table], |r| {
            Ok(Mark {
                since: r.get(0)?,
                cursor: r.get::<_, Option<String>>(1)?.zip(r.get(2)?),
                gen: r.get(3)?,
                whole: match r.get(4)? {
                    1 => Whole::Reading,
                    2 => Whole::Sweeping,
                    _ => Whole::No,
                },
                whole_unix: r.get(5)?,
                seen: r.get(6)?,
                total: r.get(7)?,
            })
        })
        .optional()
        .map_err(other)?;
    Ok(found.unwrap_or_default())
}

fn put_mark(tx: &Transaction, table: &str, m: &Mark) -> rusqlite::Result<()> {
    let (upd, id) = m.cursor.as_ref().map(|(u, i)| (u, i)).unzip();
    tx.execute("INSERT OR REPLACE INTO shop_marks (tbl, since, cur_upd, cur_id, gen, whole, whole_unix, seen, total) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)", params![table, m.since, upd, id, m.gen, m.whole as i64, m.whole_unix, m.seen, m.total])?;
    Ok(())
}

fn write<T>(s: &mut SqlStore, f: impl FnOnce(&Transaction) -> Result<T, StoreError>) -> Result<T, StoreError> {
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate).map_err(other)?;
    let r = f(&tx)?;
    tx.commit().map_err(other)?;
    Ok(r)
}

/// Every row of these tables is to be read again, from the start. The rows that are here stay
/// until that is done. `now`: server time.
pub fn read_whole(s: &mut SqlStore, tables: &[&Table], now: i64) -> Result<(), StoreError> {
    let mut marks = Vec::new();
    for t in tables {
        let m = mark(s, t.name)?;
        marks.push((t.name, Mark { cursor: None, gen: m.gen + 1, whole: Whole::Reading, whole_unix: Some(now), seen: 0, total: None, ..m }));
    }
    write(s, |tx| marks.iter().try_for_each(|(t, m)| put_mark(tx, t, m)).map_err(other))
}

/// One page of a table, all lines of its documents, and where to go on: in one step, so a stop
/// at any moment costs this page at most. `next`: the mark to go on from.
pub fn save_page(s: &mut SqlStore, t: &'static Table, rows: &[Value], lines: &[Value], next: &Mark) -> Result<(), StoreError> {
    write(s, |tx| {
        let w = Writer::new(tx, t.name).map_err(other)?;
        for r in rows {
            if str_of(r, "id").is_empty() {
                return Err(bad(format!("{}: a row without an id", t.name)));
            }
            w.put(r, next.gen)?;
        }
        if let Some(l) = &t.lines {
            let mut old = tx.prepare_cached(&format!("DELETE FROM shop_{} WHERE {} = ?1", l.name, l.of)).map_err(other)?;
            for r in rows {
                old.execute([str_of(r, "id")]).map_err(other)?;
            }
            let w = Writer::new(tx, l.name).map_err(other)?;
            for r in lines {
                w.put(r, next.gen)?;
            }
        }
        put_mark(tx, t.name, next).map_err(other)
    })
}

/// The mark alone: nothing changed.
pub fn save_mark(s: &mut SqlStore, table: &str, m: &Mark) -> Result<(), StoreError> {
    write(s, |tx| put_mark(tx, table, m).map_err(other))
}

/// After a whole read: up to `most` rows it did not see. The server is asked about them once
/// more before they go.
pub fn unseen(s: &SqlStore, t: &Table, gen: i64, most: usize) -> Result<Vec<String>, StoreError> {
    s.conn()
        .prepare_cached(&format!("SELECT id FROM shop_{} WHERE gen < ?1 LIMIT ?2", t.name))
        .and_then(|mut q| q.query_map(params![gen, most as i64], |r| r.get(0))?.collect())
        .map_err(other)
}

/// Removes documents and their lines.
pub fn remove(s: &mut SqlStore, t: &'static Table, ids: &[String]) -> Result<(), StoreError> {
    write(s, |tx| {
        let mut row = tx.prepare_cached(&format!("DELETE FROM shop_{} WHERE id = ?1", t.name)).map_err(other)?;
        let mut lines = match &t.lines {
            Some(l) => Some(tx.prepare_cached(&format!("DELETE FROM shop_{} WHERE {} = ?1", l.name, l.of)).map_err(other)?),
            None => None,
        };
        for id in ids {
            row.execute([id]).map_err(other)?;
            if let Some(l) = &mut lines {
                l.execute([id]).map_err(other)?;
            }
        }
        Ok(())
    })
}

/// Which of these ids are here.
pub fn held(s: &SqlStore, t: &Table, ids: &[&str]) -> Result<Vec<String>, StoreError> {
    let mut q = s.conn().prepare_cached(&format!("SELECT id FROM shop_{} WHERE id = ?1", t.name)).map_err(other)?;
    let mut out = Vec::new();
    for id in ids {
        out.extend(q.query_row([id], |r| r.get::<_, String>(0)).optional().map_err(other)?);
    }
    Ok(out)
}

/// For a screen: is this table complete, and how fresh. None = never read to the end yet, so
/// nothing may be worked out from it.
pub fn as_of(s: &SqlStore, table: &str) -> Option<String> {
    mark(s, table).ok()?.since
}

/// How far a table has come.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Arrival {
    /// All of it is here, as the server had it at this time.
    Here { as_of: String },
    /// The first read goes on, or stands still: some rows are here, in no order of time. Nothing
    /// may be added up from it. `of`: all there are, if the server said so.
    Arriving { rows: i64, of: Option<i64> },
    /// Nothing yet.
    Waiting,
}

/// Every table in the order they come. Read from the file: right after a start too.
pub fn arrivals(s: &SqlStore) -> Result<Vec<(&'static str, Arrival)>, StoreError> {
    TABLES
        .iter()
        .map(|t| {
            let m = mark(s, t.name)?;
            Ok((t.name, match m.since {
                Some(as_of) => Arrival::Here { as_of },
                None if m.cursor.is_some() => Arrival::Arriving { rows: m.seen, of: m.total },
                None => Arrival::Waiting,
            }))
        })
        .collect()
}

/// The first day that is kept: the start of the last financial year, and one day more, because
/// some days are kept as a UTC time (1 April in India begins on 31 March there).
pub fn first_day(now: &crate::clock::Stamp) -> String {
    format!("{:04}-03-31", if now.month >= 4 { now.year - 1 } else { now.year - 2 })
}

#[cfg(test)]
#[path = "shop_tests.rs"]
mod tests;
