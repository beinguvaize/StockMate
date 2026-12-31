//! Stage 0 proof (b): how fast is a ~300 MB encrypted shop file?
//!
//! Usage: proof-sqlite-speed <empty-or-new-folder> [days of history, default 730]
//!
//! Builds a fake shop file (SQLCipher, WAL, synchronous=FULL: the till's settings) with
//! the row counts of a busy supermarket kept for `days` days (730 = two financial years):
//! 300 bills a day, 5 lines each, 20 purchase bills a day, cash book and GL rows per
//! document. Then it times: opening the file, common reads, saving a sale, and two kinds of
//! backup. Sample data only. Nothing here talks to a server.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rusqlite::{params, Connection};

const KEY_HEX: &str = "4f1c2a9be07d35a8c6e1f2093b4d5a6c7e8f90a1b2c3d4e5f60718293a4b5c6d";
const PRODUCTS: i64 = 50_000;
const CUSTOMERS: i64 = 8_000;
const SUPPLIERS: i64 = 500;
const BILLS_PER_DAY: i64 = 300;
const LINES_PER_BILL: i64 = 5;
const PURCHASES_PER_DAY: i64 = 20;
const LINES_PER_PURCHASE: i64 = 8;
const EXPENSES_PER_DAY: i64 = 6;
const DAY0: i64 = 1_680_307_200; // 1 Apr 2023 00:00 UTC (FY start), fake shop history

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: i64) -> i64 {
        (self.next() % n as u64) as i64
    }
    fn uuid(&mut self) -> String {
        let a = self.next();
        let b = self.next();
        format!(
            "{:08x}-{:04x}-4{:03x}-{:04x}-{:012x}",
            a >> 32,
            (a >> 16) & 0xffff,
            a & 0xfff,
            (b >> 48) & 0xffff,
            b & 0xffff_ffff_ffff
        )
    }
}

const WORDS: &[&str] = &[
    "Rice", "Sugar", "Coconut", "Oil", "Salt", "Tea", "Coffee", "Soap", "Biscuit", "Atta",
    "Dal", "Chilli", "Turmeric", "Masala", "Ghee", "Milk", "Paneer", "Noodles", "Rava",
    "Jaggery", "Detergent", "Shampoo", "Toothpaste", "Matchbox", "Candle", "Pickle",
    "അരി", "പഞ്ചസാര", "വെളിച്ചെണ്ണ", "ഉപ്പ്", "ചായപ്പൊടി", "ശർക്കര",
];
const SIZES: &[&str] = &["100 g", "250 g", "500 g", "1 kg", "5 kg", "1 L", "500 ml", "pack of 6"];

fn open(path: &Path) -> rusqlite::Result<Connection> {
    let c = Connection::open(path)?;
    c.execute_batch(&format!("PRAGMA key = \"x'{KEY_HEX}'\";"))?;
    c.pragma_update(None, "journal_mode", "WAL")?;
    c.pragma_update(None, "synchronous", "FULL")?;
    c.pragma_update(None, "foreign_keys", "ON")?;
    c.pragma_update(None, "busy_timeout", 5000)?;
    // First read decrypts page 1: this is where a wrong key would fail.
    let _: i64 = c.query_row("SELECT count(*) FROM sqlite_master", [], |r| r.get(0))?;
    Ok(c)
}

