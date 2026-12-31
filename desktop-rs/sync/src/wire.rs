//! What goes over the wire: the request bodies of the till server contract
//! (docs/till-server-contract.md on feat/till-server-groundwork), built from the rows
//! stored on this PC at the moment of sending, and the decimal / time helpers.
//!
//! Money and quantities are sent as decimal STRINGS (contract section 1: "strings are
//! safer for exact paise"), worked out from the integers in the store. Nothing here
//! uses floating point.
//!
//! | waiting-list kind | call (contract section)                 |
//! |-------------------|-----------------------------------------|
//! | customer          | POST /rest/v1/clients (s3: normal insert, own id, before its first bill) |
//! | shift_open        | rpc till_shift_open (s8)                 |
//! | sale              | rpc till_process_sale (s6)               |
//! | void              | rpc till_void_sale (s7)                  |
//! | return            | rpc till_process_return (s7)             |
//! | shift_close       | rpc till_shift_close (s8)                |

use crate::bill::format_qty;
use crate::outbox::OutRow;
use rusqlite::{params, Connection, OptionalExtension};

/// The request for one waiting-list row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Call {
    Rpc { func: &'static str, body: String },
    /// PostgREST insert that ignores a row whose id is already there (idempotent).
    Insert { table: &'static str, body: String },
}

impl Call {
    pub fn body(&self) -> &str {
        match self {
            Call::Rpc { body, .. } | Call::Insert { body, .. } => body,
        }
    }
}

/// What this till is on the server.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Link {
    pub tenant_id: String,
    pub device_id: String,
}

// ---------------------------------------------------------------------------- helpers

/// JSON string literal.
pub fn js(s: &str) -> String {
    serde_json::Value::String(s.to_string()).to_string()
}

/// Minor units (paise) -> "215.20", "-0.05".
pub fn money(minor: i64) -> String {
    let sign = if minor < 0 { "-" } else { "" };
    let v = minor.unsigned_abs();
    format!("{sign}{}.{:02}", v / 100, v % 100)
}

/// Thousandths -> "2", "0.75".
pub fn qty(milli: i64) -> String {
    format_qty(milli)
}

/// Basis points -> a JSON number: 500 -> 5, 1250 -> 12.5, 25 -> 0.25.
pub fn rate_bp(bp: u32) -> String {
    let (w, f) = (bp / 100, bp % 100);
    if f == 0 {
        format!("{w}")
    } else {
        format!("{w}.{}", format!("{f:02}").trim_end_matches('0'))
    }
}

/// Instant + its UTC offset -> "2026-12-12T10:41:07+05:30".
pub fn iso(unix: i64, offset_min: i64) -> String {
    let local = crate::clock::Stamp::from_unix(unix, offset_min);
    let secs = (unix + offset_min * 60).rem_euclid(60);
    let sign = if offset_min < 0 { '-' } else { '+' };
    let o = offset_min.abs();
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}{sign}{:02}:{:02}", local.year, local.month, local.day, local.hour, local.minute, secs, o / 60, o % 60)
}

/// A decimal (JSON number or string) scaled by 10^scale and rounded half away from
/// zero: ("341.425", 2) -> 34143. None if it is not a decimal.
pub fn scaled_str(text: &str, scale: u32) -> Option<i64> {
    let t = text.trim();
    let (neg, t) = match t.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, t.strip_prefix('+').unwrap_or(t)),
    };
    // exponent form (serde_json prints 1e-7 for tiny floats)
    let (mant, exp) = match t.split_once(['e', 'E']) {
        Some((m, e)) => (m, e.parse::<i32>().ok()?),
        None => (t, 0),
    };
    let (w, f) = mant.split_once('.').unwrap_or((mant, ""));
    if (w.is_empty() && f.is_empty()) || !w.chars().all(|c| c.is_ascii_digit()) || !f.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    // value = D × 10^(exp − len(f)); result = value × 10^scale, rounded half away.
    let all = format!("{w}{f}");
    let all = all.trim_start_matches('0');
    if all.len() > 36 {
        return None;
    }
    let d: i128 = if all.is_empty() { 0 } else { all.parse().ok()? };
    let p = scale as i32 + exp - f.len() as i32;
    let v: i128 = if p >= 0 {
        d.checked_mul(10i128.checked_pow(p as u32)?)?
    } else if -p > 38 {
        0
    } else {
        let div = 10i128.pow((-p) as u32);
        let (q, r) = (d / div, d % div);
        q + if 2 * r >= div { 1 } else { 0 }
    };
    let v = if neg { -v } else { v };
    i64::try_from(v).ok()
}

