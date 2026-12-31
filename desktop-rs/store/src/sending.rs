//! The waiting list as the sync centre shows it: what waits, what the server refused, what went today.
//! Reads only; the sender (`sync/src/outbox.rs`) is the one that changes it.

use crate::clock::Stamp;
use crate::store::{SendState, SqlStore};
use rusqlite::{params, Connection};

/// Rows that wait with a refused one and are not sent: a void or a return of a refused bill, whatever
/// stands on a bill whose customer was refused, and a return in a shift whose opening was refused: it
/// names the shift, and the server may look for it (`o` is the outbox row).
pub const HELD: &str = "(
    (o.kind IN ('void','return') AND EXISTS (SELECT 1 FROM outbox s WHERE s.op_id = o.ref_id AND s.kind = 'sale' AND s.state = 'refused'))
 OR (o.kind IN ('sale','void','return') AND EXISTS (SELECT 1 FROM bills b JOIN customers c ON c.id = b.customer_id
                                  JOIN outbox k ON k.op_id = c.uid AND k.kind = 'customer'
                                  JOIN outbox s ON s.op_id = b.id AND s.kind = 'sale'
                                 WHERE b.id = o.ref_id AND k.state = 'refused' AND s.state <> 'sent'))
 OR (o.kind = 'return' AND EXISTS (SELECT 1 FROM returns r JOIN outbox k ON k.ref_id = r.shift_id AND k.kind = 'shift_open'
                                    WHERE r.id = o.op_id AND k.state = 'refused')))";

/// What the server booked of a return that it has, in paise, as its answer said it. NULL: any other row, or an
/// answer without the figure or with something that is no amount there: below zero, or no number (SQLite reads a word as 0).
const BOOKED: &str = "CASE WHEN o.kind = 'return' AND o.state = 'sent' AND json_valid(o.result) THEN
  CASE WHEN json_type(o.result, '$.total_amount') IN ('integer','real') AND json_extract(o.result, '$.total_amount') >= 0
         OR json_type(o.result, '$.total_amount') = 'text' AND json_extract(o.result, '$.total_amount') GLOB '[0-9]*'
            AND json_extract(o.result, '$.total_amount') NOT GLOB '*[^0-9.]*' AND json_extract(o.result, '$.total_amount') NOT GLOB '*.*.*'
       THEN CAST(ROUND(json_extract(o.result, '$.total_amount') * 100) AS INTEGER) END END";

