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

/// `look` is the only way to the rows: SQL that reads the copy is handed to it, and what it gives back
/// says how far each table has come.
#[test]
fn nothing_else_reads_the_copy() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
    // these write it, or check it against the mock
    let its_own = ["shop.rs", "shop_tests.rs", "shopcopy.rs", "shopcopy_tests.rs", "shopcopy_moment_tests.rs", "synccheck.rs"];
    let mut wrong = Vec::new();
    let mut folders = vec![root.clone()];
    let mut seen = 0;
    while let Some(folder) = folders.pop() {
        for f in std::fs::read_dir(folder).unwrap().map(|f| f.unwrap().path()) {
            let name = f.file_name().unwrap().to_str().unwrap();
            if f.is_dir() && name != "target" {
                folders.push(f);
            } else if name.ends_with(".rs") && !its_own.contains(&name) {
                seen += 1;
                let text = std::fs::read_to_string(&f).unwrap();
                let sql = ["FROM shop_", "JOIN shop_", "INTO shop_", "UPDATE shop_"].iter().any(|w| text.contains(w));
                if sql && [".conn()", ".conn_mut()", ".prepare", "Connection::open"].iter().any(|w| text.contains(w)) {
                    wrong.push(f.strip_prefix(&root).unwrap().display().to_string());
                }
            }
        }
    }
    assert!(seen > 40 && wrong.is_empty(), "read the copy through `shop::look`: {wrong:?}");
}

#[test]
fn what_is_read_comes_with_how_far_its_tables_are() {
    let dir = std::env::temp_dir().join(format!("shop-look-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let mut s = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), 0).unwrap();
    let here = |s: &SqlStore, t: &str, since: &str| Mark { since: Some(since.into()), layout: layout(s, table(t).unwrap()).unwrap(), ..Mark::default() };
    let (a, b) = (here(&s, "sales", "2026-12-23T10:00:00+00:00"), here(&s, "clients", "2026-12-23T09:00:00+00:00"));
    save_mark(&mut s, "sales", &a).unwrap();
    save_mark(&mut s, "clients", &b).unwrap();
    let count = |l: &Look, sql: &str| l.rows(sql, [], |r| r.get::<_, i64>(0));
    // lines count as their document; the time is the older one
    let two = |l: &Look| Ok((count(l, "SELECT COUNT(*) FROM SHOP_sale_items")?, count(l, "SELECT COUNT(*) FROM \"shop_clients\"")?));
    let c = look(&s, two).unwrap().complete().unwrap();
    assert_eq!((c.value, c.as_of.as_deref(), c.left_out), ((vec![0], vec![0]), Some("2026-12-23T09:00:00+00:00"), 0));
    // one that is not complete: no value
    save_mark(&mut s, "sales", &Mark { mixed: Mixed::Reading, ..a }).unwrap();
    assert_eq!(look(&s, two).unwrap().complete().unwrap_err(), [("sales", Arrival::Refreshing { was: "2026-12-23T10:00:00+00:00".into() })]);
    assert_eq!(look(&s, two).unwrap().with_states().0.len(), 2);
    assert!(look(&s, |l| count(l, "SELECT COUNT(*) FROM shop_nothing")).is_err());
    assert!(look(&s, |l| count(l, "DELETE FROM shop_clients RETURNING 1")).is_err());
    drop(s);
    let _ = std::fs::remove_dir_all(&dir);
}
