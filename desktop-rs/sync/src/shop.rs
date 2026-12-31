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
use rusqlite::{params, params_from_iter, OptionalExtension, Params, Row, Transaction, TransactionBehavior};
use serde_json::Value;
use std::cell::RefCell;
use std::collections::{BTreeSet, HashMap};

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
    /// It was complete then (server time), and changes after it are still to be read. None = it was
    /// never complete.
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
    /// The server has rows, and gave this login none.
    pub denied: bool,
    pub mixed: Mixed,
    /// `layout` of the table when its last whole read began.
    pub layout: i64,
}

/// Are the rows that are here all of one time? Saved with every page, so it is known after a
/// stop too.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
pub enum Mixed {
    #[default]
    No,
    /// Some rows are new and some are old.
    Reading,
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
    /// That is done, and what changed since it began is being read.
    Changes,
}

/// One column: its name and how it is kept (the declared type in `shop.sql`).
pub(crate) type Column = (String, String);

/// Values as SQLite keeps them. An error names the column: a value that is not understood is
/// never dropped without a word (`left_out`).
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
        Ok(Writer { tx, columns, sql })
    }

    fn values(&self, row: &Value, gen: i64) -> Result<Vec<Sql>, String> {
        self.columns.iter().map(|c| to_sql(c, row.get(&c.0))).chain([Ok(Sql::Integer(gen))]).collect()
    }

    fn put(&self, values: Vec<Sql>) -> Result<(), StoreError> {
        self.tx.prepare_cached(&self.sql).and_then(|mut s| s.execute(params_from_iter(values))).map_err(other)?;
        Ok(())
    }
}

/// Columns that are kept here before every server has them, as (table, column). To ask a server for a
/// column it does not have gets no rows at all, so until it has it, it is as if the column was not here.
/// Once it is there, [`layout`] is another number, and the table is read whole again by itself.
pub(crate) const AWAITED: &[(&str, &str)] = &[("sales", "gst_mode")];

/// The setting that says "1" when the server has that column. Any other number: it is not asked
/// before that moment of the server.
fn server_has(table: &str, column: &str) -> String {
    format!("server_has {table}.{column}")
}

/// How long a column is not asked for after the rows did not come with it.
const NOT_ASKED: i64 = 86_400;

/// Of `AWAITED`, those to ask the server for now: it is not known to have them.
pub(crate) fn awaited(s: &SqlStore, now: i64) -> Vec<(&'static str, &'static str)> {
    let ask = |t: &str, c: &str| match s.setting(&server_has(t, c)).and_then(|v| v.parse::<i64>().ok()) {
        Some(1) => false,
        // further away than it is ever set: the server's clock was wrong then
        Some(from) => now >= from || from - now > NOT_ASKED,
        None => true,
    };
    AWAITED.iter().copied().filter(|(t, c)| ask(t, c)).collect()
}

pub(crate) fn server_got(s: &mut SqlStore, table: &str, column: &str) -> Result<(), StoreError> {
    s.set_setting(&server_has(table, column), "1")
}

/// The rows could not be read with this column: without it for a day. Asked again at once, a server
/// that says yes to the question and no to the rows would have them read from the start every round.
pub(crate) fn server_refused(s: &mut SqlStore, table: &str, column: &str, now: i64) -> Result<(), StoreError> {
    s.set_setting(&server_has(table, column), &(now + NOT_ASKED).to_string())
}

