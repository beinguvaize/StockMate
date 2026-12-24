//! Figures of the shop without the internet: profit and loss over a time, and the Dashboard's day.
//!
//! The rows are the copy's (`shop`), the rules the server's (`bookledger_core::books`). So a figure
//! is the one the server would have given at `as_of`. It is given only if all of its tables are
//! here to the last row, and the reason if not: a sum of half a table looks like any other.
//!
//! What this PC has not sent yet, or what has not come back, is told beside it ([`Unsent`]) and
//! is not in the figure. The cost of such a bill is worked out by the server when it arrives, so
//! there is no profit for it here.

use crate::shop::{self, Arrival};
use crate::shopcopy::FIRST_DAY;
use crate::store::{SqlStore, StoreError};
use bookledger_core::books::{self, Date, GstLine, Period, Pl};
use rusqlite::{params, Connection, Row};
use std::collections::HashMap;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Figure<T> {
    Ready {
        value: T,
        /// Server time (ISO) up to which all of it is known.
        as_of: String,
        /// Rows that could not be kept (`shop::left_out`) and may be missing here.
        left_out: i64,
        unsent: Unsent,
    },
    /// These tables are not here to their end yet.
    NotYet(Vec<&'static str>),
    /// This login is not given these tables.
    NotAllowed(Vec<&'static str>),
    /// The PC keeps bills from this day on only.
    TooOld { first_day: String },
    /// A saved value that the server cannot read either, or that does not fit: which, and where.
    Unreadable(String),
}

/// Paise. By the day the bill was made; a void by the day of its bill.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Unsent {
    pub bills: i64,
    pub sales: i64,
    /// Bills that are in the figure, and were voided here since.
    pub voids: i64,
    pub voided: i64,
    pub returns: i64,
    pub returned: i64,
}

/// `get_dashboard_kpis`, amounts in paise. Not "active trips": routes are not in the copy.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Day {
    pub sales: i64,
    pub expenses: i64,
    pub purchases: i64,
    /// All that customers owe, not only of this day.
    pub outstanding: i64,
    pub products: i64,
    pub low_stock: i64,
    pub low_on_shelf: i64,
}

/// Why there is no figure, on the way out of a reading.
enum Stop {
    Db(rusqlite::Error),
    Unreadable(String),
}
impl From<rusqlite::Error> for Stop {
    fn from(e: rusqlite::Error) -> Stop {
        Stop::Db(e)
    }
}

fn text((y, m, d): Date) -> String {
    format!("{y:04}-{m:02}-{d:02}")
}

/// The first day after, as text to compare with. (The 32nd will do.)
fn end((y, m, d): Date) -> String {
    text((y, m, d + 1))
}

/// Profit and loss from one day to another, both included.
pub fn pl(s: &SqlStore, from: Date, to: Date) -> Result<Figure<Pl>, StoreError> {
    figure(s, &["business_profile", "sales", "sales_returns", "expenses"], from, to, |c| profit(c, from, to))
}

/// The Dashboard's figures for a day of the shop.
pub fn day(s: &SqlStore, today: Date) -> Result<Figure<Day>, StoreError> {
    figure(s, &["sales", "expenses", "purchases", "clients", "products", "inventory_balances"], today, today, |c| the_day(c, today))
}

