//! The till keeps a copy of the shop's tables (`store/src/shop*.sql`). A column that a migration adds
//! is missing there without anyone seeing it, and a figure worked out from the copy would be wrong.
//! So: every column of the saved table definitions, and all that migrations have done to them
//! since, is kept with a fitting type or named here.
//!
//! It reads only text, and is in this crate because it is built in seconds: it also runs when
//! nothing but a migration changes (`.github/workflows/copy-columns.yml`).
//!
//! **When it fails:** add the column in a NEW `store/src/shop_<what>.sql` (`ALTER TABLE shop_x ADD
//! COLUMN "y" TYPE;`) with the next data version in `MIGRATIONS` (`store.rs`); never change a file that
//! is there. The tills then read that table whole again by themselves. Or name it in `NOT_KEPT`.

use serde_json::Value;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// Columns of the server's tables that are not kept, on purpose.
const NOT_KEPT: &[(&str, &str)] = &[
    // the shop itself: all rows are of one
    ("*", "tenant_id"),
    // made by the demo filler
    ("*", "is_seed"),
    // pictures
    ("business_profile", "logo"),
    ("business_profile", "signature_url"),
    ("products", "image"),
    ("users", "avatar_url"),
    // how the web looks
    ("business_profile", "theme"),
    // nobody needs this number on a counter PC
    ("clients", "aadhaar"),
    // the lines, a second time
    ("sales", "items"),
    ("sales_returns", "items"),
    // what the web's form calls the rate; `taxRate` is the rate
    ("products", "taxSlab"),
    // nothing uses it: `vehicleId` is the one
    ("sales", "vehicleid"),
    // what the Day Book remembers of the cash book; the server works out the late cash (20270316)
    ("day_book", "cash_book_total"),
    ("day_book", "cash_book_before"),
    ("day_book", "cash_book_opening"),
    ("day_book", "cash_book_account_id"),
    ("day_book", "late_cash"),
];

/// Columns that are kept before the server has them: the till asks for them when they are there
/// (`AWAITED` in sync/src/shop.rs, which must name them too).
const KEPT_AHEAD: &[(&str, &str)] = &[
    // the GST way a bill was sold in: 20270295
    ("sales", "gst_mode"),
];

/// Tables whose definition is not in the reference: what migrations say is all there is.
const NOT_SAVED: &[&str] = &["price_lists", "estimates", "orders"];

/// Migrations that are not read, because somebody looked at them: those that put the name of a
/// table together while they run (nobody can read here which), and those that never took effect. If a new
/// one is named by the test, look whether it changes a column of a kept table, and add it here.
const LOOKED_AT: &[&str] = &[
    // its new names of columns of `sales` are not on the server: the reference, made later, has the old ones
    "20260418_flow_atomic_rpcs.sql",
    // `updated_at` and `deleted_at` for every table there was; they are in the reference
    "20260521_phase0_sync_readiness.sql",
];

/// table -> column -> type
type Tables = BTreeMap<String, BTreeMap<String, String>>;

fn words(sql: &str) -> Vec<String> {
    let mut plain = String::new();
    let mut rest = sql;
    while let Some(i) = rest.find("/*") {
        plain += &rest[..i];
        plain.push(' ');
        rest = rest[i..].find("*/").map_or("", |j| &rest[i + j + 2..]);
    }
    plain += rest;
    let mut out = String::new();
    for l in plain.lines() {
        for c in l.split("--").next().unwrap().chars() {
            match c {
                '"' => {}
                // SQL that is kept as text and run later is read like any other
                '\'' => out.push(' '),
                ',' | ';' | '(' | ')' => out.extend([' ', c, ' ']),
                _ => out.push(c),
            }
        }
        out.push(' ');
    }
    out.replace("||", " || ").replace(" public . ", " ").split_whitespace().map(|w| w.strip_prefix("public.").unwrap_or(w).to_string()).collect()
}

/// Skips the small words in front of a name.
fn name<'a>(w: &mut &'a [String]) -> &'a str {
    while w.first().is_some_and(|x| ["IF", "NOT", "EXISTS", "ONLY", "COLUMN"].contains(&x.to_uppercase().as_str())) {
        *w = &w[1..];
    }
    let n = w.first().map_or("", String::as_str);
    *w = w.get(1..).unwrap_or(&[]);
    n
}

/// Up to the commas that are not in brackets.
fn parts(w: &[String]) -> Vec<&[String]> {
    let (mut out, mut from, mut depth) = (Vec::new(), 0, 0);
    for (i, x) in w.iter().enumerate() {
        match x.as_str() {
            "(" => depth += 1,
            ")" => depth -= 1,
            "," if depth == 0 => {
                out.push(&w[from..i]);
                from = i + 1;
            }
            _ => {}
        }
    }
    out.push(&w[from.min(w.len())..]);
    out
}

