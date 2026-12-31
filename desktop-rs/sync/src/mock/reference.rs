//! INDEPENDENT reference of the server's bill maths: `public.till_bill_totals` in
//! `supabase/migrations/20270184_till_sales.sql` (branch of PR 346), transliterated
//! statement by statement into big rationals. It shares NO code with the till's own
//! `bill::server_rule` (which works in scaled integers): it reads the decimals as text,
//! keeps every value exact, and rounds only where the SQL says ROUND.
//!
//! Used by the mock server (so `--selftest` and `--sync-chaos` flag TOTAL_DIFFERS the
//! way the real server would) and by the property test in `bill.rs`.
//!
//! Postgres `ROUND(numeric, k)` rounds a half away from zero; that is [`round`] here.
//! (Postgres divides numerics to a finite number of digits; the exact rationals here are
//! the rule the SQL means. A separate one-off run against a real Postgres agreed.)

use num_bigint::BigInt;
use num_rational::BigRational;
use num_traits::{One, Signed, ToPrimitive, Zero};
use serde_json::Value;
use std::collections::HashMap;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RefLine {
    pub rate: BigRational,
    pub value: BigRational,
    pub discount_share: BigRational,
    /// ROUND(line gst, 2) as the SQL reports it per line.
    pub gst: BigRational,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RefTotals {
    pub tax_mode: String,
    pub subtotal: BigRational,
    pub discount: BigRational,
    pub taxable: BigRational,
    pub gst: BigRational,
    pub total: BigRational,
    pub lines: Vec<RefLine>,
}

fn ten_pow(k: u32) -> BigInt {
    num_traits::pow(BigInt::from(10), k as usize)
}

/// Exact decimal text ("-12.345", "7", "1.5e2") -> rational. None if not a decimal.
pub fn decimal(text: &str) -> Option<BigRational> {
    let t = text.trim();
    let (neg, t) = match t.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, t),
    };
    let (mant, exp) = match t.split_once(['e', 'E']) {
        Some((m, e)) => (m, e.trim_start_matches('+').parse::<i32>().ok()?),
        None => (t, 0),
    };
    let (w, f) = mant.split_once('.').unwrap_or((mant, ""));
    if (w.is_empty() && f.is_empty()) || !w.bytes().all(|c| c.is_ascii_digit()) || !f.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let digits: BigInt = format!("0{w}{f}").parse().ok()?;
    let p = exp - f.len() as i32;
    let mut r = if p >= 0 { BigRational::from_integer(digits * ten_pow(p as u32)) } else { BigRational::new(digits, ten_pow((-p) as u32)) };
    if neg {
        r = -r;
    }
    Some(r)
}

/// `public._till_num(jsonb)`: a JSON number, or a string matching
/// `^-?[0-9]{1,15}(\.[0-9]{1,6})?$`; anything else is NULL.
pub fn till_num(v: &Value) -> Option<BigRational> {
    match v {
        Value::Number(n) => decimal(&n.to_string()),
        Value::String(s) => {
            let b = s.as_bytes();
            let body = s.strip_prefix('-').unwrap_or(s);
            let (w, f) = match body.split_once('.') {
                Some((w, f)) => (w, Some(f)),
                None => (body, None),
            };
            let ok_w = (1..=15).contains(&w.len()) && w.bytes().all(|c| c.is_ascii_digit());
            let ok_f = f.map(|f| (1..=6).contains(&f.len()) && f.bytes().all(|c| c.is_ascii_digit())).unwrap_or(true);
            if !b.is_empty() && ok_w && ok_f {
                decimal(s)
            } else {
                None
            }
        }
        _ => None,
    }
}

