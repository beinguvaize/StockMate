use super::*;
use serde_json::json;

fn col(kind: &str) -> Column {
    ("x".into(), kind.into())
}

#[test]
fn values_are_kept_exactly_or_refused_by_name() {
    let ok = |kind: &str, v: Value| to_sql(&col(kind), Some(&v)).unwrap();
    assert_eq!(ok("DEC_INT", json!("341.425")), Sql::Integer(341_425_000));
    assert_eq!(ok("DEC_INT", json!(0.1)), Sql::Integer(100_000));
    assert_eq!(ok("DEC_INT", json!(-1656.05)), Sql::Integer(-1_656_050_000));
    assert_eq!(ok("INTEGER", json!(45)), Sql::Integer(45));
    assert_eq!(ok("BOOL_INT", json!(true)), Sql::Integer(1));
    assert_eq!(ok("JSON_TEXT", json!({"a": [1]})), Sql::Text("{\"a\":[1]}".into()));
    assert_eq!(ok("TEXT", json!("ചായ")), Sql::Text("ചായ".into()));
    assert_eq!(ok("DEC_INT", Value::Null), Sql::Null);
    for (kind, v) in [("DEC_INT", json!("abc")), ("DEC_INT", json!(true)), ("BOOL_INT", json!("yes")), ("INTEGER", json!([1]))] {
        assert!(to_sql(&col(kind), Some(&v)).unwrap_err().starts_with("x: "), "{kind} {v}");
    }
    assert!(to_sql(&col("TEXT"), None).unwrap_err().contains("not in the answer"));
}

#[test]
fn the_first_day_is_the_start_of_the_last_financial_year_in_utc_too() {
    let day = |y, m, d| first_day(&crate::clock::Stamp::civil(y, m, d, 0, 1, 330));
    assert_eq!(day(2027, 3, 31), "2025-03-31");
    assert_eq!(day(2027, 4, 1), "2026-03-31");
    assert_eq!(day(2026, 12, 23), "2025-03-31");
}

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
];

/// Tables whose definition is not in the reference: only what migrations add is seen.
const NOT_SAVED: &[&str] = &["price_lists", "estimates", "orders"];

/// A column that a migration adds is missing here without anyone seeing it, and a figure worked out
/// from the copy would be wrong. (Two that the GST of a bill needs were.) So: every column of the
/// saved table definitions, and every one that a migration has added since, is kept or named above.
#[test]
fn every_column_of_the_server_is_kept() {
    let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../supabase");
    let reference: Value = serde_json::from_str(&std::fs::read_to_string(repo.join("reference/prod-tables.json")).unwrap()).unwrap();
    let kept: Vec<&str> = TABLES.iter().flat_map(|t| std::iter::once(t.name).chain(t.lines.as_ref().map(|l| l.name))).collect();
    let mut server: std::collections::BTreeSet<(String, String)> = Default::default();
    for t in &kept {
        let columns = reference["tables"][t]["columns"].as_array();
        assert!(columns.is_some() || NOT_SAVED.contains(t), "{t} is not in the reference");
        for c in columns.into_iter().flatten() {
            server.insert((t.to_string(), c["name"].as_str().unwrap().into()));
        }
    }
    let mut files: Vec<_> = std::fs::read_dir(repo.join("migrations")).unwrap().map(|f| f.unwrap().path()).filter(|f| f.extension().is_some_and(|e| e == "sql")).collect();
    files.sort();
    assert!(files.len() > 300, "{} migrations", files.len());
    for f in files {
        let sql: String = std::fs::read_to_string(f).unwrap().lines().map(|l| l.split("--").next().unwrap()).collect::<Vec<_>>().join(" ");
        let words: Vec<String> = sql.replace(',', " , ").replace(';', " ; ").replace("public.", "").replace('"', "").split_whitespace().map(String::from).collect();
        let is = |i: usize, w: &str| words.get(i).is_some_and(|x| x.eq_ignore_ascii_case(w));
        let mut table = String::new();
        for i in 0..words.len() {
            // the name behind some small words
            let name = |mut i: usize| {
                while ["IF", "NOT", "EXISTS", "ONLY"].iter().any(|w| is(i, w)) {
                    i += 1;
                }
                words.get(i).cloned().unwrap_or_default()
            };
            if is(i, ";") {
                table.clear();
            } else if is(i, "ALTER") && is(i + 1, "TABLE") {
                table = name(i + 2);
            } else if kept.contains(&table.as_str()) && is(i + 1, "COLUMN") {
                let column = (table.clone(), name(i + 2));
                if is(i, "ADD") {
                    server.insert(column);
                } else if is(i, "DROP") {
                    server.remove(&column);
                }
            }
        }
    }
    let dir = std::env::temp_dir().join(format!("shop-columns-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let store = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), 0).unwrap();
    let missing: Vec<_> = server.iter().filter(|(t, c)| !NOT_KEPT.contains(&("*", c)) && !NOT_KEPT.contains(&(t, c)) && !columns(&store, t).unwrap().contains(c)).collect();
    assert!(server.len() > 400 && missing.is_empty(), "{} columns, not in shop.sql: {missing:?}", server.len());
    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}
