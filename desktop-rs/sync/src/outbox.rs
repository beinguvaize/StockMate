//! The waiting list as the sender sees it (proof b4-outbox, adapted to the contract).
//!
//! * Strict FIFO by `seq`, one row in flight. The row is marked `unconfirmed` on disk
//!   BEFORE its request leaves (write-ahead), so a crash or a lost answer can never be
//!   shown as "not saved": the same row, with the same id, is simply sent again.
//! * Its id is the idempotency key on the server (sale_id, return_id, shift_id, client id;
//!   a void is keyed by its bill's id).
//! * A row the server REFUSED is set aside (`refused`, payload kept, reason kept) and the
//!   rest carry on (contract s2). What belongs to it waits with it and is NOT sent:
//!     - a void or a return of a refused bill,
//!     - a bill naming a customer whose creation was refused, and its void or return.
//!   They stay `waiting` (counted as waiting) until the owner has the refused row sent
//!   again ([`requeue_refused`]). Later, unrelated bills are never blocked by a refusal.
//!   A bill that is merely UNCONFIRMED does hold everything behind it (it is the oldest
//!   owed row, so it is sent again first).
//! * A shift close the server answered as provisional is sent again once nothing else
//!   is owed (contract s8), at most once per round. A shift with a refused bill stays
//!   provisional (the server will never have that bill) until the owner has the refused
//!   bill sent again; it is not re-sent in a loop meanwhile.

use bookledger_store::sending::HELD;
use rusqlite::{params, Connection, OptionalExtension};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OutRow {
    pub seq: i64,
    pub op_id: String,
    pub kind: String,
    pub ref_id: String,
    pub payload: String,
    pub state: String,
    pub attempts: i64,
}

fn row(r: &rusqlite::Row) -> rusqlite::Result<OutRow> {
    Ok(OutRow { seq: r.get(0)?, op_id: r.get(1)?, kind: r.get(2)?, ref_id: r.get(3)?, payload: r.get(4)?, state: r.get(5)?, attempts: r.get(6)? })
}

fn next_sql() -> String {
    format!("SELECT o.seq, o.op_id, o.kind, o.ref_id, o.payload, o.state, o.attempts FROM outbox o WHERE o.state IN ('waiting','unconfirmed') AND NOT {HELD} ORDER BY o.seq LIMIT 1")
}

/// The oldest row still owed to the server, skipping rows held by a refusal.
pub fn next(c: &Connection) -> rusqlite::Result<Option<OutRow>> {
    c.query_row(
        &next_sql(),
        [],
        row,
    )
    .optional()
}

/// Rows held behind a refused row (not sent until the owner acts).
pub fn held_count(c: &Connection) -> rusqlite::Result<i64> {
    c.query_row(&format!("SELECT COUNT(*) FROM outbox o WHERE o.state IN ('waiting','unconfirmed') AND {HELD}"), [], |r| r.get(0))
}

/// Write-ahead: from here on the row may be on the server.
pub fn mark_sending(c: &Connection, seq: i64) -> rusqlite::Result<()> {
    c.execute("UPDATE outbox SET state = 'unconfirmed', attempts = attempts + 1 WHERE seq = ?1", [seq])?;
    Ok(())
}

/// Confirmed (or already there). `recheck`: a provisional shift close.
pub fn mark_confirmed(c: &Connection, seq: i64, answer: &str, now: i64, recheck: bool) -> rusqlite::Result<()> {
    c.execute(
        "UPDATE outbox SET state = 'sent', result = ?2, code = NULL, last_error = NULL, done_unix = ?3, recheck = ?4 WHERE seq = ?1",
        params![seq, answer, now, recheck as i64],
    )?;
    Ok(())
}

/// The server said no: kept, with its code and its own words.
pub fn mark_refused(c: &Connection, seq: i64, code: &str, message: &str, answer: &str, now: i64) -> rusqlite::Result<()> {
    c.execute(
        "UPDATE outbox SET state = 'refused', code = ?2, last_error = ?3, result = ?4, done_unix = ?5 WHERE seq = ?1",
        params![seq, code, message, answer, now],
    )?;
    Ok(())
}

/// Provably not sent this time. A row that went out before (attempts > 1) may still be
/// on the server, so it stays unconfirmed.
pub fn mark_not_sent(c: &Connection, seq: i64, why: &str) -> rusqlite::Result<()> {
    c.execute(
        // `attempts` counts sends that may have reached the server; this one did not.
        "UPDATE outbox SET state = CASE WHEN attempts - 1 >= 1 THEN 'unconfirmed' ELSE 'waiting' END,
                           attempts = MAX(attempts - 1, 0), last_error = ?2 WHERE seq = ?1",
        params![seq, why],
    )?;
    Ok(())
}