/// A JSON value (number or string) as a scaled integer.
pub fn scaled(v: &serde_json::Value, scale: u32) -> Option<i64> {
    match v {
        serde_json::Value::Number(n) => scaled_str(&n.to_string(), scale),
        serde_json::Value::String(s) => scaled_str(s, scale),
        _ => None,
    }
}

/// "2026-12-12T05:11:00Z", "2026-12-12T05:11:00.123456+00:00", "2026-12-12 05:11:00+05:30"
/// -> unix seconds. None if it is not that shape.
pub fn parse_ts(s: &str) -> Option<i64> {
    let s = s.trim();
    let b = s.as_bytes();
    if b.len() < 19 {
        return None;
    }
    let n = |a: usize, z: usize| -> Option<i64> { s.get(a..z)?.parse().ok() };
    let (y, mo, d, h, mi, se) = (n(0, 4)?, n(5, 7)?, n(8, 10)?, n(11, 13)?, n(14, 16)?, n(17, 19)?);
    let mut rest = &s[19..];
    if let Some(r) = rest.strip_prefix('.') {
        let k = r.find(|c: char| !c.is_ascii_digit()).unwrap_or(r.len());
        rest = &r[k..];
    }
    let off_min: i64 = if rest.is_empty() || rest == "Z" || rest == "z" {
        0
    } else {
        let sign = match rest.as_bytes()[0] {
            b'+' => 1,
            b'-' => -1,
            _ => return None,
        };
        let r = &rest[1..];
        let (oh, om) = match r.split_once(':') {
            Some((a, b)) => (a.parse::<i64>().ok()?, b.parse::<i64>().ok()?),
            None if r.len() == 4 => (r[..2].parse().ok()?, r[2..].parse().ok()?),
            None => (r.parse().ok()?, 0),
        };
        sign * (oh * 60 + om)
    };
    let local = crate::clock::Stamp::civil(y as i32, mo as u32, d as u32, h as u32, mi as u32, 0).unix;
    Some(local + se - off_min * 60)
}

// ---------------------------------------------------------------------------- bodies

fn method_code(m: &str) -> &'static str {
    match m {
        "upi" => "UPI",
        "card" => "CARD",
        "credit" => "CREDIT",
        _ => "CASH",
    }
}

fn e(e: rusqlite::Error) -> String {
    format!("reading the bill from this PC: {e}")
}

/// The request for a waiting-list row. Err = this PC cannot build it (a local fault,
/// shown as it is; the row stays on the list).
pub fn call_for(conn: &Connection, link: &Link, row: &OutRow) -> Result<Call, String> {
    let OutRow { op_id, ref_id, payload, .. } = row;
    // a repeat (outbox.rs): the same text again. A till that did not keep it wrote it without the later keys
    let again = row.state == "unconfirmed";
    if let (true, "sale" | "return", Some(body)) = (again, row.kind.as_str(), &row.result) {
        return Ok(Call::Rpc { func: if row.kind == "sale" { "till_process_sale" } else { "till_process_return" }, body: body.clone() });
    }
    match row.kind.as_str() {
        "sale" => sale(conn, link, op_id, !again),
        "void" => {
            let reason: Option<String> = conn.query_row("SELECT void_reason FROM bills WHERE id = ?1", [ref_id], |r| r.get(0)).optional().map_err(e)?.flatten();
            Ok(Call::Rpc { func: "till_void_sale", body: format!("{{\"p_sale_id\":{},\"p_reason\":{}}}", js(ref_id), reason.as_deref().map(js).unwrap_or_else(|| "null".into())) })
        }
        "return" => ret(conn, link, op_id, !again),
        "shift_open" => shift_open(conn, link, ref_id),
        "shift_close" => shift_close(conn, ref_id),
        "customer" => customer(link, payload),
        other => Err(format!("unknown waiting-list kind {other}")),
    }
}

