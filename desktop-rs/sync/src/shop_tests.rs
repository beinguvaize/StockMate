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