/// The answer was lost or the server was busy: stays unconfirmed, reason kept.
pub fn note_error(c: &Connection, seq: i64, why: &str) -> rusqlite::Result<()> {
    c.execute("UPDATE outbox SET last_error = ?2 WHERE seq = ?1", params![seq, why])?;
    Ok(())
}

/// The owner asks for refused rows to be sent again (all, or one). The server closes the
/// refusal by itself if the row is then accepted (contract s6).
pub fn requeue_refused(c: &Connection, seq: Option<i64>) -> rusqlite::Result<usize> {
    match seq {
        Some(s) => c.execute("UPDATE outbox SET state = 'waiting', code = NULL WHERE seq = ?1 AND state = 'refused'", [s]),
        None => c.execute("UPDATE outbox SET state = 'waiting', code = NULL WHERE state = 'refused'", []),
    }
}

/// `+`: not through the index on `state`, which holds nearly every entry as sent.
const RECHECKS: &str = "SELECT seq, op_id, kind, ref_id, payload, state, attempts FROM outbox o WHERE o.recheck = 1 AND +o.state = 'sent'
           AND NOT EXISTS (SELECT 1 FROM bills b JOIN outbox s ON s.op_id = b.id AND s.kind = 'sale' WHERE b.shift_id = o.ref_id AND s.state <> 'sent')
         ORDER BY o.seq";

/// Shift closes answered as provisional, to send again now that nothing else is owed.
pub fn rechecks(c: &Connection) -> rusqlite::Result<Vec<OutRow>> {
    let owed: i64 = c.query_row(&format!("SELECT COUNT(*) FROM outbox o WHERE o.state IN ('waiting','unconfirmed') AND NOT {HELD}"), [], |r| r.get(0))?;
    if owed > 0 {
        return Ok(vec![]);
    }
    let mut st = c.prepare(RECHECKS)?;
    let v = st.query_map([], row)?.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(v)
}