/// `all`: with the keys that came later (`tax_mode`).
fn sale(conn: &Connection, link: &Link, id: &str, all: bool) -> Result<Call, String> {
    let (number, at, off, cust, shift, discount, total, change, way): (String, i64, i64, Option<i64>, String, i64, i64, i64, String) = conn
        .query_row("SELECT number, at_unix, offset_min, customer_id, shift_id, discount, total, change_given, tax_mode FROM bills WHERE id = ?1", [id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?))
        })
        .map_err(e)?;
    let cust_uid: Option<String> = match cust {
        Some(c) => conn.query_row("SELECT uid FROM customers WHERE id = ?1", [c], |r| r.get(0)).optional().map_err(e)?,
        None => None,
    };
    let mut lines = Vec::new();
    {
        let mut st = conn
            .prepare_cached(
                "SELECT COALESCE(l.product_sid, p.server_id), l.qty_milli, l.rate, l.tax_bp, l.name, l.line_no
                   FROM bill_lines l LEFT JOIN products p ON p.id = l.product_id WHERE l.bill_id = ?1 ORDER BY l.line_no",
            )
            .map_err(e)?;
        let rows = st.query_map([id], |r| Ok((r.get::<_, Option<String>>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?, r.get::<_, i64>(3)?, r.get::<_, String>(4)?, r.get::<_, i64>(5)?))).map_err(e)?;
        for row in rows {
            let (sid, q, rate, bp, name, n) = row.map_err(e)?;
            let sid = sid.ok_or_else(|| format!("line {} of bill {number} has no server product id (a sample product?)", n + 1))?;
            lines.push(format!(
                "{{\"product_id\":{},\"qty\":{},\"unit_price\":{},\"gst_rate\":{},\"name\":{}}}",
                js(&sid),
                js(&qty(q)),
                js(&money(rate)),
                rate_bp(bp as u32),
                js(&name)
            ));
        }
    }
    let mut pays = Vec::new();
    let mut cash = 0i64;
    {
        let mut st = conn.prepare_cached("SELECT method, amount FROM bill_payments WHERE bill_id = ?1 ORDER BY n").map_err(e)?;
        let rows = st.query_map([id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))).map_err(e)?;
        for row in rows {
            let (m, a) = row.map_err(e)?;
            if m == "cash" {
                cash += a;
            }
            pays.push(format!("{{\"method\":\"{}\",\"amount\":{}}}", method_code(&m), js(&money(a))));
        }
    }
    let tendered = if cash > 0 { format!(",\"cash_tendered\":{}", js(&money(cash + change))) } else { String::new() };
    // `offline: true` always: the till saves every bill before any server answer (design
    // decision 4), so every bill is "made with no server answer" (contract s6).
    let body = format!(
        "{{\"p_bill\":{{\"sale_id\":{},\"device_id\":{},\"bill_no\":{},\"billed_at\":{},\"offline\":true,\"customer_id\":{},\"shift_id\":{},\"lines\":[{}],\"bill_discount\":{},\"payments\":[{}]{tendered},\"client_total\":{}{}}}}}",
        js(id),
        js(&link.device_id),
        js(&number),
        js(&iso(at, off)),
        cust_uid.as_deref().map(js).unwrap_or_else(|| "null".into()),
        js(&shift),
        lines.join(","),
        js(&money(discount)),
        pays.join(","),
        js(&money(total)),
        if all { format!(",\"tax_mode\":{}", js(&way)) } else { String::new() }
    );
    Ok(Call::Rpc { func: "till_process_sale", body })
}