/// Does to `tables` what this SQL does to their columns. Only to tables that are there already.
/// Returns what cannot be told: a table whose name is put together, or a kept table with a new name.
fn apply(sql: &str, tables: &mut Tables, create: &dyn Fn(&str) -> bool) -> Vec<String> {
    let w = words(sql);
    let mut odd = Vec::new();
    let is = |x: &[String], i: usize, what: &str| x.get(i).is_some_and(|x| x.eq_ignore_ascii_case(what));
    const NO_COLUMN: [&str; 7] = ["CONSTRAINT", "PRIMARY", "UNIQUE", "FOREIGN", "CHECK", "EXCLUDE", "LIKE"];
    let no_column = |n: &str| NO_COLUMN.contains(&n.to_uppercase().as_str());
    for i in 0..w.len() {
        let end = w[i..].iter().position(|x| x == ";").map_or(w.len(), |n| i + n);
        if is(&w, i, "CREATE") && is(&w, i + 1, "TABLE") {
            let mut rest = &w[i + 2..end.max(i + 2)];
            let table = name(&mut rest).to_string();
            if !create(&table) || !is(rest, 0, "(") {
                continue;
            }
            let mut depth = 0;
            let close = rest.iter().position(|x| {
                depth += (x == "(") as i32 - (x == ")") as i32;
                depth == 0
            });
            let columns = tables.entry(table).or_default();
            for p in parts(&rest[1..close.unwrap_or(rest.len())]) {
                let mut p = p;
                let c = name(&mut p);
                if !c.is_empty() && !no_column(c) {
                    columns.entry(c.into()).or_insert_with(|| p.first().cloned().unwrap_or_default());
                }
            }
        }
        if !(is(&w, i, "ALTER") && is(&w, i + 1, "TABLE")) {
            continue;
        }
        let mut rest = &w[i + 2..end.max(i + 2)];
        let table = name(&mut rest).to_string();
        if table.contains('%') || table.contains("||") || table.is_empty() {
            let column = |x: &[String]| ["ADD", "DROP", "ALTER", "RENAME"].iter().any(|v| is(x, 0, v)) && !x.get(1).is_some_and(|n| no_column(n));
            if !rest.windows(2).any(column) {
                continue; // row level security, a trigger
            }
            odd.push(format!("ALTER TABLE {table} {}", rest.iter().take(6).cloned().collect::<Vec<_>>().join(" ")));
            continue;
        }
        let Some(columns) = tables.get_mut(&table) else { continue };
        for p in parts(rest) {
            let Some(what) = p.first().map(|x| x.to_uppercase()) else { continue };
            let mut p = &p[1..];
            if what == "RENAME" && is(p, 0, "TO") {
                odd.push(format!("{table} is called {} now", p[1..].join(" ")));
                continue;
            }
            let c = name(&mut p).to_string();
            if no_column(&c) {
                continue;
            }
            match what.as_str() {
                "ADD" => {
                    columns.entry(c).or_insert_with(|| p.first().cloned().unwrap_or_default());
                }
                "DROP" => drop(columns.remove(&c)),
                "RENAME" if is(p, 0, "TO") && p.len() > 1 => {
                    if let Some(kind) = columns.remove(&c) {
                        columns.insert(p[1].clone(), kind);
                    }
                }
                "ALTER" => {
                    let at = if is(p, 0, "SET") && is(p, 1, "DATA") { 2 } else { 0 };
                    if is(p, at, "TYPE") && p.len() > at + 1 {
                        columns.insert(c, p[at + 1].clone());
                    }
                }
                _ => {}
            }
        }
    }
    odd
}

/// How a value of this type of the server may be kept.
fn fits(server: &str, kept: &str) -> bool {
    let s = server.to_lowercase();
    if s.ends_with(']') || s.starts_with("json") || s == "array" {
        kept == "JSON_TEXT"
    } else if ["numeric", "decimal", "double", "real", "float"].iter().any(|n| s.starts_with(n)) {
        kept == "DEC_INT"
    } else if ["int", "bigint", "smallint", "serial", "bigserial"].iter().any(|n| s.starts_with(n)) {
        kept == "INTEGER" || kept == "DEC_INT"
    } else if s.starts_with("bool") {
        kept == "BOOL_INT"
    } else {
        kept == "TEXT"
    }
}

fn sql_files(folder: &Path, start: &str) -> Vec<PathBuf> {
    let mut files: Vec<_> = std::fs::read_dir(folder).unwrap().map(|f| f.unwrap().path()).filter(|f| f.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with(start) && n.ends_with(".sql"))).collect();
    files.sort();
    files
}