/// (waiting, unconfirmed, refused, sent) over every kind.
pub fn counts(c: &Connection) -> rusqlite::Result<(i64, i64, i64, i64)> {
    c.query_row(
        "SELECT COALESCE(SUM(state='waiting'),0), COALESCE(SUM(state='unconfirmed'),0), COALESCE(SUM(state='refused'),0), COALESCE(SUM(state='sent'),0) FROM outbox",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bill::{Bill, Line, TaxMode, MILLI};
    use crate::clock::Stamp;
    use crate::store::{MemoryStore, Method, Shift, TillStore};

    /// The index on `state` finds the few that wait. To find what is sent it is the slow way: that
    /// is nearly every entry, one by one.
    #[test]
    fn the_sent_entries_are_not_looked_up_one_by_one() {
        let s = MemoryStore::sample();
        let plan = |sql: &str| {
            let mut st = s.conn().prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
            let rows = st.query_map([], |r| r.get::<_, String>(3)).unwrap().map(Result::unwrap).collect::<Vec<_>>();
            rows.join("; ")
        };
        let p = plan(RECHECKS);
        assert!(p.contains("outbox_recheck") && !p.contains("outbox_state"), "{p}");
        let p = plan(&crate::pull::STOCK.replace("?1", "NULL"));
        assert!(p.contains("outbox") && !p.contains("SEARCH o USING INDEX outbox_state"), "{p}");
        let p = plan(&next_sql());
        assert!(p.contains("SEARCH o USING INDEX outbox_state"), "{p}");
    }

    fn at() -> Stamp {
        Stamp::civil(2026, 12, 12, 9, 2, 330)
    }

    #[test]
    fn a_refusal_holds_only_what_belongs_to_it() {
        let mut s = MemoryStore::sample();
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(), opening_cash: 0, count_skipped: false }).unwrap();
        let p = s.search_products("sugar 1", 1).0.remove(0);
        let l = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
        let sell = |s: &mut crate::store::SqlStore| {
            let b = Bill { lines: vec![l.clone()], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
            s.save_bill(at(), b, vec![(Method::Cash, 4_600)], 0).unwrap()
        };
        let a = sell(&mut s);
        let b = sell(&mut s);
        s.save_return(at(), &a.id, &[MILLI], Method::Cash).unwrap();
        let c = s.conn();
        // shift_open goes first, then bill a
        let first = next(c).unwrap().unwrap();
        assert_eq!(first.kind, "shift_open");
        mark_sending(c, first.seq).unwrap();
        mark_confirmed(c, first.seq, "{}", 1, false).unwrap();
        let ra = next(c).unwrap().unwrap();
        assert_eq!(ra.op_id, a.id);
        mark_sending(c, ra.seq).unwrap();
        // the answer was lost: still the oldest owed row, sent again before anything else
        note_error(c, ra.seq, "lost").unwrap();
        assert_eq!(next(c).unwrap().unwrap().seq, ra.seq);
        mark_refused(c, ra.seq, "BILL_NO_TAKEN", "BILL_NO_TAKEN: taken", "{}", 2).unwrap();
        // bill b goes on; a's return waits with a
        let rb = next(c).unwrap().unwrap();
        assert_eq!(rb.op_id, b.id);
        mark_sending(c, rb.seq).unwrap();
        mark_confirmed(c, rb.seq, "{}", 3, false).unwrap();
        assert_eq!(next(c).unwrap(), None, "the return of a refused bill is not sent");
        assert_eq!(held_count(c).unwrap(), 1);
        let w = s.waiting();
        assert_eq!((w.refused, w.problem_code.as_str(), w.problem_number.as_str()), (1, "BILL_NO_TAKEN", a.number.as_str()));
        assert_eq!(s.refused()[0].message, "BILL_NO_TAKEN: taken");
        // the owner sends it again: the bill first, then its return
        let c = s.conn();
        assert_eq!(requeue_refused(c, None).unwrap(), 1);
        assert_eq!(next(c).unwrap().unwrap().op_id, a.id);
    }

    /// The bill of a refused customer waits; a return on it must not go ahead of it, or the
    /// server refuses the return too.
    #[test]
    fn a_return_waits_with_the_bill_of_a_refused_customer() {
        let mut s = MemoryStore::sample();
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(), opening_cash: 0, count_skipped: false }).unwrap();
        let who = s.add_customer("Rahim", "9800000000", "", at()).unwrap();
        let p = s.search_products("sugar 1", 1).0.remove(0);
        let l = Line { product_id: p.id, name: p.name, code: p.code, qty: MILLI, loose: false, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
        let b = Bill { lines: vec![l], discount: 0, customer_id: Some(who.id), mode: TaxMode::Inclusive };
        let b = s.save_bill(at(), b, vec![(Method::Cash, 4_600)], 0).unwrap();
        s.save_return(at(), &b.id, &[MILLI], Method::Credit).unwrap();
        let c = s.conn();
        for kind in ["shift_open", "customer"] {
            let r = next(c).unwrap().unwrap();
            assert_eq!(r.kind, kind);
            mark_sending(c, r.seq).unwrap();
            if kind == "customer" {
                mark_refused(c, r.seq, "SERVER_REFUSED", "no", "{}", 2).unwrap();
            } else {
                mark_confirmed(c, r.seq, "{}", 1, false).unwrap();
            }
        }
        assert_eq!(next(c).unwrap(), None);
        assert_eq!(held_count(c).unwrap(), 2);
        requeue_refused(c, None).unwrap();
        for kind in ["customer", "sale", "return"] {
            let r = next(c).unwrap().unwrap();
            assert_eq!(r.kind, kind);
            mark_confirmed(c, r.seq, "{}", 3, false).unwrap();
        }
    }

    #[test]
    fn never_left_goes_back_to_waiting_unless_sent_before() {
        let mut s = MemoryStore::sample();
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: at(), opening_cash: 0, count_skipped: false }).unwrap();
        let c = s.conn();
        let r = next(c).unwrap().unwrap();
        mark_sending(c, r.seq).unwrap();
        mark_not_sent(c, r.seq, "could not connect").unwrap();
        let r2 = next(c).unwrap().unwrap();
        assert_eq!((r2.state.as_str(), r2.attempts), ("waiting", 0));
        // went out once (answer lost), then a connect failure: may be on the server
        mark_sending(c, r.seq).unwrap();
        note_error(c, r.seq, "lost").unwrap();
        mark_sending(c, r.seq).unwrap();
        mark_not_sent(c, r.seq, "could not connect").unwrap();
        assert_eq!(next(c).unwrap().unwrap().state, "unconfirmed");
    }
}