/// `all`: with the keys that came later (`line_no`, `bill_no`, `refund_method`, `device_id`, `shift_id`, `tax_mode`).
fn ret(conn: &Connection, link: &Link, id: &str, all: bool) -> Result<Call, String> {
    let (bill_id, at, off, amount, method, bill_no, shift, way): (String, i64, i64, i64, String, String, String, String) = conn
        .query_row(
            "SELECT r.bill_id, r.at_unix, r.offset_min, r.amount, r.method, b.number, r.shift_id, b.tax_mode FROM returns r JOIN bills b ON b.id = r.bill_id WHERE r.id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?)),
        )
        .map_err(e)?;
    let mut lines = Vec::new();
    let mut st = conn
        .prepare_cached(
            "SELECT COALESCE(bl.product_sid, p.server_id), rl.qty_milli, rl.line_no
               FROM return_lines rl
               JOIN returns r ON r.id = rl.return_id
               JOIN bill_lines bl ON bl.bill_id = r.bill_id AND bl.line_no = rl.line_no
               LEFT JOIN products p ON p.id = bl.product_id
              WHERE rl.return_id = ?1 ORDER BY rl.line_no",
        )
        .map_err(e)?;
    let rows = st.query_map([id], |r| Ok((r.get::<_, Option<String>>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?))).map_err(e)?;
    for row in rows {
        let (sid, q, n) = row.map_err(e)?;
        let sid = sid.ok_or_else(|| format!("return line {} has no server product id", n + 1))?;
        // line_no: the bill's line, from 1 in the order they were sent. With bill_no, refund_method,
        // device_id, shift_id and tax_mode it is not read by the server yet (contract, section 7); a refused return is kept for the owner as sent.
        let line_no = if all { format!(",\"line_no\":{}", n + 1) } else { String::new() };
        lines.push(format!("{{\"product_id\":{},\"qty\":{}{line_no}}}", js(&sid), js(&qty(q))));
    }
    // tax_mode: the bill's, not the shop's of today
    let more = if all { format!(",\"bill_no\":{},\"refund_method\":\"{}\",\"device_id\":{},\"shift_id\":{},\"tax_mode\":{}", js(&bill_no), method_code(&method), js(&link.device_id), js(&shift), js(&way)) } else { String::new() };
    let body = format!(
        "{{\"p_return\":{{\"return_id\":{},\"sale_id\":{},\"returned_at\":{},\"reason\":null,\"lines\":[{}],\"client_total\":{}{more}}}}}",
        js(id),
        js(&bill_id),
        js(&iso(at, off)),
        lines.join(","),
        js(&money(amount))
    );
    Ok(Call::Rpc { func: "till_process_return", body })
}