/// The bill's lines that a returned product takes with 20270253 (`till_return_split`): lines of one product at one
/// price and one GST rate are a group, named here by the place of its first line. The group of the line the
/// till names, when it has enough left; else the first group that has; else all of them in order.
/// `back`: thousandths that came back already, by group. (group, thousandths) for each part.
pub fn split(sold: &Value, product: &Value, qty: i64, line_no: &Value, back: &HashMap<usize, i64>) -> Vec<(usize, i64)> {
    let lines = unit_prices(sold);
    // the first line of the group, what it has left, the places of its lines
    let mut groups: Vec<(usize, i64, Vec<usize>)> = Vec::new();
    for (i, l) in lines.iter().enumerate().filter(|(_, l)| l.0 == product) {
        let q = (&l.1 * r(1000)).to_integer().to_i64().unwrap_or(0);
        match groups.iter_mut().find(|g| lines[g.0].2 == l.2 && lines[g.0].3 == l.3) {
            Some(g) => {
                g.1 += q;
                g.2.push(i);
            }
            None => groups.push((i, q, vec![i])),
        }
    }
    groups.iter_mut().for_each(|g| g.1 -= back.get(&g.0).copied().unwrap_or(0));
    let at = line_no.to_string().trim_matches('"').parse::<usize>().ok().and_then(|n| n.checked_sub(1));
    let enough = || groups.iter().filter(|g| g.1 >= qty);
    if let Some(g) = enough().find(|g| at.is_some_and(|at| g.2.contains(&at))).or_else(|| enough().next()) {
        return vec![(g.0, qty)];
    }
    let (mut open, mut parts) = (qty, Vec::new());
    for g in &groups {
        let q = g.1.min(open).max(0);
        open -= q;
        if q > 0 {
            parts.push((g.0, q));
        }
    }
    parts
}

/// The lines of a bill: product, quantity, price after the line's own discount, GST rate.
fn unit_prices(sold: &Value) -> Vec<(&Value, BigRational, BigRational, BigRational)> {
    let num = |v: &Value| till_num(v).unwrap_or_else(BigRational::zero);
    let line = |l| {
        let l: &Value = l;
        let (q, p, ld) = (num(&l["qty"]), num(&l["unit_price"]), num(&l["line_discount"]));
        let rate = if ld.is_zero() { p } else { round(&(p - &ld / &q), 4) };
        (&l["product_id"], q, rate, num(&l["gst_rate"]))
    };
    sold.as_array().into_iter().flatten().map(line).collect()
}

/// What a return gives back, in paise: `sales_return_refund_total` over the lines
/// `write_sales_return_lines` writes. A NONE bill: `till_process_return`'s own share.
/// A line of `back` with a `group` is a part of [`split`]; without one it goes by the product's first line.
pub fn refund(sold: &Value, bill_discount: &Value, back: &Value, tax_mode: &str) -> i64 {
    let zero = BigRational::zero;
    let num = |v: &Value| till_num(v).unwrap_or_else(zero);
    // a line of the bill: product, quantity, rate, GST rate
    let bill = unit_prices(sold);
    let sub: BigRational = bill.iter().map(|l| &l.1 * &l.2).sum();
    let none = tax_mode.eq_ignore_ascii_case("NONE");
    // at most all of the goods: with GST that is their value in whole paise, as in `till_bill_totals`
    let most = if none { sub.clone() } else { round(&sub, 2) };
    let discount = round(&num(bill_discount), 2).max(zero()).min(most);
    let mut shares: Vec<BigRational> = bill.iter().map(|l| if sub.is_zero() { zero() } else { round(&(&discount * &l.1 * &l.2 / &sub), 2) }).collect();
    if let Some(last) = shares.pop() {
        let others: BigRational = shares.iter().sum();
        shares.push(if discount.is_zero() { last } else { &discount - others });
    }
    let (mut net, mut gst) = (zero(), zero());
    for l in back.as_array().into_iter().flatten() {
        let q = num(&l["qty"]);
        // the rate and the GST rate are those of the product's first line, or of the group's
        let group = l["group"].as_u64().map(|g| g as usize);
        let Some(first) = group.map_or_else(|| bill.iter().find(|b| *b.0 == l["product_id"]), |g| bill.get(g)) else { continue };
        let value = &q * &first.2;
        let of_product = || bill.iter().zip(&shares).filter(|(b, _)| *b.0 == l["product_id"] && (group.is_none() || b.2 == first.2 && b.3 == first.3));
        let (sold, share): (BigRational, BigRational) = (of_product().map(|x| &x.0 .1).sum(), of_product().map(|x| x.1).sum());
        let share = if none || !share.is_positive() { zero() } else { round(&(&q * share / sold), 2).min(value.clone()) };
        gst += (&value - &share) * &first.3 / r(100);
        net += value - share;
    }
    if none && !sub.is_zero() {
        net -= &discount * &net / &sub;
    }
    let total = round(&net, 2) + if tax_mode.eq_ignore_ascii_case("EXCLUSIVE") { round(&gst, 2) } else { zero() };
    paise(&total).unwrap_or(0)
}

/// Postgres `ROUND(x, k)` on numeric: half away from zero.
pub fn round(x: &BigRational, k: u32) -> BigRational {
    let scale = ten_pow(k);
    let y = x * BigRational::from_integer(scale.clone());
    let half = BigRational::new(BigInt::one(), BigInt::from(2));
    let mag = (y.abs() + half).floor();
    let v = if y.is_negative() { -mag } else { mag };
    v / BigRational::from_integer(scale)
}

