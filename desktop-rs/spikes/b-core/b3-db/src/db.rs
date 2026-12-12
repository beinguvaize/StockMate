//! Local store: products (+FTS5), bills, bill lines, outbox. All money INTEGER paise,
//! quantities INTEGER milli-units, rates INTEGER basis points. No REAL column anywhere.

use crate::gst::{calculate_gst, order_discount_shares, LineIn, TaxMode};
use crate::money::Q;
use rusqlite::{params, Connection, Result};

pub const SCHEMA: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS products (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL,
  barcode     TEXT,
  hsn         TEXT,
  price_paise INTEGER NOT NULL CHECK (typeof(price_paise) = 'integer'),
  tax_bp      INTEGER NOT NULL DEFAULT 0 CHECK (typeof(tax_bp) = 'integer'),
  stock_milli INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS products_barcode ON products(barcode) WHERE barcode IS NOT NULL;
CREATE VIRTUAL TABLE IF NOT EXISTS products_fts USING fts5(
  name, content='products', content_rowid='rowid',
  tokenize = "@TOKENIZER@", prefix = '2 3'
);
-- Mid-word ("infix") search: a second index over the same rows with the trigram
-- tokenizer. Trigrams are made of code points, so it works for any script; queries
-- shorter than 3 code points cannot use it and fall back to a LIKE scan (see search()).
CREATE VIRTUAL TABLE IF NOT EXISTS products_tri USING fts5(
  name, content='products', content_rowid='rowid', tokenize = 'trigram'
);
CREATE TRIGGER IF NOT EXISTS products_ai AFTER INSERT ON products BEGIN
  INSERT INTO products_fts(rowid, name) VALUES (new.rowid, new.name);
  INSERT INTO products_tri(rowid, name) VALUES (new.rowid, new.name);
END;
CREATE TRIGGER IF NOT EXISTS products_ad AFTER DELETE ON products BEGIN
  INSERT INTO products_fts(products_fts, rowid, name) VALUES ('delete', old.rowid, old.name);
  INSERT INTO products_tri(products_tri, rowid, name) VALUES ('delete', old.rowid, old.name);
END;
CREATE TRIGGER IF NOT EXISTS products_au AFTER UPDATE OF name ON products BEGIN
  INSERT INTO products_fts(products_fts, rowid, name) VALUES ('delete', old.rowid, old.name);
  INSERT INTO products_fts(rowid, name) VALUES (new.rowid, new.name);
  INSERT INTO products_tri(products_tri, rowid, name) VALUES ('delete', old.rowid, old.name);
  INSERT INTO products_tri(rowid, name) VALUES (new.rowid, new.name);
END;
CREATE TABLE IF NOT EXISTS bills (
  id                  TEXT PRIMARY KEY,            -- client-made id (UUID), the idempotency key
  device_id           TEXT NOT NULL,
  device_seq          INTEGER NOT NULL,            -- per-device FIFO order
  created_at          TEXT NOT NULL,
  party_state         TEXT NOT NULL DEFAULT '',
  tax_mode            TEXT NOT NULL,
  bill_discount_paise INTEGER NOT NULL DEFAULT 0,
  taxable_paise       INTEGER NOT NULL,
  cgst_paise          INTEGER NOT NULL,
  sgst_paise          INTEGER NOT NULL,
  igst_paise          INTEGER NOT NULL,
  round_off_paise     INTEGER NOT NULL,
  grand_total_paise   INTEGER NOT NULL,
  UNIQUE (device_id, device_seq)
);
CREATE TABLE IF NOT EXISTS bill_lines (
  bill_id          TEXT NOT NULL REFERENCES bills(id),
  line_no          INTEGER NOT NULL,
  product_id       TEXT,
  name             TEXT NOT NULL,
  qty_milli        INTEGER NOT NULL,
  rate_paise       INTEGER NOT NULL,
  disc_share_paise INTEGER NOT NULL DEFAULT 0,
  tax_bp           INTEGER NOT NULL,
  taxable_paise    INTEGER NOT NULL,
  cgst_paise       INTEGER NOT NULL,
  sgst_paise       INTEGER NOT NULL,
  igst_paise       INTEGER NOT NULL,
  PRIMARY KEY (bill_id, line_no)
);
CREATE TABLE IF NOT EXISTS outbox (
  seq        INTEGER PRIMARY KEY AUTOINCREMENT,      -- strict FIFO
  op_id      TEXT NOT NULL UNIQUE,                   -- = bills.id for a sale
  kind       TEXT NOT NULL,
  payload    TEXT NOT NULL,
  state      TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','unconfirmed','done','refused')),
  attempts   INTEGER NOT NULL DEFAULT 0,
  last_error TEXT
);
"#;

/// Default tokenizer. Chosen by the bench (b3_fts_tokenizers.txt): unicode61's default
/// classes treat Indic vowel signs/virama (Unicode M*) as separators and
/// remove_diacritics strips them, so a Malayalam prefix like "മു" matched every "മ…" word.
pub const TOKENIZER: &str = "unicode61 remove_diacritics 0 categories 'L* N* Co M*'";

pub fn open(path: &str, key: Option<&str>) -> Result<Connection> {
    let tok = std::env::var("B3_TOKENIZER").unwrap_or_else(|_| TOKENIZER.to_string());
    open_with(path, key, &tok)
}

pub fn open_with(path: &str, key: Option<&str>, tokenizer: &str) -> Result<Connection> {
    let c = Connection::open(path)?;
    if let Some(k) = key {
        c.pragma_update(None, "key", k)?;
    }
    c.execute_batch(&SCHEMA.replace("@TOKENIZER@", &tokenizer.replace('"', "\"\"")))?;
    Ok(c)
}

/// How a search matched, for tests and for the UI to explain itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchKind { Prefix, Infix, Like }

/// Product search as the till does it: every word typed must start a word in the name
/// (FTS5 prefix query on the Indic-safe tokenizer). If that finds nothing, fall back to
/// "appears anywhere in the name" (trigram index, or a LIKE scan for 1-2 code points).
/// The query is quoted, so FTS syntax characters typed by a cashier cannot break it.
pub fn search(c: &Connection, q: &str, limit: i64) -> Result<(SearchKind, Vec<String>)> {
    let words: Vec<&str> = q.split_whitespace().collect();
    if words.is_empty() { return Ok((SearchKind::Prefix, vec![])); }
    let quote = |w: &str| format!("\"{}\"", w.replace('"', "\"\""));
    let prefix = words.iter().map(|w| format!("{}*", quote(w))).collect::<Vec<_>>().join(" ");
    let mut st = c.prepare_cached("SELECT p.id FROM products_fts f JOIN products p ON p.rowid = f.rowid WHERE products_fts MATCH ?1 ORDER BY rank, p.id LIMIT ?2")?;
    let ids: Vec<String> = st.query_map(params![prefix, limit], |r| r.get(0))?.collect::<Result<_>>()?;
    if !ids.is_empty() { return Ok((SearchKind::Prefix, ids)); }
    let needle = q.trim();
    if needle.chars().count() >= 3 {
        let mut st = c.prepare_cached("SELECT p.id FROM products_tri t JOIN products p ON p.rowid = t.rowid WHERE products_tri MATCH ?1 ORDER BY p.id LIMIT ?2")?;
        let ids = st.query_map(params![quote(needle), limit], |r| r.get(0))?.collect::<Result<_>>()?;
        Ok((SearchKind::Infix, ids))
    } else {
        let esc = needle.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
        let mut st = c.prepare_cached("SELECT id FROM products WHERE name LIKE ?1 ESCAPE '\\' ORDER BY id LIMIT ?2")?;
        let ids = st.query_map(params![format!("%{esc}%"), limit], |r| r.get(0))?.collect::<Result<_>>()?;
        Ok((SearchKind::Like, ids))
    }
}

pub struct CartLine {
    pub product_id: String,
    pub name: String,
    pub qty_milli: i64,
    pub rate_paise: i64,
    pub tax_bp: i64,
}

/// Save a bill (exclusive GST, optional bill discount spread over lines) and its
/// outbox row in ONE transaction. Returns grand total paise.
pub fn save_bill(c: &mut Connection, id: &str, device: &str, seq: i64, lines: &[CartLine], bill_disc_paise: i64, shop: &str, party: &str) -> Result<i64> {
    let qty = |l: &CartLine| Q::new(l.qty_milli as i128, 1000);
    let values: Vec<Q> = lines.iter().map(|l| qty(l) * Q::paise(l.rate_paise)).collect();
    let (given, shares) = order_discount_shares(&values, Q::paise(bill_disc_paise));
    let ins: Vec<LineIn> = lines.iter().zip(&shares).map(|(l, s)| LineIn {
        qty: qty(l), rate: Q::paise(l.rate_paise), discount_percent: Q::zero(), discount_abs: Q::paise(*s),
        tax_rate: Q::new(l.tax_bp as i128, 100),
    }).collect();
    let g = calculate_gst(&ins, shop, party, TaxMode::Exclusive);
    let tx = c.transaction()?;
    tx.execute(
        "INSERT INTO bills (id, device_id, device_seq, created_at, party_state, tax_mode, bill_discount_paise, taxable_paise, cgst_paise, sgst_paise, igst_paise, round_off_paise, grand_total_paise)
         VALUES (?1, ?2, ?3, datetime('now'), ?4, 'EXCLUSIVE', ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        params![id, device, seq, party, given, g.taxable, g.cgst, g.sgst, g.igst, g.round_off, g.grand_total],
    )?;
    for (n, ((l, o), s)) in lines.iter().zip(&g.lines).zip(&shares).enumerate() {
        tx.execute(
            "INSERT INTO bill_lines VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
            params![id, n as i64, l.product_id, l.name, l.qty_milli, l.rate_paise, s, l.tax_bp, o.taxable.paise_r(), o.cgst.paise_r(), o.sgst.paise_r(), o.igst.paise_r()],
        )?;
    }
    let payload = format!("{{\"id\":\"{id}\",\"device\":\"{device}\",\"seq\":{seq},\"grand_total_paise\":{}}}", g.grand_total);
    tx.execute("INSERT INTO outbox (op_id, kind, payload) VALUES (?1, 'process_sale', ?2)", params![id, payload])?;
    tx.commit()?;
    Ok(g.grand_total)
}

#[cfg(test)]
mod t {
    use super::*;
    #[test]
    fn bill_roundtrip_is_exact() {
        let mut c = open(":memory:", None).unwrap();
        let lines = vec![
            CartLine { product_id: "p1".into(), name: "വെള്ളം".into(), qty_milli: 2000, rate_paise: 25000, tax_bp: 1800 },
            CartLine { product_id: "p2".into(), name: "चावल".into(), qty_milli: 3000, rate_paise: 9950, tax_bp: 500 },
        ];
        // Same cart as the golden case "bill-disc:exclusive 2 lines 18/5" (discount 47.50).
        let g = save_bill(&mut c, "b-1", "dev-A", 1, &lines, 4750, "Karnataka", "Karnataka").unwrap();
        let (shares, taxable): (i64, i64) = c.query_row("SELECT SUM(disc_share_paise), SUM(taxable_paise) FROM bill_lines", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!(shares, 4750, "shares add up to the bill discount exactly");
        let (ht, gt, ty): (i64, i64, String) = c.query_row("SELECT taxable_paise, grand_total_paise, typeof(grand_total_paise) FROM bills", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
        assert_eq!(ht, taxable);
        assert_eq!(gt, g);
        assert_eq!(ty, "integer");
        let n: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE op_id='b-1' AND state='pending'", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 1, "bill and outbox row are written atomically");
        // A REAL sneaking into a money column is refused by the CHECK.
        assert!(c.execute("INSERT INTO products (id, name, price_paise) VALUES ('x', 'x', 1.5)", []).is_err());
    }

    #[cfg(feature = "sqlcipher")]
    #[test]
    fn wrong_key_cannot_read() {
        let p = std::env::temp_dir().join("b3_wrongkey.db");
        let _ = std::fs::remove_file(&p);
        { let c = open(p.to_str().unwrap(), Some("right")).unwrap(); c.execute("INSERT INTO products (id,name,price_paise) VALUES ('a','b',1)", []).unwrap(); }
        let c = Connection::open(&p).unwrap();
        c.pragma_update(None, "key", "wrong").unwrap();
        assert!(c.query_row("SELECT COUNT(*) FROM products", [], |r| r.get::<_, i64>(0)).is_err());
        let c = Connection::open(&p).unwrap();
        assert!(c.query_row("SELECT COUNT(*) FROM products", [], |r| r.get::<_, i64>(0)).is_err(), "no key: unreadable");
        let c = open(p.to_str().unwrap(), Some("right")).unwrap();
        assert_eq!(c.query_row("SELECT COUNT(*) FROM products", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
    }
}