fn figure<T>(s: &SqlStore, tables: &[&'static str], from: Date, to: Date, work: impl FnOnce(&Connection) -> Result<T, Stop>) -> Result<Figure<T>, StoreError> {
    // One moment for all of it: the copy goes on being written on another connection.
    let c = s.conn().unchecked_transaction().map_err(other)?;
    let (mut not_yet, mut hidden, mut as_of, mut missing) = (Vec::new(), Vec::new(), None::<String>, 0);
    for (table, arrival) in shop::arrivals(s)? {
        if !tables.contains(&table) {
            continue;
        }
        match arrival {
            Arrival::Here { as_of: at, left_out } => {
                missing += left_out;
                as_of = Some(as_of.map_or(at.clone(), |was| was.min(at)));
            }
            Arrival::NotAllowed => hidden.push(table),
            _ => not_yet.push(table),
        }
    }
    if !hidden.is_empty() {
        return Ok(Figure::NotAllowed(hidden));
    }
    let Some(as_of) = as_of.filter(|_| not_yet.is_empty()) else { return Ok(Figure::NotYet(not_yet)) };
    if let Some(first_day) = s.setting(FIRST_DAY).filter(|first| text(from) < *first) {
        return Ok(Figure::TooOld { first_day });
    }
    let done = work(&c).and_then(|value| Ok((value, unsent(&c, from, to)?)));
    match done {
        Ok((value, unsent)) => Ok(Figure::Ready { value, as_of, left_out: missing, unsent }),
        Err(Stop::Unreadable(why)) => Ok(Figure::Unreadable(why)),
        Err(Stop::Db(e)) => Err(other(e)),
    }
}

fn other(e: rusqlite::Error) -> StoreError {
    StoreError::Db(e.to_string())
}

fn rows<T>(c: &Connection, sql: &str, p: impl rusqlite::Params, f: impl FnMut(&Row) -> rusqlite::Result<T>) -> Result<Vec<T>, Stop> {
    Ok(c.prepare_cached(sql)?.query_map(p, f)?.collect::<Result<_, _>>()?)
}

/// Saved dates that begin with no day. The server's P&L fails on one of them, whatever the range.
fn no_day(c: &Connection, table: &str) -> Result<(), Stop> {
    let bad = rows(c, &format!("SELECT id FROM shop_{table} WHERE deleted_at IS NULL AND \"date\" NOT GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*' LIMIT 1"), [], |r| r.get::<_, String>(0))?;
    bad.first().map_or(Ok(()), |id| Err(Stop::Unreadable(format!("{table} {id}: the date"))))
}

fn day_of(f: fn(&str) -> Option<Date>, table: &str, id: &str, date: &str) -> Result<Date, Stop> {
    f(date).ok_or_else(|| Stop::Unreadable(format!("{table} {id}: the date")))
}

/// The lines of the documents in a range: value, GST rate (percent) and two more columns.
type Lines = HashMap<String, Vec<(i64, u32, i64, i64)>>;

fn lines(c: &Connection, docs: &str, of: &str, more: &str, from: &str, to: &str) -> Result<Lines, Stop> {
    let line = if docs == "sales" { "sale_items" } else { "sales_return_items" };
    let sql = format!(
        "SELECT l.{of}, COALESCE(l.line_total, 0), COALESCE(l.tax_rate, 0), {more} FROM shop_{docs} d JOIN shop_{line} l ON l.{of} = d.id
          WHERE d.\"date\" >= ?1 AND d.\"date\" < ?2 AND d.deleted_at IS NULL AND l.deleted_at IS NULL ORDER BY l.{of}, l.line_no"
    );
    let mut out = Lines::new();
    for (id, value, rate, a, b) in rows(c, &sql, params![from, to], |r| Ok((r.get::<_, String>(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))? {
        let bp = books::rate_bp(rate).ok_or_else(|| Stop::Unreadable(format!("{line} of {id}: a GST rate of {rate} millionths")))?;
        out.entry(id).or_default().push((value, bp, a, b));
    }
    Ok(out)
}

fn profit(c: &Connection, first: Date, last: Date) -> Result<Pl, Stop> {
    let (from, to) = (text(first), end(last));
    let mode = rows(c, "SELECT tax_mode FROM shop_business_profile LIMIT 1", [], |r| r.get::<_, Option<String>>(0))?.pop().flatten();
    let mode = books::tax_mode(mode.as_deref());
    let here = |table: &str, id: &str, date: &str| Ok::<bool, Stop>((first..=last).contains(&day_of(books::written_day, table, id, date)?));
    for table in ["sales", "sales_returns", "expenses"] {
        no_day(c, table)?;
    }
    let mut p = Period::default();

    let goods = lines(c, "sales", "sale_id", "0, 0", &from, &to)?;
    let sql = "SELECT id, \"date\", COALESCE(\"totalAmount\", 0), COALESCE(\"totalCogs\", 0), COALESCE(discount, 0), COALESCE(gst_after_discount, 0), voided_at, status, \"paymentStatus\"
                 FROM shop_sales WHERE \"date\" >= ?1 AND \"date\" < ?2 AND deleted_at IS NULL";
    for (id, date, total, cogs, discount, marked, counts) in rows(c, sql, [&from, &to], |r| {
        Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, r.get::<_, i64>(3)?, r.get::<_, i64>(4)?, r.get::<_, bool>(5)?, in_books(r, 6)?))
    })? {
        if !here("sales", &id, &date)? || !counts {
            continue;
        }
        let of = goods.get(&id).map_or(&[][..], Vec::as_slice);
        let values: Vec<i64> = of.iter().map(|l| l.0).collect();
        let shares = if marked { books::discount_shares(&values, discount) } else { vec![0; of.len()] };
        let gst: Vec<GstLine> = of.iter().zip(shares).map(|(l, share_micro)| GstLine { value_micro: l.0, share_micro, gst_bp: l.1 }).collect();
        p.sale(total, cogs, books::gst(&gst, mode, total));
    }

    let back = lines(c, "sales_returns", "return_id", "COALESCE(l.discount_share, 0), 0", &from, &to)?;
    let costs = {
        let mut costs: HashMap<String, Vec<(i64, i64)>> = HashMap::new();
        let sql = "SELECT l.return_id, COALESCE(l.quantity, 0), COALESCE(l.cost_price, 0) FROM shop_sales_returns d JOIN shop_sales_return_items l ON l.return_id = d.id
                    WHERE d.\"date\" >= ?1 AND d.\"date\" < ?2 AND d.deleted_at IS NULL AND l.deleted_at IS NULL";
        for (id, q, cost) in rows(c, sql, [&from, &to], |r| Ok((r.get::<_, String>(0)?, r.get(1)?, r.get(2)?)))? {
            costs.entry(id).or_default().push((q, cost));
        }
        costs
    };
    // A deleted bill is asked for its void too, as the server does. One that is not there has none.
    let sql = "SELECT r.id, r.\"date\", COALESCE(r.total_amount, 0), s.voided_at, s.status, s.\"paymentStatus\"
                 FROM shop_sales_returns r LEFT JOIN shop_sales s ON s.id = r.sale_id WHERE r.\"date\" >= ?1 AND r.\"date\" < ?2 AND r.deleted_at IS NULL";
    for (id, date, total, counts) in rows(c, sql, [&from, &to], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, in_books(r, 3)?)))? {
        if !here("sales_returns", &id, &date)? || !counts {
            continue;
        }
        let gst: Vec<GstLine> = back.get(&id).into_iter().flatten().map(|l| GstLine { value_micro: l.0, share_micro: l.2, gst_bp: l.1 }).collect();
        p.returned(total, costs.get(&id).into_iter().flatten().copied(), books::gst(&gst, mode, total));
    }

    let sql = "SELECT id, \"date\", COALESCE(amount, 0) FROM shop_expenses WHERE \"date\" >= ?1 AND \"date\" < ?2 AND deleted_at IS NULL AND COALESCE(exclude_from_pl, 0) = 0";
    for (id, date, amount) in rows(c, sql, [&from, &to], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?)))? {
        if here("expenses", &id, &date)? {
            p.expense(amount);
        }
    }
    Ok(p.pl())
}