fn r(n: i64) -> BigRational {
    BigRational::from_integer(BigInt::from(n))
}

/// `till_bill_totals(p_lines, p_bill_discount, p_tax_mode)`. Err = the SQL raises
/// TILL_BILL_INVALID.
pub fn till_bill_totals(p_lines: &Value, p_bill_discount: Option<&BigRational>, p_tax_mode: &str) -> Result<RefTotals, String> {
    let m = p_tax_mode.trim().to_uppercase();
    let mut v_mode = if m.is_empty() { "EXCLUSIVE".to_string() } else { m };
    if !["EXCLUSIVE", "INCLUSIVE", "NONE"].contains(&v_mode.as_str()) {
        v_mode = "EXCLUSIVE".into();
    }
    let arr = match p_lines.as_array() {
        Some(a) if !a.is_empty() => a,
        _ => return Err("TILL_BILL_INVALID: a bill needs at least one line".into()),
    };
    let n = arr.len();
    let (mut rr, mut v, mut gr) = (Vec::new(), Vec::new(), Vec::new());
    let mut v_sub = BigRational::zero();
    for (i, e) in arr.iter().enumerate() {
        let q = till_num(&e["qty"]);
        let p = till_num(&e["unit_price"]);
        let ld = till_num(&e["line_discount"]).unwrap_or_else(BigRational::zero);
        let g = till_num(&e["gst_rate"]).unwrap_or_else(BigRational::zero);
        let (q, p) = match (q, p) {
            (Some(q), Some(p)) => (q, p),
            _ => return Err(format!("TILL_BILL_INVALID: line {} has a bad quantity, price, discount or GST rate", i + 1)),
        };
        if q <= BigRational::zero() || p < BigRational::zero() || ld < BigRational::zero() || ld > &q * &p || g < BigRational::zero() || g > r(100) {
            return Err(format!("TILL_BILL_INVALID: line {} has a bad quantity, price, discount or GST rate", i + 1));
        }
        // r[i] := CASE WHEN ld = 0 THEN p ELSE ROUND(p - ld / q, 4) END;
        let ri = if ld.is_zero() { p } else { round(&(p - &ld / &q), 4) };
        // v[i] := q * r[i];
        let vi = &q * &ri;
        v_sub += &vi;
        rr.push(ri);
        v.push(vi);
        gr.push(g);
    }
    let disc_in = p_bill_discount.cloned().unwrap_or_else(BigRational::zero);
    let mut s = vec![BigRational::zero(); n];
    let mut t = vec![BigRational::zero(); n];
    let d: BigRational;
    let mut v_tax = BigRational::zero();
    let v_total: BigRational;
    if v_mode == "NONE" {
        // d := LEAST(GREATEST(ROUND(COALESCE(p_bill_discount, 0), 2), 0), v_sub);
        d = round(&disc_in, 2).max(BigRational::zero()).min(v_sub.clone());
        v_total = round(&(&v_sub - &d), 2);
    } else {
        // d := LEAST(GREATEST(ROUND(COALESCE(p_bill_discount, 0), 2), 0), ROUND(v_sub, 2));
        let mut dd = round(&disc_in, 2).max(BigRational::zero()).min(round(&v_sub, 2));
        if dd <= BigRational::zero() || v_sub <= BigRational::zero() {
            dd = BigRational::zero();
        }
        d = dd;
        let mut v_oth = BigRational::zero();
        for i in 0..n {
            if d.is_zero() {
                s[i] = BigRational::zero();
            } else if i + 1 < n {
                s[i] = round(&(&d * &v[i] / &v_sub), 2);
                v_oth += &s[i];
            } else {
                s[i] = &d - &v_oth;
            }
        }
        let hundred = r(100);
        for i in 0..n {
            let net = &v[i] - &s[i];
            t[i] = if gr[i] <= BigRational::zero() {
                BigRational::zero()
            } else if v_mode == "INCLUSIVE" {
                // (v - s) - (v - s) / (1 + g / 100.0)
                &net - &net / (BigRational::one() + &gr[i] / &hundred)
            } else {
                // (v - s) * (g / 100.0)
                &net * (&gr[i] / &hundred)
            };
            v_tax += &t[i];
        }
        v_total = if v_mode == "INCLUSIVE" { round(&(&v_sub - &d), 2) } else { round(&(&v_sub - &d + &v_tax), 2) };
    }
    let lines = (0..n).map(|i| RefLine { rate: rr[i].clone(), value: v[i].clone(), discount_share: s[i].clone(), gst: round(&t[i], 2) }).collect();
    let taxable = if v_mode == "INCLUSIVE" { round(&(&v_sub - &d - &v_tax), 2) } else { round(&(&v_sub - &d), 2) };
    Ok(RefTotals { subtotal: round(&v_sub, 2), discount: d, taxable, gst: round(&v_tax, 2), total: v_total, lines, tax_mode: v_mode })
}