/// The columns of a table that are kept and that the server has.
pub(crate) fn columns_of(c: &rusqlite::Connection, table: &str) -> rusqlite::Result<Vec<Column>> {
    let mut all: Vec<Column> = c.prepare_cached("SELECT name, type FROM pragma_table_info('shop_' || ?1) WHERE name <> 'gen' ORDER BY cid")?.query_map([table], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<_, _>>()?;
    for (t, column) in AWAITED.iter().filter(|a| a.0 == table) {
        if !c.prepare_cached("SELECT 1 FROM settings WHERE key = ?1 AND value = '1'")?.exists([server_has(t, column)])? {
            all.retain(|x| x.0 != *column);
        }
    }
    Ok(all)
}

/// The columns to ask the server for.
pub fn columns(s: &SqlStore, table: &str) -> Result<Vec<String>, StoreError> {
    Ok(columns_of(s.conn(), table).map_err(other)?.into_iter().map(|c| c.0).collect())
}

pub fn mark(s: &SqlStore, table: &str) -> Result<Mark, StoreError> {
    let found = s
        .conn()
        .query_row("SELECT since, cur_upd, cur_id, gen, whole, whole_unix, seen, total, denied, mixed, layout FROM shop_marks WHERE tbl = ?1", [table], |r| {
            Ok(Mark {
                since: r.get(0)?,
                cursor: r.get::<_, Option<String>>(1)?.zip(r.get(2)?),
                gen: r.get(3)?,
                whole: match r.get(4)? {
                    1 => Whole::Reading,
                    2 => Whole::Sweeping,
                    3 => Whole::Changes,
                    _ => Whole::No,
                },
                whole_unix: r.get(5)?,
                seen: r.get(6)?,
                total: r.get(7)?,
                denied: r.get(8)?,
                mixed: match r.get(9)? {
                    0 => Mixed::No,
                    _ => Mixed::Reading,
                },
                layout: r.get(10)?,
            })
        })
        .optional()
        .map_err(other)?;
    Ok(found.unwrap_or_default())
}

fn put_mark(tx: &Transaction, table: &str, m: &Mark) -> rusqlite::Result<()> {
    let (upd, id) = m.cursor.as_ref().map(|(u, i)| (u, i)).unzip();
    tx.execute("INSERT OR REPLACE INTO shop_marks (tbl, since, cur_upd, cur_id, gen, whole, whole_unix, seen, total, denied, mixed, layout) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)", params![table, m.since, upd, id, m.gen, m.whole as i64, m.whole_unix, m.seen, m.total, m.denied, m.mixed as i64, m.layout])?;
    Ok(())
}

fn write<T>(s: &mut SqlStore, f: impl FnOnce(&Transaction) -> Result<T, StoreError>) -> Result<T, StoreError> {
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate).map_err(other)?;
    let r = f(&tx)?;
    tx.commit().map_err(other)?;
    Ok(r)
}

/// The columns of a table and of its lines, as one number. A later version of the till that keeps
/// one more column has it empty in all rows that are here, so then all of them are read again
/// (`begin`), and until that is done the table is not called complete.
pub fn layout(s: &SqlStore, t: &Table) -> Result<i64, StoreError> {
    let mut all = String::new();
    for table in std::iter::once(t.name).chain(t.lines.as_ref().map(|l| l.name)) {
        for (name, kind) in columns_of(s.conn(), table).map_err(other)? {
            all += &format!("{table}.{name} {kind};");
        }
    }
    // FNV-1a: the same in every build of the till
    Ok(all.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |h, b| (h ^ u64::from(b)).wrapping_mul(0x100_0000_01b3)) as i64)
}

/// Every row of these tables is to be read again, from the start. The rows that are here stay
/// until that is done. `now`: server time. `untrue`: what is here is known to be wrong, so from now
/// on it is not called complete. Else it is as true as before until the first new row comes.
pub fn read_whole(s: &mut SqlStore, tables: &[&Table], now: i64, untrue: bool) -> Result<(), StoreError> {
    let mut marks = Vec::new();
    for t in tables {
        let m = mark(s, t.name)?;
        let mixed = if untrue { Mixed::Reading } else { m.mixed };
        marks.push((t.name, Mark { cursor: None, gen: m.gen + 1, whole: Whole::Reading, whole_unix: Some(now), seen: 0, total: None, mixed, layout: layout(s, t)?, ..m }));
    }
    write(s, |tx| marks.iter().try_for_each(|(t, m)| put_mark(tx, t, m)).map_err(other))
}