/// `voided_at`, `status`, `paymentStatus` from this column on.
fn in_books(r: &Row, at: usize) -> rusqlite::Result<bool> {
    let t = |i: usize| r.get::<_, Option<String>>(at + i);
    Ok(books::counts(t(0)?.as_deref(), t(1)?.as_deref(), t(2)?.as_deref()))
}

fn the_day(c: &Connection, today: Date) -> Result<Day, Stop> {
    // A time with a zone can be written with the day before or after.
    let noon = crate::clock::Stamp::civil(today.0, today.1, today.2, 12, 0, 0).unix;
    let near = |days: i64| { let d = crate::clock::Stamp::from_unix(noon + days * 86_400, 0); text((d.year, d.month, d.day)) };
    let (from, to) = (near(-1), near(2));
    let sum = |table: &str, amount: &str| -> Result<i64, Stop> {
        let void = if table == "sales" { "voided_at, status, \"paymentStatus\"" } else { "NULL, NULL, NULL" };
        let sql = format!("SELECT id, \"date\", COALESCE(\"{amount}\", 0), {void} FROM shop_{table} WHERE \"date\" >= ?1 AND \"date\" < ?2 AND deleted_at IS NULL");
        let mut all = 0i128;
        for (id, date, n, counts) in rows(c, &sql, [&from, &to], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, in_books(r, 3)?)))? {
            if day_of(books::india_day, table, &id, &date)? == today && counts {
                all += n as i128;
            }
        }
        Ok(paise(all))
    };
    let mut places: HashMap<String, Vec<i64>> = HashMap::new();
    for (id, q) in rows(c, "SELECT product_id, COALESCE(quantity, 0) FROM shop_inventory_balances WHERE product_id IS NOT NULL", [], |r| Ok((r.get::<_, String>(0)?, r.get(1)?)))? {
        places.entry(id).or_default().push(q);
    }
    let mut day = Day { sales: sum("sales", "totalAmount")?, expenses: sum("expenses", "amount")?, purchases: sum("purchases", "total_amount")?, ..Day::default() };
    day.outstanding = paise(rows(c, "SELECT COALESCE(outstanding_balance, 0) FROM shop_clients WHERE deleted_at IS NULL", [], |r| r.get::<_, i64>(0))?.into_iter().map(i128::from).sum());
    let sql = "SELECT id, \"lowStockThreshold\", min_stock, COALESCE(stock, 0), product_type FROM shop_products WHERE deleted_at IS NULL";
    for (id, low, min, own, kind) in rows(c, sql, [], |r| Ok((r.get::<_, String>(0)?, r.get(1)?, r.get(2)?, r.get::<_, i64>(3)?, r.get::<_, Option<String>>(4)?)))? {
        day.products += 1;
        if books::stocked(kind.as_deref()) {
            let level = books::level(low, min);
            day.low_stock += books::needs_restock(places.get(&id).map_or(&[][..], Vec::as_slice), own, level) as i64;
            day.low_on_shelf += books::low_on_shelf(own, level) as i64;
        }
    }
    Ok(day)
}