/// A rational that is a whole number of paise, as paise. None otherwise.
pub fn paise(x: &BigRational) -> Option<i64> {
    let y = x * r(100);
    if y.is_integer() {
        i64::try_from(y.to_integer()).ok()
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn tot(lines: Value, disc: &str, mode: &str) -> RefTotals {
        till_bill_totals(&lines, decimal(disc).as_ref(), mode).unwrap()
    }
    fn d(s: &str) -> BigRational {
        decimal(s).unwrap()
    }

    /// A discount of more than the goods, which are 18.394: with GST it is 18.39. The first line's share of
    /// that is 10.00 of its 10.005, and its return gives back the paisa that is left.
    #[test]
    fn a_discount_of_all_the_goods_is_whole_paise() {
        let sold = json!([{"product_id":"a","qty":"2.001","unit_price":5,"gst_rate":18},{"product_id":"b","qty":"8.389","unit_price":1,"gst_rate":18}]);
        let back = json!([{"product_id":"a","qty":"2.001"}]);
        for (way, paise) in [("INCLUSIVE", 1), ("EXCLUSIVE", 1), ("NONE", 0)] {
            assert_eq!(refund(&sold, &json!("50"), &back, way), paise, "{way}");
        }
    }

    /// supabase/tests/till_sales_test.sql, part a (the reference itself, before the till).
    #[test]
    fn reference_passes_the_sql_tests() {
        assert_eq!(tot(json!([{"qty":1,"unit_price":0.90,"gst_rate":5}]), "0", "EXCLUSIVE").total, d("0.95"));
        assert_eq!(tot(json!([{"qty":3,"unit_price":"0.335","gst_rate":12}]), "0", "INCLUSIVE").total, d("1.01"));
        assert_eq!(tot(json!([{"qty":1,"unit_price":2.675}]), "0", "NONE").total, d("2.68"));
        let a4 = tot(json!([{"qty":1,"unit_price":100,"gst_rate":18},{"qty":1,"unit_price":50,"gst_rate":5}]), "10", "EXCLUSIVE");
        assert_eq!((a4.lines[0].discount_share.clone(), a4.lines[1].discount_share.clone()), (d("6.67"), d("3.33")));
        assert_eq!((a4.gst, a4.total), (d("19.13"), d("159.13")));
        let a5 = tot(json!([{"qty":3,"unit_price":10,"line_discount":1}]), "0", "NONE");
        assert_eq!((a5.lines[0].rate.clone(), a5.total), (d("9.6667"), d("29.00")));
        assert_eq!(tot(json!([{"qty":1,"unit_price":100,"gst_rate":18}]), "500", "EXCLUSIVE").total, d("0"));
        assert_eq!(tot(json!([{"qty":0.125,"unit_price":"41.00","gst_rate":5}]), "0", "EXCLUSIVE").total, d("5.38"));
        assert!(till_bill_totals(&json!([{"qty":-1,"unit_price":10}]), None, "NONE").unwrap_err().starts_with("TILL_BILL_INVALID"));
        assert!(till_bill_totals(&json!([]), None, "NONE").is_err());
        assert!(till_bill_totals(&json!([{"qty":1,"unit_price":10,"line_discount":11}]), None, "NONE").is_err());
        assert!(till_bill_totals(&json!([{"qty":"1.1234567","unit_price":10}]), None, "NONE").is_err(), "string with 7 decimals is not a number to the SQL");
        // contract s6 example: 215.20
        let c = tot(json!([{"qty":"2","unit_price":"62.00","gst_rate":5},{"qty":"0.750","unit_price":"120","gst_rate":0,"line_discount":"5"}]), "0", "EXCLUSIVE");
        assert_eq!((c.lines[1].rate.clone(), c.total), (d("113.3333"), d("215.20")));
        assert_eq!(round(&d("-0.315"), 2), d("-0.32"));
        assert_eq!(round(&d("1.005"), 2), d("1.01"));
        assert_eq!(paise(&d("2.68")), Some(268));
        assert_eq!(paise(&d("2.675")), None);
    }
}