#[test]
fn every_column_of_the_server_is_kept() {
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut kept = Tables::new();
    for f in sql_files(&repo.join("desktop-rs/store/src"), "shop") {
        apply(&std::fs::read_to_string(f).unwrap(), &mut kept, &|t| t.starts_with("shop_") && !["shop_marks", "shop_left_out"].contains(&t));
    }
    let kept: Tables = kept.into_iter().map(|(t, c)| (t["shop_".len()..].to_string(), c)).collect();
    assert!(kept.len() > 20, "{} tables", kept.len());

    let reference: Value = serde_json::from_str(&std::fs::read_to_string(repo.join("supabase/reference/prod-tables.json")).unwrap()).unwrap();
    let mut server = Tables::new();
    for t in kept.keys() {
        let columns = reference["tables"][t]["columns"].as_array();
        assert!(columns.is_some() || NOT_SAVED.contains(&t.as_str()), "{t} is not in the reference");
        server.insert(t.clone(), columns.into_iter().flatten().map(|c| (c["name"].as_str().unwrap().into(), c["type"].as_str().unwrap().into())).collect());
    }
    let files = sql_files(&repo.join("supabase/migrations"), "");
    assert!(files.len() > 300, "{} migrations", files.len());
    let mut wrong = Vec::new();
    for f in files {
        let file = f.file_name().unwrap().to_str().unwrap().to_string();
        if !LOOKED_AT.contains(&file.as_str()) {
            let odd = apply(&std::fs::read_to_string(&f).unwrap(), &mut server, &|t| NOT_SAVED.contains(&t));
            wrong.extend(odd.into_iter().map(|o| format!("{file}: {o}")));
        }
    }
    for (t, columns) in &server {
        for (c, kind) in columns {
            match kept[t].get(c) {
                _ if NOT_KEPT.contains(&("*", c)) || NOT_KEPT.contains(&(t, c)) => {}
                None => wrong.push(format!("{t}.{c} ({kind}) is not kept")),
                Some(k) if !fits(kind, k) => wrong.push(format!("{t}.{c} is {kind} on the server and {k} here")),
                Some(_) => {}
            }
        }
        for c in kept[t].keys().filter(|c| *c != "gen" && !columns.contains_key(*c) && !KEPT_AHEAD.contains(&(t, c))) {
            wrong.push(format!("{t}.{c} is kept, and the server does not have it"));
        }
    }
    assert!(server.values().map(BTreeMap::len).sum::<usize>() > 400);
    assert!(wrong.is_empty(), "{} (see the top of this file):\n{}", wrong.len(), wrong.join("\n"));
}

/// Each way in which a migration can change a column is seen.
#[test]
fn whatever_a_migration_does_to_a_column_is_seen() {
    let start = || Tables::from([("sales".to_string(), BTreeMap::from([("id".to_string(), "text".to_string()), ("paid".into(), "numeric".into())]))]);
    let after = |sql: &str| {
        let mut t = start();
        let odd = apply(sql, &mut t, &|_| false);
        (t["sales"].iter().map(|(c, k)| format!("{c} {k}")).collect::<Vec<_>>().join(", "), odd.len())
    };
    for sql in [
        "ALTER TABLE sales ADD COLUMN x text;",
        "alter table public.sales add x text",
        "ALTER TABLE \"public\".\"sales\" ADD COLUMN IF NOT EXISTS \"x\" text NOT NULL DEFAULT 'a,b';",
        "ALTER TABLE IF EXISTS ONLY public.sales\n  ADD CONSTRAINT c CHECK (id IN ('a', 'b')), -- why\n  ADD x text;",
        "DO $$ BEGIN EXECUTE 'ALTER TABLE public.sales ADD COLUMN x text'; END $$;",
        "/* ALTER TABLE sales DROP paid; */ ALTER TABLE sales ADD y numeric(10, 2), ADD x text, DROP COLUMN IF EXISTS y;",
    ] {
        assert_eq!(after(sql), ("id text, paid numeric, x text".into(), 0), "{sql}");
    }
    assert_eq!(after("ALTER TABLE sales RENAME COLUMN paid TO got; ALTER TABLE sales RENAME got TO had"), ("had numeric, id text".into(), 0));
    assert_eq!(after("ALTER TABLE sales ALTER COLUMN paid TYPE text USING paid::text"), ("id text, paid text".into(), 0));
    assert_eq!(after("ALTER TABLE sales ALTER paid SET DATA TYPE integer, ALTER id SET NOT NULL"), ("id text, paid integer".into(), 0));
    assert_eq!(after("ALTER TABLE sales DROP CONSTRAINT c, DROP paid"), ("id text".into(), 0));
    for sql in ["EXECUTE format('ALTER TABLE %I ADD COLUMN x text', t);", "EXECUTE 'ALTER TABLE ' || t || ' ADD COLUMN x text';", "ALTER TABLE sales RENAME TO bills;", "EXECUTE format('ALTER TABLE public.%I ADD x text', t)"] {
        assert_eq!(after(sql).1, 1, "{sql}");
    }
    assert!(fits("numeric(10", "DEC_INT") && fits("text[]", "JSON_TEXT") && !fits("numeric", "INTEGER") && !fits("text", "DEC_INT"));
}