fn paise(micro: i128) -> i64 {
    crate::money::round_div(micro, 10_000)
}

/// This PC's own bills of these days that the copy does not have as they are now. A bill has the
/// same id here and there. One that the server refused is among them: its money was taken.
fn unsent(c: &Connection, from: Date, to: Date) -> Result<Unsent, Stop> {
    let mut u = Unsent::default();
    let on = |unix: i64, offset: i64| { let s = crate::clock::Stamp::from_unix(unix, offset); (from..=to).contains(&(s.year, s.month, s.day)) };
    // a day more on both sides, for any time zone
    let unix = |d: Date, more: i64| crate::clock::Stamp::civil(d.0, d.1, d.2, 0, 0, 0).unix + more * 86_400;
    let (a, z) = (unix(from, -1), unix(to, 2));
    // known: not there, there and counted, there and out of the books
    let sql = "SELECT b.at_unix, b.offset_min, b.total, b.status = 'void', s.id IS NOT NULL OR EXISTS (SELECT 1 FROM shop_left_out l WHERE l.tbl = 'sales' AND l.id = b.id),
                      s.deleted_at IS NOT NULL OR s.id IS NULL, s.voided_at, s.status, s.\"paymentStatus\"
                 FROM bills b LEFT JOIN shop_sales s ON s.id = b.id WHERE b.at_unix >= ?1 AND b.at_unix < ?2";
    for (at, offset, total, void, there, gone, counts) in rows(c, sql, [a, z], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?, r.get::<_, bool>(3)?, r.get::<_, bool>(4)?, r.get::<_, bool>(5)?, in_books(r, 6)?))
    })? {
        if !on(at, offset) {
            continue;
        }
        if !there && !void {
            u.bills += 1;
            u.sales += total;
        } else if there && void && !gone && counts {
            u.voids += 1;
            u.voided += total;
        }
    }
    let sql = "SELECT r.at_unix, r.offset_min, r.amount FROM returns r WHERE r.at_unix >= ?1 AND r.at_unix < ?2
                  AND NOT EXISTS (SELECT 1 FROM shop_sales_returns s WHERE s.id = r.id) AND NOT EXISTS (SELECT 1 FROM shop_left_out l WHERE l.tbl = 'sales_returns' AND l.id = r.id)";
    for (at, offset, amount) in rows(c, sql, [a, z], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?)))? {
        if on(at, offset) {
            u.returns += 1;
            u.returned += amount;
        }
    }
    Ok(u)
}

#[cfg(test)]
#[path = "figures_tests.rs"]
mod tests;