/// A return for which this till gave over Rs 1 more than the server booked: the bill had less left (contract
/// s7). Less than that is a rounding.
fn cut() -> String {
    format!("COALESCE(r.amount - ({BOOKED}) > 100, 0)")
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SendTab {
    /// Not confirmed by the server yet, in the order it is sent.
    #[default]
    Waiting = 0,
    Refused = 1,
    /// Sent since midnight, newest first. Before them the returns of the last five days of which less was booked
    /// than was given.
    Sent = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SendKind {
    Bill = 0,
    Void = 1,
    Return = 2,
    ShiftOpen = 3,
    ShiftClose = 4,
    Customer = 5,
}

/// One entry of the waiting list.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SendRow {
    pub seq: i64,
    pub kind: SendKind,
    /// The bill's or the return's ("" = it has none).
    pub number: String,
    /// The bill that a return is for.
    pub of_bill: String,
    /// "" = walk-in, or no customer belongs to it.
    pub customer: String,
    /// Who made it ("" = not known).
    pub by: String,
    pub made: Stamp,
    /// Bills, voids and returns.
    pub amount: Option<i64>,
    /// Of a return: what the server booked, when `amount` is over Rs 1 more.
    pub booked: Option<i64>,
    /// A return that was kept as credit, not paid out.
    pub credit: bool,
    pub state: SendState,
    /// Waits for a refused one, or how many wait for this refused one.
    pub held: bool,
    pub holds: i64,
    /// Of a refusal: the server's code and its own words.
    pub code: String,
    pub message: String,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SendFigures {
    pub waiting: i64,
    pub refused: i64,
    pub sent: i64,
    pub last_sent_unix: Option<i64>,
    /// When the shop's products and customers were last read to the end.
    pub last_read_unix: Option<i64>,
    pub products: i64,
    pub customers: i64,
}

/// The setting that holds [`SendFigures::last_read_unix`].
pub const LAST_READ: &str = "last_read_unix";

fn kind(s: &str) -> SendKind {
    match s {
        "void" => SendKind::Void,
        "return" => SendKind::Return,
        "shift_open" => SendKind::ShiftOpen,
        "shift_close" => SendKind::ShiftClose,
        "customer" => SendKind::Customer,
        _ => SendKind::Bill,
    }
}

/// A return of which less was booked stays on the list of today for five days, today is one of them: the shift
/// may close right after the answer, and nobody has looked. Not longer: the page must not get slower with
/// every bill.
const STAYS: i64 = 4 * 86_400;

/// `midnight`: when today began on the shop's clock.
pub(crate) fn figures(c: &Connection, midnight: i64) -> rusqlite::Result<SendFigures> {
    let cut = cut();
    c.query_row(
        // each by itself, so that each goes through an index (version 9)
        &format!("SELECT (SELECT COUNT(*) FROM outbox WHERE state IN ('waiting','unconfirmed')), (SELECT COUNT(*) FROM outbox WHERE state = 'refused'),
                (SELECT COUNT(*) FROM outbox WHERE state = 'sent' AND done_unix >= ?1)
                  + (SELECT COUNT(*) FROM outbox o CROSS JOIN returns r ON r.id = o.op_id
                      WHERE o.state = 'sent' AND o.done_unix >= ?3 AND o.done_unix < ?1 AND o.kind = 'return' AND {cut}),
                (SELECT MAX(done_unix) FROM outbox WHERE state = 'sent'),
                (SELECT CAST(value AS INTEGER) FROM settings WHERE key = ?2),
                (SELECT COUNT(*) FROM products WHERE deleted = 0), (SELECT COUNT(*) FROM customers WHERE deleted = 0)"),
        params![midnight, LAST_READ, midnight - STAYS],
        |r| {
            Ok(SendFigures { waiting: r.get(0)?, refused: r.get(1)?, sent: r.get(2)?, last_sent_unix: r.get(3)?, last_read_unix: r.get(4)?, products: r.get(5)?, customers: r.get(6)? })
        },
    )
}

pub(crate) fn list(s: &SqlStore, tab: SendTab, midnight: i64, offset_min: i64, limit: usize) -> rusqlite::Result<Vec<SendRow>> {
    let read = |which: &str, order: &str, from: i64, limit: usize| rows(s, which, order, from, offset_min, limit);
    match tab {
        SendTab::Waiting => read("o.state IN ('waiting','unconfirmed')", "o.seq", midnight, limit),
        SendTab::Refused => read("o.state = 'refused'", "o.seq", midnight, limit),
        SendTab::Sent => {
            let (cut, newest) = (cut(), "o.done_unix DESC, o.seq DESC");
            // first, so that a long day does not push them off the list
            let mut all = read(&format!("o.state = 'sent' AND o.done_unix >= ?1 AND o.kind = 'return' AND {cut}"), newest, midnight - STAYS, limit)?;
            all.extend(read(&format!("o.state = 'sent' AND o.done_unix >= ?1 AND NOT {cut}"), newest, midnight, limit - all.len())?);
            Ok(all)
        }
    }
}

fn rows(s: &SqlStore, which: &str, order: &str, from: i64, offset_min: i64, limit: usize) -> rusqlite::Result<Vec<SendRow>> {
    let cut = cut();
    let mut st = s.conn().prepare_cached(&format!(
        "SELECT o.seq, o.kind, CASE o.kind WHEN 'return' THEN r.number ELSE b.number END, CASE o.kind WHEN 'return' THEN b.number END,
                COALESCE(bc.name, nc.name),
                CASE o.kind WHEN 'sale' THEN b.cashier_id WHEN 'void' THEN b.void_by WHEN 'return' THEN COALESCE(r.cashier_id, rs.cashier_id)
                            WHEN 'shift_open' THEN sh.cashier_id WHEN 'shift_close' THEN sh.closed_by END,
                o.created_unix, CASE o.kind WHEN 'return' THEN r.amount ELSE b.total END, o.state, {HELD},
                CASE WHEN o.state <> 'refused' THEN 0
                     WHEN o.kind = 'sale' THEN (SELECT COUNT(*) FROM outbox w WHERE w.ref_id = o.op_id AND w.kind IN ('void','return') AND w.state IN ('waiting','unconfirmed'))
                     WHEN o.kind = 'customer' THEN (SELECT COUNT(*) FROM outbox w JOIN bills wb ON wb.id = w.ref_id
                                                     WHERE wb.customer_id = nc.id AND w.kind IN ('sale','void','return') AND w.state IN ('waiting','unconfirmed'))
                     WHEN o.kind = 'shift_open' THEN (SELECT COUNT(*) FROM outbox w JOIN returns wr ON wr.id = w.op_id
                                                       WHERE wr.shift_id = o.ref_id AND w.kind = 'return' AND w.state IN ('waiting','unconfirmed'))
                     ELSE 0 END,
                o.code, o.last_error, CASE WHEN {cut} THEN {BOOKED} END, COALESCE(r.method = 'credit', 0)
           FROM outbox o
           LEFT JOIN bills b ON b.id = o.ref_id AND o.kind IN ('sale','void','return')
           LEFT JOIN returns r ON r.id = o.op_id AND o.kind = 'return'
           LEFT JOIN shifts rs ON rs.id = r.shift_id
           LEFT JOIN shifts sh ON sh.id = o.ref_id AND o.kind IN ('shift_open','shift_close')
           LEFT JOIN customers bc ON bc.id = b.customer_id
           LEFT JOIN customers nc ON nc.uid = o.op_id AND o.kind = 'customer'
          WHERE {which} AND ?1 = ?1 ORDER BY {order} LIMIT ?2"
    ))?;
    let text = |r: &rusqlite::Row, i: usize| Ok::<String, rusqlite::Error>(r.get::<_, Option<String>>(i)?.unwrap_or_default());
    let rows = st.query_map(params![from, limit as i64], |r| {
        Ok(SendRow {
            seq: r.get(0)?,
            kind: kind(&r.get::<_, String>(1)?),
            number: text(r, 2)?,
            of_bill: text(r, 3)?,
            customer: text(r, 4)?,
            by: r.get::<_, Option<i64>>(5)?.map(|id| s.cashier_name(id)).unwrap_or_default(),
            made: Stamp::from_unix(r.get(6)?, offset_min),
            amount: r.get(7)?,
            booked: r.get(13)?,
            credit: r.get(14)?,
            state: SendState::parse(&r.get::<_, String>(8)?),
            held: r.get(9)?,
            holds: r.get(10)?,
            code: text(r, 11)?,
            message: text(r, 12)?,
        })
    })?;
    rows.collect()
}

#[cfg(test)]
#[path = "sending_tests.rs"]
mod tests;