fn shift_open(conn: &Connection, link: &Link, shift_id: &str) -> Result<Call, String> {
    let (at, off, cash): (i64, i64, i64) = conn.query_row("SELECT opened_unix, offset_min, opening_cash FROM shifts WHERE id = ?1", [shift_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).map_err(e)?;
    // cashier_id is left out: the till's cashiers are local PIN users, not logins of the
    // shop; the server then books by the signed-in login (contract s6, s8).
    let body = format!(
        "{{\"p_shift\":{{\"shift_id\":{},\"device_id\":{},\"opened_at\":{},\"opening_cash\":{}}}}}",
        js(shift_id),
        js(&link.device_id),
        js(&iso(at, off)),
        js(&money(cash))
    );
    Ok(Call::Rpc { func: "till_shift_open", body })
}

fn shift_close(conn: &Connection, shift_id: &str) -> Result<Call, String> {
    let (at, off, counted, expected, note): (Option<i64>, i64, Option<i64>, Option<i64>, Option<String>) = conn
        .query_row("SELECT closed_unix, offset_min, counted_cash, expected_cash, note FROM shifts WHERE id = ?1", [shift_id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        })
        .map_err(e)?;
    let at = at.ok_or("the shift is not closed on this PC")?;
    let by = |m: &str| -> Result<i64, String> {
        conn.query_row(
            "SELECT COALESCE((SELECT SUM(p.amount) FROM bill_payments p JOIN bills b ON b.id = p.bill_id WHERE b.shift_id = ?1 AND b.status = 'saved' AND p.method = ?2), 0)
                  - COALESCE((SELECT SUM(r.amount) FROM returns r WHERE r.shift_id = ?1 AND r.method = ?2), 0)",
            params![shift_id, m],
            |r| r.get(0),
        )
        .map_err(e)
    };
    let (upi, card) = (by("upi")?, by("card")?);
    let bills: i64 = conn.query_row("SELECT COUNT(*) FROM bills WHERE shift_id = ?1", [shift_id], |r| r.get(0)).map_err(e)?;
    // The till counts only the cash drawer; UPI and card are taken as expected.
    let body = format!(
        "{{\"p_shift\":{{\"shift_id\":{},\"closed_at\":{},\"counted\":{{\"CASH\":{},\"UPI\":{},\"CARD\":{}}},\"expected\":{{\"CASH\":{},\"UPI\":{},\"CARD\":{}}},\"bills_on_till\":{bills},\"note\":{}}}}}",
        js(shift_id),
        js(&iso(at, off)),
        js(&money(counted.unwrap_or(0))),
        js(&money(upi)),
        js(&money(card)),
        js(&money(expected.unwrap_or(0))),
        js(&money(upi)),
        js(&money(card)),
        js(note.as_deref().unwrap_or(""))
    );
    Ok(Call::Rpc { func: "till_shift_close", body })
}

fn customer(link: &Link, payload: &str) -> Result<Call, String> {
    let v: serde_json::Value = serde_json::from_str(payload).map_err(|x| format!("customer on this PC is unreadable: {x}"))?;
    let s = |k: &str| v[k].as_str().unwrap_or("").to_string();
    let gstin = s("gstin");
    let phone = s("phone");
    let body = format!(
        "{{\"id\":{},\"tenant_id\":{},\"name\":{},\"phone\":{},\"gstin\":{}}}",
        js(&s("id")),
        js(&link.tenant_id),
        js(&s("name")),
        if phone.is_empty() { "null".into() } else { js(&phone) },
        if gstin.is_empty() { "null".into() } else { js(&gstin) }
    );
    Ok(Call::Insert { table: "clients", body })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decimals_without_floats() {
        assert_eq!(money(21_520), "215.20");
        assert_eq!(money(-5), "-0.05");
        assert_eq!(qty(750), "0.75");
        assert_eq!(rate_bp(500), "5");
        assert_eq!(rate_bp(1250), "12.5");
        assert_eq!(rate_bp(25), "0.25");
        assert_eq!(scaled_str("341.425", 2), Some(34_143));
        assert_eq!(scaled_str("-0.005", 2), Some(-1));
        assert_eq!(scaled_str("62", 2), Some(6_200));
        assert_eq!(scaled_str("0.750", 3), Some(750));
        assert_eq!(scaled_str("12.5", 2), Some(1_250));
        assert_eq!(scaled_str("1e-7", 2), Some(0));
        assert_eq!(scaled_str("1.5e2", 2), Some(15_000));
        assert_eq!(scaled_str("x", 2), None);
        assert_eq!(scaled_str("", 2), None);
        assert_eq!(scaled(&serde_json::json!(215.2), 2), Some(21_520));
        assert_eq!(scaled(&serde_json::json!("0.945"), 2), Some(95));
        assert_eq!(scaled(&serde_json::json!(1.005), 2), Some(101), "the text 1.005, not the float");
    }

    #[test]
    fn times_round_trip() {
        let t = crate::clock::Stamp::civil(2026, 12, 12, 10, 41, 330).unix + 7;
        assert_eq!(iso(t, 330), "2026-12-12T10:41:07+05:30");
        assert_eq!(parse_ts("2026-12-12T10:41:07+05:30"), Some(t));
        assert_eq!(parse_ts("2026-12-12T05:11:07Z"), Some(t));
        assert_eq!(parse_ts("2026-12-12 05:11:07.123456+00:00"), Some(t));
        assert_eq!(parse_ts("2026-12-12T05:11:07.5+0000"), Some(t));
        assert_eq!(parse_ts("nope"), None);
        assert_eq!(js("a\"b"), "\"a\\\"b\"");
    }
}