const SCHEMA: &str = r#"
CREATE TABLE products (
  id INTEGER PRIMARY KEY, sid TEXT NOT NULL UNIQUE, name TEXT NOT NULL, code TEXT NOT NULL,
  barcode TEXT, category TEXT NOT NULL, unit TEXT NOT NULL, hsn TEXT NOT NULL,
  rate INTEGER NOT NULL, mrp INTEGER NOT NULL, cost INTEGER NOT NULL, tax_bp INTEGER NOT NULL,
  stock_milli INTEGER NOT NULL, loose INTEGER NOT NULL, updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX products_barcode ON products(barcode) WHERE barcode IS NOT NULL;
CREATE VIRTUAL TABLE products_fts USING fts5(name, code, content='products', content_rowid='id', tokenize='unicode61', prefix='1 2 3');
CREATE VIRTUAL TABLE products_tri USING fts5(name, content='products', content_rowid='id', tokenize='trigram');
CREATE TRIGGER products_ai AFTER INSERT ON products BEGIN
  INSERT INTO products_fts(rowid, name, code) VALUES (new.id, new.name, new.code);
  INSERT INTO products_tri(rowid, name) VALUES (new.id, new.name);
END;
CREATE TABLE customers (
  id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE, name TEXT NOT NULL, phone TEXT NOT NULL,
  gstin TEXT NOT NULL, address TEXT NOT NULL, owes INTEGER NOT NULL, updated_at INTEGER NOT NULL
);
CREATE TABLE suppliers (
  id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE, name TEXT NOT NULL, phone TEXT NOT NULL,
  gstin TEXT NOT NULL, address TEXT NOT NULL, updated_at INTEGER NOT NULL
);
CREATE TABLE series (series TEXT NOT NULL, fy TEXT NOT NULL, last_n INTEGER NOT NULL, PRIMARY KEY (series, fy));
CREATE TABLE bills (
  id TEXT PRIMARY KEY, number TEXT NOT NULL UNIQUE, fy TEXT NOT NULL, n INTEGER NOT NULL,
  cashier_id INTEGER NOT NULL, customer_id INTEGER, at_unix INTEGER NOT NULL,
  gross INTEGER NOT NULL, discount INTEGER NOT NULL, total INTEGER NOT NULL,
  taxable INTEGER NOT NULL, tax INTEGER NOT NULL, status TEXT NOT NULL,
  sent_state TEXT NOT NULL, server_updated_at INTEGER
);
CREATE INDEX bills_at ON bills(at_unix);
CREATE INDEX bills_customer ON bills(customer_id, at_unix) WHERE customer_id IS NOT NULL;
CREATE TABLE bill_lines (
  bill_id TEXT NOT NULL, line_no INTEGER NOT NULL, product_id INTEGER NOT NULL,
  name TEXT NOT NULL, hsn TEXT NOT NULL, qty_milli INTEGER NOT NULL, rate INTEGER NOT NULL,
  tax_bp INTEGER NOT NULL, cost INTEGER NOT NULL, amount INTEGER NOT NULL, tax INTEGER NOT NULL,
  PRIMARY KEY (bill_id, line_no)
) WITHOUT ROWID;
CREATE INDEX bill_lines_product ON bill_lines(product_id);
CREATE TABLE bill_payments (bill_id TEXT NOT NULL, n INTEGER NOT NULL, method TEXT NOT NULL, amount INTEGER NOT NULL, PRIMARY KEY (bill_id, n)) WITHOUT ROWID;
CREATE TABLE purchases (
  id TEXT PRIMARY KEY, supplier_id INTEGER NOT NULL, bill_no TEXT NOT NULL, at_unix INTEGER NOT NULL,
  taxable INTEGER NOT NULL, tax INTEGER NOT NULL, total INTEGER NOT NULL, sent_state TEXT NOT NULL
);
CREATE INDEX purchases_at ON purchases(at_unix);
CREATE TABLE purchase_lines (
  purchase_id TEXT NOT NULL, line_no INTEGER NOT NULL, product_id INTEGER NOT NULL,
  qty_milli INTEGER NOT NULL, cost INTEGER NOT NULL, tax_bp INTEGER NOT NULL, amount INTEGER NOT NULL,
  PRIMARY KEY (purchase_id, line_no)
) WITHOUT ROWID;
CREATE TABLE account_transactions (
  id TEXT PRIMARY KEY, account_id INTEGER NOT NULL, party_kind TEXT, party_id INTEGER,
  at_unix INTEGER NOT NULL, kind TEXT NOT NULL, amount INTEGER NOT NULL, ref_id TEXT,
  note TEXT NOT NULL, updated_at INTEGER NOT NULL
);
CREATE INDEX atx_account_at ON account_transactions(account_id, at_unix);
CREATE INDEX atx_party ON account_transactions(party_kind, party_id, at_unix) WHERE party_id IS NOT NULL;
CREATE TABLE gl_journals (id TEXT PRIMARY KEY, at_unix INTEGER NOT NULL, source TEXT NOT NULL, ref_id TEXT NOT NULL, narration TEXT NOT NULL);
CREATE INDEX glj_at ON gl_journals(at_unix);
CREATE TABLE gl_lines (
  journal_id TEXT NOT NULL, n INTEGER NOT NULL, account_code TEXT NOT NULL, at_unix INTEGER NOT NULL,
  debit INTEGER NOT NULL, credit INTEGER NOT NULL, PRIMARY KEY (journal_id, n)
) WITHOUT ROWID;
CREATE INDEX gll_account_at ON gl_lines(account_code, at_unix);
CREATE TABLE outbox (seq INTEGER PRIMARY KEY, kind TEXT NOT NULL, ref_id TEXT NOT NULL, body TEXT NOT NULL, state TEXT NOT NULL, made_unix INTEGER NOT NULL);
"#;

fn fy_of(t: i64) -> String {
    // Fake: FY starts 1 Apr; good enough for numbering in a speed test.
    let days = (t - DAY0) / 86_400;
    let y = 23 + days / 365;
    format!("{}-{}", y, y + 1)
}

fn build(path: &Path, days: i64) -> rusqlite::Result<()> {
    let mut c = open(path)?;
    c.pragma_update(None, "synchronous", "OFF")?;
    c.execute_batch(SCHEMA)?;
    let mut r = Rng(0x9e37_79b9_7f4a_7c15);
    let now = DAY0 + days * 86_400;

    let tx = c.transaction()?;
    {
        let mut st = tx.prepare("INSERT INTO products VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)")?;
        for id in 1..=PRODUCTS {
            let name = format!(
                "{} {} {} {}",
                WORDS[r.below(WORDS.len() as i64) as usize],
                WORDS[r.below(WORDS.len() as i64) as usize],
                SIZES[r.below(SIZES.len() as i64) as usize],
                id
            );
            let rate = 500 + r.below(50_000);
            st.execute(params![
                id, r.uuid(), name, format!("P{id:05}"), format!("890{:010}", id), "Grocery", "pcs",
                "1006", rate, rate + 500, rate * 8 / 10, [0, 500, 1200, 1800][r.below(4) as usize],
                r.below(200_000), (id % 10 == 0) as i64, now
            ])?;
        }
        let mut st = tx.prepare("INSERT INTO customers VALUES (?1,?2,?3,?4,?5,?6,?7,?8)")?;
        for id in 1..=CUSTOMERS {
            st.execute(params![id, r.uuid(), format!("Customer {id}"), format!("98{:08}", id), "", "Ward 4, Main Road", r.below(500_000), now])?;
        }
        let mut st = tx.prepare("INSERT INTO suppliers VALUES (?1,?2,?3,?4,?5,?6,?7)")?;
        for id in 1..=SUPPLIERS {
            st.execute(params![id, r.uuid(), format!("Supplier {id}"), format!("94{:08}", id), "32ABCDE1234F1Z5", "Industrial Estate", now])?;
        }
    }
    tx.commit()?;


    let mut n_by_fy: std::collections::HashMap<String, i64> = Default::default();
    for day in 0..days {
        let tx = c.transaction()?;
        {
            let mut bill = tx.prepare_cached("INSERT INTO bills VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,'saved','confirmed',?7)")?;
            let mut line = tx.prepare_cached("INSERT INTO bill_lines VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)")?;
            let mut pay = tx.prepare_cached("INSERT INTO bill_payments VALUES (?1,?2,?3,?4)")?;
            let mut atx = tx.prepare_cached("INSERT INTO account_transactions VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?5)")?;
            let mut glj = tx.prepare_cached("INSERT INTO gl_journals VALUES (?1,?2,?3,?4,?5)")?;
            let mut gll = tx.prepare_cached("INSERT INTO gl_lines VALUES (?1,?2,?3,?4,?5,?6)")?;
            let mut pur = tx.prepare_cached("INSERT INTO purchases VALUES (?1,?2,?3,?4,?5,?6,?7,'confirmed')")?;
            let mut pl = tx.prepare_cached("INSERT INTO purchase_lines VALUES (?1,?2,?3,?4,?5,?6,?7)")?;
            for b in 0..BILLS_PER_DAY {
                let at = DAY0 + day * 86_400 + 9 * 3600 + b * (12 * 3600 / BILLS_PER_DAY);
                let fy = fy_of(at);
                let n = n_by_fy.entry(fy.clone()).or_insert(0);
                *n += 1;
                let id = r.uuid();
                let cust = if r.below(5) == 0 { Some(1 + r.below(CUSTOMERS)) } else { None };
                let (mut taxable, mut tax) = (0i64, 0i64);
                for ln in 0..LINES_PER_BILL {
                    let pid = 1 + r.below(PRODUCTS);
                    let qty = 1000 * (1 + r.below(3));
                    let rate = 500 + r.below(50_000);
                    let amount = rate * qty / 1000;
                    let bp = [0, 500, 1200, 1800][r.below(4) as usize];
                    let t = amount * bp / 10_000;
                    taxable += amount;
                    tax += t;
                    line.execute(params![id, ln, pid, format!("Item {pid}"), "1006", qty, rate, bp, rate * 8 / 10, amount, t])?;
                }
                let total = taxable + tax;
                bill.execute(params![id, format!("C1/{fy}/{n}"), fy, *n, 1, cust, at, total, 0, total, taxable, tax])?;
                let method = if cust.is_some() { "credit" } else if r.below(2) == 0 { "cash" } else { "upi" };
                pay.execute(params![id, 0, method, total])?;
                let (acct, pk, pid) = match cust { Some(cid) => (3, Some("customer"), Some(cid)), None => (1, None, None) };
                atx.execute(params![r.uuid(), acct, pk, pid, at, "sale", total, id, "Sale"])?;
                let j = r.uuid();
                glj.execute(params![j, at, "sale", id, "Sale bill"])?;
                let cogs = taxable * 8 / 10;
                for (k, (code, dr, cr)) in [("1100", total, 0), ("4000", 0, taxable), ("2200", 0, tax), ("5000", cogs, 0), ("1300", 0, cogs)].iter().enumerate() {
                    gll.execute(params![j, k as i64, code, at, dr, cr])?;
                }
            }
            for p in 0..PURCHASES_PER_DAY {
                let at = DAY0 + day * 86_400 + 8 * 3600 + p * 600;
                let id = r.uuid();
                let sup = 1 + r.below(SUPPLIERS);
                let mut taxable = 0;
                for ln in 0..LINES_PER_PURCHASE {
                    let amount = 1000 + r.below(500_000);
                    taxable += amount;
                    pl.execute(params![id, ln, 1 + r.below(PRODUCTS), 1000 * (1 + r.below(50)), amount / 10, 500, amount])?;
                }
                let tax = taxable / 20;
                pur.execute(params![id, sup, format!("SB-{day}-{p}"), at, taxable, tax, taxable + tax])?;
                atx.execute(params![r.uuid(), 2, Some("supplier"), Some(sup), at, "purchase", -(taxable + tax), id, "Purchase"])?;
                let j = r.uuid();
                glj.execute(params![j, at, "purchase", id, "Purchase bill"])?;
                for (k, (code, dr, cr)) in [("1300", taxable, 0), ("1250", tax, 0), ("2100", 0, taxable + tax)].iter().enumerate() {
                    gll.execute(params![j, k as i64, code, at, dr, cr])?;
                }
            }
            for e in 0..EXPENSES_PER_DAY {
                let at = DAY0 + day * 86_400 + 20 * 3600 + e * 60;
                atx.execute(params![r.uuid(), 1, None::<&str>, None::<i64>, at, "expense", -(100 + r.below(200_000)), None::<&str>, "Shop expense: electricity / tea / transport"])?;
            }
        }
        tx.commit()?;
    }
    let tx = c.transaction()?;
    for (fy, n) in &n_by_fy {
        tx.execute("INSERT INTO series VALUES ('C1', ?1, ?2)", params![fy, n])?;
    }
    tx.commit()?;
    c.execute_batch("PRAGMA optimize; ANALYZE;")?;
    c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
    Ok(())
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1e3
}

/// Runs `f` `n` times, prints median and max in ms.
fn time<F: FnMut() -> rusqlite::Result<i64>>(label: &str, n: usize, mut f: F) -> rusqlite::Result<()> {
    let mut v = Vec::with_capacity(n);
    let mut rows = 0;
    for _ in 0..n {
        let t = Instant::now();
        rows = f()?;
        v.push(t.elapsed());
    }
    v.sort();
    println!("{label:<58} median {:>8.2} ms  max {:>8.2} ms  (rows {rows}, n={n})", ms(v[n / 2]), ms(v[n - 1]));
    Ok(())
}

fn count(c: &Connection, sql: &str, p: impl rusqlite::Params) -> rusqlite::Result<i64> {
    let mut st = c.prepare_cached(sql)?;
    let mut rows = st.query(p)?;
    let mut n = 0;
    while rows.next()?.is_some() {
        n += 1;
    }
    Ok(n)
}

fn file_mb(p: &Path) -> f64 {
    std::fs::metadata(p).map(|m| m.len() as f64 / 1_048_576.0).unwrap_or(0.0)
}

fn main() -> rusqlite::Result<()> {
    let mut args = std::env::args().skip(1);
    let dir = PathBuf::from(args.next().expect("usage: proof-sqlite-speed <folder> [days]"));
    let days: i64 = args.next().map(|s| s.parse().unwrap()).unwrap_or(730);
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("shop.db");
    assert!(!db.exists(), "{} already exists: use a fresh folder", db.display());

    let t = Instant::now();
    build(&db, days)?;
    println!("build (not part of the test): {:.1} s, file {:.1} MB", t.elapsed().as_secs_f64(), file_mb(&db));

    // ---- open ----
    let mut opens = vec![];
    for _ in 0..5 {
        let t = Instant::now();
        let c = open(&db)?;
        opens.push(t.elapsed());
        drop(c);
    }
    println!("open + key + first page (5 tries, OS cache warm): first {:.2} ms, median {:.2} ms", ms(opens[0]), ms({ opens.sort(); opens[2] }));

    let mut c = open(&db)?;
    for (t, ) in [("products",), ("customers",), ("bills",), ("bill_lines",), ("bill_payments",), ("purchases",), ("purchase_lines",), ("account_transactions",), ("gl_journals",), ("gl_lines",)] {
        let n: i64 = c.query_row(&format!("SELECT count(*) FROM {t}"), [], |r| r.get(0))?;
        println!("rows {t:<22} {n}");
    }
    let t = Instant::now();
    let qc: String = c.query_row("PRAGMA quick_check", [], |r| r.get(0))?;
    println!("PRAGMA quick_check (whole file read + decrypt): {:.0} ms -> {qc}", ms(t.elapsed()));

    // ---- reads ----
    let mut r = Rng(42);
    let last_day = DAY0 + (days - 1) * 86_400;
    let a_customer: i64 = c.query_row("SELECT customer_id FROM bills WHERE customer_id IS NOT NULL GROUP BY customer_id ORDER BY count(*) DESC LIMIT 1", [], |r| r.get(0))?;
    let a_bill: String = c.query_row("SELECT id FROM bills WHERE at_unix >= ?1 LIMIT 1", [last_day], |r| r.get(0))?;
    time("barcode lookup", 200, || { let b = format!("890{:010}", 1 + r.below(PRODUCTS)); count(&c, "SELECT id, name, rate, stock_milli FROM products WHERE barcode = ?1", [b]) })?;
    time("product search, word prefix 'cocon*' (top 20)", 50, || count(&c, "SELECT p.id, p.name, p.rate FROM products_fts f JOIN products p ON p.id = f.rowid WHERE products_fts MATCH 'cocon*' ORDER BY rank LIMIT 20", []))?;
    time("product search, mid-word trigram 'conut' (top 20)", 50, || count(&c, "SELECT p.id, p.name FROM products_tri t JOIN products p ON p.id = t.rowid WHERE products_tri MATCH 'conut' LIMIT 20", []))?;
    time("product search, Malayalam word prefix (top 20)", 50, || count(&c, "SELECT p.id, p.name FROM products_fts f JOIN products p ON p.id = f.rowid WHERE products_fts MATCH 'വെളി*' LIMIT 20", []))?;
    time("today's bills list (300)", 50, || count(&c, "SELECT id, number, at_unix, total, status FROM bills WHERE at_unix >= ?1 AND at_unix < ?2 ORDER BY at_unix DESC", [last_day, last_day + 86_400]))?;
    time("open one bill (bill + lines + payments)", 200, || {
        let a = count(&c, "SELECT * FROM bills WHERE id = ?1", [&a_bill])?;
        let b = count(&c, "SELECT * FROM bill_lines WHERE bill_id = ?1 ORDER BY line_no", [&a_bill])?;
        let d = count(&c, "SELECT * FROM bill_payments WHERE bill_id = ?1", [&a_bill])?;
        Ok(a + b + d)
    })?;
    time("busiest customer: statement (all rows) ", 20, || count(&c, "SELECT at_unix, kind, amount, SUM(amount) OVER (ORDER BY at_unix) FROM account_transactions WHERE party_kind = 'customer' AND party_id = ?1 ORDER BY at_unix", [a_customer]))?;
    time("busiest customer: bills list", 20, || count(&c, "SELECT id, number, total FROM bills WHERE customer_id = ?1 ORDER BY at_unix DESC", [a_customer]))?;
    time("cash book: one day (account 1)", 50, || count(&c, "SELECT * FROM account_transactions WHERE account_id = 1 AND at_unix >= ?1 AND at_unix < ?2 ORDER BY at_unix", [last_day, last_day + 86_400]))?;
    time("cash book: running balance up to today (account 1)", 10, || count(&c, "SELECT SUM(amount) FROM account_transactions WHERE account_id = 1 AND at_unix < ?1", [last_day + 86_400]))?;
    time("month sales by day (~9,000 bills)", 10, || count(&c, "SELECT at_unix / 86400, count(*), SUM(total), SUM(tax) FROM bills WHERE at_unix >= ?1 AND at_unix < ?2 GROUP BY 1", [last_day - 30 * 86_400, last_day + 86_400]))?;
    time("year GST summary by rate (~550,000 lines)", 3, || count(&c, "SELECT l.tax_bp, SUM(l.amount), SUM(l.tax) FROM bills b JOIN bill_lines l ON l.bill_id = b.id WHERE b.at_unix >= ?1 AND b.status = 'saved' GROUP BY l.tax_bp", [last_day - 364 * 86_400]))?;
    time("year trial balance from GL (~600,000 lines)", 3, || count(&c, "SELECT account_code, SUM(debit), SUM(credit) FROM gl_lines WHERE at_unix >= ?1 GROUP BY account_code", [last_day - 364 * 86_400]))?;
    time("one product's sales history (all years)", 20, || { let p = 1 + r.below(PRODUCTS); count(&c, "SELECT l.bill_id, l.qty_milli, l.amount FROM bill_lines l WHERE l.product_id = ?1", [p]) })?;

    // ---- a sale save (the till's one-step save plus the full app's ledger rows) ----
    let mut saves = vec![];
    let fy = fy_of(last_day);
    for i in 0..200 {
        let t = Instant::now();
        let tx = c.transaction()?;
        {
            let n: i64 = tx.query_row("UPDATE series SET last_n = last_n + 1 WHERE series = 'C1' AND fy = ?1 RETURNING last_n", [&fy], |r| r.get(0))?;
            let id = r.uuid();
            let at = last_day + 22 * 3600 + i;
            let mut taxable = 0;
            for ln in 0..LINES_PER_BILL {
                let pid = 1 + r.below(PRODUCTS);
                let amount = 500 + r.below(50_000);
                taxable += amount;
                tx.prepare_cached("INSERT INTO bill_lines VALUES (?1,?2,?3,'Item','1006',1000,?4,500,0,?4,?5)")?.execute(params![id, ln, pid, amount, amount / 20])?;
                tx.prepare_cached("UPDATE products SET stock_milli = stock_milli - 1000 WHERE id = ?1")?.execute([pid])?;
            }
            let tax = taxable / 20;
            tx.prepare_cached("INSERT INTO bills VALUES (?1,?2,?3,?4,1,NULL,?5,?6,0,?6,?7,?8,'saved','waiting',NULL)")?.execute(params![id, format!("C1/{fy}/{n}"), fy, n, at, taxable + tax, taxable, tax])?;
            tx.prepare_cached("INSERT INTO bill_payments VALUES (?1,0,'cash',?2)")?.execute(params![id, taxable + tax])?;
            tx.prepare_cached("INSERT INTO account_transactions VALUES (?1,1,NULL,NULL,?2,'sale',?3,?4,'Sale (not sent)',?2)")?.execute(params![r.uuid(), at, taxable + tax, id])?;
            let body = format!("{{\"id\":\"{id}\",\"lines\":[{}]}}", "{\"product\":1,\"qty\":\"1.000\",\"rate\":\"12.50\"},".repeat(5));
            tx.prepare_cached("INSERT INTO outbox (kind, ref_id, body, state, made_unix) VALUES ('sale', ?1, ?2, 'waiting', ?3)")?.execute(params![id, body, at])?;
        }
        tx.commit()?;
        saves.push(t.elapsed());
    }
    saves.sort();
    println!("sale save, 5 lines, synchronous=FULL (200 saves)                 median {:>8.2} ms  p95 {:>6.2} ms  max {:>6.2} ms", ms(saves[100]), ms(saves[190]), ms(saves[199]));

    // ---- backups ----
    let t = Instant::now();
    c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
    let copy = dir.join("backup-copy.db");
    // A real byte copy with fsync. (std::fs::copy on macOS makes an APFS clone, which
    // takes a few ms and says nothing about a copy to a USB stick or second drive.)
    {
        use std::io::{Read, Write};
        let mut src = std::fs::File::open(&db).unwrap();
        let mut dst = std::fs::File::create(&copy).unwrap();
        let mut buf = vec![0u8; 1 << 20];
        loop {
            let n = src.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            dst.write_all(&buf[..n]).unwrap();
        }
        dst.sync_all().unwrap();
    }
    println!("backup A: checkpoint + byte copy + fsync, same disk (stays encrypted): {:.0} ms, {:.1} MB", ms(t.elapsed()), file_mb(&copy));

    let online = dir.join("backup-online.db");
    let t = Instant::now();
    {
        let mut dst = Connection::open(&online)?;
        dst.execute_batch(&format!("PRAGMA key = \"x'{KEY_HEX}'\";"))?;
        let b = rusqlite::backup::Backup::new(&c, &mut dst)?;
        b.run_to_completion(1024, Duration::from_millis(0), None)?;
    }
    println!("backup B: SQLite online backup API, app stays open, encrypted: {:.0} ms, {:.1} MB", ms(t.elapsed()), file_mb(&online));

    for p in [&copy, &online] {
        let t = Instant::now();
        let b = open(p)?;
        let n: i64 = b.query_row("SELECT count(*) FROM bills", [], |r| r.get(0))?;
        println!("  check {}: opens with the key, {n} bills ({:.0} ms)", p.file_name().unwrap().to_string_lossy(), ms(t.elapsed()));
    }

    // ---- tuning: the two slow year reports, with a layout built for them ----
    let year_from = last_day - 364 * 86_400;
    let t = Instant::now();
    c.execute_batch("CREATE INDEX gll_cover ON gl_lines(account_code, at_unix, debit, credit);")?;
    println!("tuning: covering GL index built in {:.0} ms", ms(t.elapsed()));
    time("year trial balance, covering index", 3, || count(&c, "SELECT account_code, SUM(debit), SUM(credit) FROM gl_lines INDEXED BY gll_cover WHERE at_unix >= ?1 GROUP BY account_code", [year_from]))?;
    // Lines stored in time order (what an integer, time-ordered local key gives),
    // instead of scattered by random UUID bill ids.
    let t = Instant::now();
    c.execute_batch(
        "CREATE TABLE lines_by_time (at_unix INTEGER NOT NULL, bill_id TEXT NOT NULL, line_no INTEGER NOT NULL, tax_bp INTEGER NOT NULL, amount INTEGER NOT NULL, tax INTEGER NOT NULL, PRIMARY KEY (at_unix, bill_id, line_no)) WITHOUT ROWID;
         INSERT INTO lines_by_time SELECT b.at_unix, l.bill_id, l.line_no, l.tax_bp, l.amount, l.tax FROM bill_lines l JOIN bills b ON b.id = l.bill_id ORDER BY b.at_unix;",
    )?;
    println!("tuning: time-ordered copy of all lines built in {:.0} ms", ms(t.elapsed()));
    time("year GST summary, lines kept in time order", 3, || count(&c, "SELECT tax_bp, SUM(amount), SUM(tax) FROM lines_by_time WHERE at_unix >= ?1 GROUP BY tax_bp", [year_from]))?;
    Ok(())
}