/// One page of a table, all lines of its documents, and where to go on: in one step, so a stop
/// at any moment costs this page at most. `next`: the mark to go on from. `old`: ids of rows that are
/// from before the first day now, and go.
/// A row with a value that cannot be kept is left out, with all its lines, and named in
/// `left_out`: one such row must not keep the rest of the table away. A document with one such
/// line is left out as a whole.
pub fn save_page(s: &mut SqlStore, t: &'static Table, rows: &[Value], lines: &[Value], old: &[String], next: &Mark) -> Result<(), StoreError> {
    write(s, |tx| {
        remove_in(tx, t, old)?;
        let mut bad_docs: HashMap<&str, String> = HashMap::new();
        let mut good_lines = Vec::with_capacity(lines.len());
        if let Some(l) = &t.lines {
            let mut old = tx.prepare_cached(&format!("DELETE FROM shop_{} WHERE {} = ?1", l.name, l.of)).map_err(other)?;
            for r in rows {
                old.execute([str_of(r, "id")]).map_err(other)?;
            }
            let w = Writer::new(tx, l.name).map_err(other)?;
            for r in lines {
                match w.values(r, next.gen) {
                    Ok(v) => good_lines.push((str_of(r, l.of), v)),
                    Err(e) => drop(bad_docs.entry(str_of(r, l.of)).or_insert_with(|| format!("{} {}: {e}", l.name, str_of(r, "id")))),
                }
            }
        }
        let any_out = tx.query_row("SELECT EXISTS (SELECT 1 FROM shop_left_out WHERE tbl = ?1)", [t.name], |r| r.get::<_, bool>(0)).map_err(other)?;
        let w = Writer::new(tx, t.name).map_err(other)?;
        for r in rows {
            let id = str_of(r, "id");
            if id.is_empty() {
                return Err(bad(format!("{}: a row without an id", t.name)));
            }
            let values = match bad_docs.get(id) {
                Some(why) => Err(why.clone()),
                None => w.values(r, next.gen),
            };
            match values {
                Ok(v) => {
                    w.put(v)?;
                    if any_out {
                        tx.prepare_cached("DELETE FROM shop_left_out WHERE tbl = ?1 AND id = ?2").and_then(|mut q| q.execute([t.name, id])).map_err(other)?;
                    }
                }
                Err(why) => {
                    // not the row as it was before either: it is not true any more
                    tx.execute(&format!("DELETE FROM shop_{} WHERE id = ?1", t.name), [id]).map_err(other)?;
                    tx.execute("INSERT OR REPLACE INTO shop_left_out (tbl, id, gen, why) VALUES (?1, ?2, ?3, ?4)", params![t.name, id, next.gen, why]).map_err(other)?;
                    bad_docs.insert(id, why);
                }
            }
        }
        if let Some(l) = &t.lines {
            let w = Writer::new(tx, l.name).map_err(other)?;
            for (doc, v) in good_lines {
                if !bad_docs.contains_key(doc) {
                    w.put(v)?;
                }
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

/// Is any row of this table here?
pub fn any(s: &SqlStore, t: &Table) -> Result<bool, StoreError> {
    s.conn().query_row(&format!("SELECT EXISTS (SELECT 1 FROM shop_{})", t.name), [], |r| r.get(0)).map_err(other)
}

/// Is any row of this table here that is not one of these?
pub fn any_but(s: &SqlStore, t: &Table, ids: &[&str]) -> Result<bool, StoreError> {
    let all: i64 = s.conn().query_row(&format!("SELECT COUNT(*) FROM shop_{}", t.name), [], |r| r.get(0)).map_err(other)?;
    let mut q = s.conn().prepare_cached(&format!("SELECT EXISTS (SELECT 1 FROM shop_{} WHERE id = ?1)", t.name)).map_err(other)?;
    let mut these = 0;
    for id in ids {
        these += q.query_row([id], |r| r.get::<_, i64>(0)).map_err(other)?;
    }
    Ok(all > these)
}

/// After a whole read that found everything: rows that were left out before and are gone now.
pub fn forget_left_out(s: &mut SqlStore, t: &Table, gen: i64) -> Result<(), StoreError> {
    write(s, |tx| tx.execute("DELETE FROM shop_left_out WHERE tbl = ?1 AND gen < ?2", params![t.name, gen]).map(drop).map_err(other))
}

/// The rows that are not in the copy because a value of theirs cannot be kept: table, id, why.
pub fn left_out(s: &SqlStore) -> Result<Vec<(String, String, String)>, StoreError> {
    s.conn().prepare_cached("SELECT tbl, id, why FROM shop_left_out ORDER BY tbl, id").and_then(|mut q| q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect()).map_err(other)
}

/// Removes documents and their lines. `mark`: how the table stands after it, in the same step.
pub fn remove(s: &mut SqlStore, t: &'static Table, ids: &[String], mark: &Mark) -> Result<(), StoreError> {
    write(s, |tx| {
        remove_in(tx, t, ids)?;
        put_mark(tx, t.name, mark).map_err(other)
    })
}

fn remove_in(tx: &Transaction, t: &Table, ids: &[String]) -> Result<(), StoreError> {
    if ids.is_empty() {
        return Ok(());
    }
    let mut row = tx.prepare_cached(&format!("DELETE FROM shop_{} WHERE id = ?1", t.name)).map_err(other)?;
    let mut out = tx.prepare_cached("DELETE FROM shop_left_out WHERE tbl = ?1 AND id = ?2").map_err(other)?;
    let mut lines = match &t.lines {
        Some(l) => Some(tx.prepare_cached(&format!("DELETE FROM shop_{} WHERE {} = ?1", l.name, l.of)).map_err(other)?),
        None => None,
    };
    for id in ids {
        row.execute([id]).map_err(other)?;
        out.execute([t.name, id]).map_err(other)?;
        if let Some(l) = &mut lines {
            l.execute([id]).map_err(other)?;
        }
    }
    Ok(())
}

/// Which of these ids are here, or known as left out.
pub fn held(s: &SqlStore, t: &Table, ids: &[&str]) -> Result<Vec<String>, StoreError> {
    let mut q = s.conn().prepare_cached(&format!("SELECT id FROM shop_{0} WHERE id = ?1 UNION SELECT id FROM shop_left_out WHERE tbl = '{0}' AND id = ?1", t.name)).map_err(other)?;
    let mut out = Vec::new();
    for id in ids {
        out.extend(q.query_row([id], |r| r.get::<_, String>(0)).optional().map_err(other)?);
    }
    Ok(out)
}

/// How far a table has come.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Arrival {
    /// All of it is here, as the server had it at this time, but for the rows that are `left_out`.
    Here { as_of: String, left_out: i64 },
    /// It was all here at `was`, and is being read again: some rows are new, some are old, and some
    /// may be gone from the server. Nothing may be added up from it.
    Refreshing { was: String },
    /// The server has rows, and this login is given none. What is here is as it was at `as_of`;
    /// None = nothing, or not all of one time.
    NotAllowed { as_of: Option<String> },
    /// The first read goes on, or stands still: some rows are here, in no order of time. Nothing
    /// may be added up from it. `of`: all there are, if the server said so.
    Arriving { rows: i64, of: Option<i64> },
    /// Nothing yet.
    Waiting,
}

/// Read from the file: right after a start too.
pub fn arrival(s: &SqlStore, t: &Table) -> Result<Arrival, StoreError> {
    let m = mark(s, t.name)?;
    let whole = m.mixed == Mixed::No && m.layout == layout(s, t)?;
    Ok(match m.since {
        since if m.denied => Arrival::NotAllowed { as_of: since.filter(|_| whole) },
        Some(as_of) if whole => {
            let left_out = s.conn().query_row("SELECT COUNT(*) FROM shop_left_out WHERE tbl = ?1", [t.name], |r| r.get(0)).map_err(other)?;
            Arrival::Here { as_of, left_out }
        }
        Some(was) => Arrival::Refreshing { was },
        None if m.cursor.is_some() || matches!(m.whole, Whole::Sweeping | Whole::Changes) => Arrival::Arriving { rows: m.seen, of: m.total },
        None => Arrival::Waiting,
    })
}

/// Every table in the order they come.
pub fn arrivals(s: &SqlStore) -> Result<Vec<(&'static str, Arrival)>, StoreError> {
    TABLES.iter().map(|t| Ok((t.name, arrival(s, t)?))).collect()
}

/// The one door to the rows, for screens and figures. All that is read in `f` is of one moment, and
/// comes back with how far each table in it has come: see [`Seen`].
/// (`tests::nothing_else_reads_the_copy` keeps it the only one.)
pub fn look<T>(s: &SqlStore, f: impl FnOnce(&Look) -> Result<T, StoreError>) -> Result<Seen<T>, StoreError> {
    // a download that goes on beside it is not seen half
    let tx = s.conn().unchecked_transaction().map_err(other)?;
    let look = Look { tx, tables: RefCell::default() };
    let value = f(&look)?;
    let states = TABLES.iter().filter(|t| look.tables.borrow().contains(t.name)).map(|t| Ok((t.name, arrival(s, t)?))).collect::<Result<_, StoreError>>()?;
    Ok(Seen { states, value })
}

pub struct Look<'a> {
    tx: Transaction<'a>,
    tables: RefCell<BTreeSet<&'static str>>,
}

impl Look<'_> {
    /// The answer to one question. The tables are taken from its text.
    pub fn rows<T>(&self, sql: &str, params: impl Params, row: impl FnMut(&Row) -> rusqlite::Result<T>) -> Result<Vec<T>, StoreError> {
        for word in sql.split(|c: char| !c.is_ascii_alphanumeric() && c != '_') {
            let Some(name) = word.get(..5).filter(|p| p.eq_ignore_ascii_case("shop_")).map(|_| word[5..].to_ascii_lowercase()) else { continue };
            if name == "left_out" {
                continue;
            }
            let t = TABLES.iter().find(|t| t.name == name || t.lines.as_ref().is_some_and(|l| l.name == name));
            self.tables.borrow_mut().insert(t.ok_or_else(|| bad(format!("{word} is not a table of the copy")))?.name);
        }
        let mut q = self.tx.prepare_cached(sql).map_err(other)?;
        if !q.readonly() {
            return Err(bad("only the download writes the copy"));
        }
        let rows = q.query_map(params, row).and_then(|r| r.collect()).map_err(other);
        rows
    }
}

/// What was read, and how far its tables have come. The one is not given without the other.
#[derive(Debug)]
pub struct Seen<T> {
    states: Vec<(&'static str, Arrival)>,
    value: T,
}

impl<T> Seen<T> {
    /// To show rows as they are, with what is said about each table.
    pub fn with_states(self) -> (Vec<(&'static str, Arrival)>, T) {
        (self.states, self.value)
    }

    /// To add something up: only if every table is all here. The time is that of the oldest;
    /// `left_out`: rows that could not be kept. Else the tables that are not.
    pub fn complete(self) -> Result<Complete<T>, Vec<(&'static str, Arrival)>> {
        let (mut as_of, mut newest, mut missing) = (None::<String>, None::<String>, 0);
        for (_, state) in &self.states {
            let Arrival::Here { as_of: at, left_out } = state else {
                return Err(self.states.into_iter().filter(|s| !matches!(s.1, Arrival::Here { .. })).collect());
            };
            missing += left_out;
            as_of = Some(as_of.map_or(at.clone(), |was| was.min(at.clone())));
            newest = newest.max(Some(at.clone()));
        }
        Ok(Complete { value: self.value, one_round: as_of == newest, as_of, left_out: missing })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Complete<T> {
    pub value: T,
    /// None = nothing of the copy was asked for.
    pub as_of: Option<String>,
    /// All of its tables were read, or asked for changes, in the same round. Else one of them is
    /// ahead: a bill may be here and its return not, or the other way round.
    pub one_round: bool,
    pub left_out: i64,
}

/// The first day that is kept: the start of the last financial year, and one day more, because
/// some days are kept as a UTC time (1 April in India begins on 31 March there).
pub fn first_day(now: &crate::clock::Stamp) -> String {
    format!("{:04}-03-31", if now.month >= 4 { now.year - 1 } else { now.year - 2 })
}

#[cfg(test)]
#[path = "shop_tests.rs"]
mod tests;
