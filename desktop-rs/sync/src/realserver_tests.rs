//! The pretend server held against the server's own functions as main's migrations make them, on a
//! throwaway local Postgres, NOT production: `supabase/tests/till_mock_local.sh` runs this. Each request goes to both, and what
//! the till makes of the two answers must be the same.
//!
//! Not seen here: PostgREST itself (its HTTP codes are written down below), row level security, the
//! limits of a plan, the edge function of the spare key, and `till_unregister`, which is in no migration yet.
//! The mock keeps no stock and no credit limits, so it never gives STOCK_BELOW_ZERO and
//! CREDIT_LIMIT_PASSED; the till reads no flags.

use crate::api::{classify, Outcome, Reply};
use crate::mock::{Mock, EMAIL, OTHER_TENANT, PASSWORD, TENANT};
use crate::bill::TaxMode;
use crate::store::{Cashier, Role, Shift, TillStore};
use crate::sync::Phase;
use crate::synccheck::{fast_knobs, key_source, owed, sell, test_spec, wait};
use crate::clock::{Clock, SystemClock};
use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Stdio};
use std::time::Duration;

const OWNER: &str = "aaaaaaaa-0000-4000-8000-000000000001";
const OTHER_OWNER: &str = "aaaaaaaa-0000-4000-8000-000000000002";
const PLACE: &str = "bbbbbbbb-0000-4000-8000-000000000001";

struct Postgres {
    psql: String,
    port: String,
    db: String,
}

fn quoted(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}

impl Postgres {
    fn run(&self, sql: &str) -> Result<String, String> {
        let mut p = Command::new(&self.psql)
            .args(["-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose", "-h", "127.0.0.1", "-p", &self.port, "-U", "postgres", "-d", &self.db])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("psql");
        p.stdin.take().expect("stdin").write_all(sql.as_bytes()).expect("sql");
        let o = p.wait_with_output().expect("psql ends");
        if o.status.success() { Ok(String::from_utf8_lossy(&o.stdout).trim().to_string()) } else { Err(String::from_utf8_lossy(&o.stderr).to_string()) }
    }

    /// As PostgREST: the login of the request, named arguments, one transaction.
    fn call(&self, user: &str, func: &str, body: &Value) -> (u16, Value) {
        let args = body.as_object().expect("arguments").iter().map(|(k, v)| {
            let v = match v {
                Value::Null => "NULL".into(),
                // p_bill, p_return and p_shift are jsonb; the others are plain values
                Value::String(s) if !["p_bill", "p_return", "p_shift"].contains(&k.as_str()) => quoted(s),
                v => quoted(&v.to_string()),
            };
            format!("{k} => {v}")
        });
        let call = if func == "clients" {
            let row = quoted(&body.to_string());
            let columns = body.as_object().expect("row").keys().cloned().collect::<Vec<_>>().join(",");
            format!("INSERT INTO public.clients ({columns}) SELECT {columns} FROM jsonb_populate_record(NULL::public.clients, {row}) ON CONFLICT (id) DO NOTHING;")
        } else {
            format!("SELECT public.{func}({});", args.collect::<Vec<_>>().join(", "))
        };
        let role = if func == "clients" { "" } else { "SET LOCAL ROLE authenticated;" };
        let sql = format!("BEGIN; {role} SET LOCAL \"request.jwt.claim.sub\" = {0}; SET LOCAL \"request.jwt.claim.role\" = 'authenticated'; {call} COMMIT;", quoted(user));
        match self.run(&sql) {
            Ok(_) if func == "clients" => (201, Value::Null),
            Ok(s) => (200, serde_json::from_str(&s).unwrap_or_else(|e| panic!("{func}: {e}: {s}"))),
            Err(e) => {
                let said = e.split("ERROR:").nth(1).unwrap_or(&e).trim();
                let (state, words) = said.split_once(':').unwrap_or(("", said));
                let words = words.lines().next().unwrap_or_default().trim();
                // PostgREST's "HTTP status codes" for what the functions can raise
                let http = match state {
                    "42501" => 403,
                    "42883" => 404,
                    "23503" | "23505" => 409,
                    "P0001" => 400,
                    s if s.starts_with("53") || s.starts_with("08") => 503,
                    s if ["40", "55", "57", "P0"].iter().any(|c| s.starts_with(c)) => 500,
                    _ => 400,
                };
                (http, json!({"code": state, "message": words}))
            }
        }
    }
}

/// What the till makes of an answer, and the figures and names in it that both servers give.
fn meaning(func: &str, (status, body): &(u16, Value)) -> Value {
    let text = if body.is_null() { String::new() } else { body.to_string() };
    let pick = |names: &[&str]| -> Value {
        names
            .iter()
            .map(|n| {
                let v = body.pointer(n).cloned().unwrap_or(Value::Null);
                // 12.50 and "12.5" are the same amount
                let v = crate::wire::scaled(&v, 4).map_or(v, |x| json!(x));
                let v = match v.as_array() {
                    Some(a) if n == &"/flags" => a.iter().filter(|f| *f != "STOCK_BELOW_ZERO" && *f != "CREDIT_LIMIT_PASSED").cloned().collect(),
                    _ => v,
                };
                (n.to_string(), if n.ends_with("_at") || n.ends_with("_time") { json!(v.as_str().and_then(crate::wire::parse_ts).is_some()) } else { v })
            })
            .collect::<serde_json::Map<_, _>>()
            .into()
    };
    let read: &[&str] = match func {
        "till_register" => &["/device_id", "/kind", "/prefix", "/label", "/series", "/tenant_id", "/server_time"],
        "till_status" => &[
            "/server_time", "/tenant_id", "/user/id", "/offline_days", "/offline_banner_after_hours", "/clock_back_limit_hours", "/clock_warn_minutes", "/sale_time_window",
            "/shop/tax_mode", "/shop/block_negative_stock", "/device/prefix", "/device/label", "/device/kind", "/device/series", "/device/refused_open",
        ],
        "till_process_sale" => &["/sale_id", "/bill_no", "/total", "/gst", "/flags", "/payload_differs", "/server_time"],
        "till_void_sale" => &["/sale_id", "/bill_no", "/voided_at", "/server_time"],
        "till_process_return" => &["/return_id", "/sale_id", "/total_amount", "/server_time"],
        "till_shift_close" => &["/shift_id", "/provisional", "/bills_on_server", "/server_time"],
        _ => &["/shift_id", "/server_time"],
    };
    if ["till_register", "till_status"].contains(&func) && *status == 200 {
        return pick(read);
    }
    match classify(&Reply::Http(*status, text)) {
        Outcome::Confirmed { duplicate, .. } => json!({"confirmed": pick(if func == "clients" { &[] } else { read }), "again": duplicate}),
        Outcome::Refused { code, .. } => json!({"refused": code}),
        Outcome::Stop(_) => json!({"stop": status, "code": body["message"].as_str().and_then(|m| m.split_once(':')).map(|m| m.0)}),
        Outcome::Auth(_) => json!("sign in"),
        Outcome::Retry(_) | Outcome::NeverLeft(_) => json!("again later"),
    }
}

struct Both {
    m: Mock,
    /// Is a return held to what the bill has left, and does it go by the bill's lines (20270253)?
    limit: bool,
    /// Does the server settle the roundings with a bill's last return (20270295)?
    closes: bool,
    pg: Postgres,
    asked: usize,
    differ: Vec<String>,
}

impl Both {
    fn compare(&mut self, what: &str, user: &str, func: &str, body: &Value, mock: (u16, Value)) -> Value {
        let mut real = self.pg.call(user, func, body);
        // Until 20270262 is on main two stock movements of one second can get the same id (five random
        // characters), and the server refuses what was right. Not what is compared here: asked once more.
        if real.1["message"].as_str().is_some_and(|m| m.contains("movement_log_pkey")) {
            println!("two stock movements with one id: {what} was refused and is sent again");
            real = self.pg.call(user, func, body);
        }
        let (a, b) = (meaning(func, &mock), meaning(func, &real));
        self.asked += 1;
        if a != b {
            self.differ.push(format!("{what} ({func})\n    mock   {a}\n    server {b}\n    says   {}\n    sent   {}", real.1["message"], body.to_string().chars().take(700).collect::<String>()));
        }
        real.1
    }
    fn ask_as(&mut self, user: &str, what: &str, func: &str, body: Value) -> Value {
        let mock = self.m.with(|s| s.answer(user, func, &body));
        self.compare(what, user, func, &body, mock)
    }
    fn pg_mode(&self, mode: &str) {
        self.pg.run(&format!("UPDATE business_profile SET tax_mode = '{mode}' WHERE tenant_id = '{TENANT}'")).unwrap();
    }
    fn set_mode(&self, mode: &str) {
        self.m.with(|s| s.tax_mode = mode.into());
        self.pg_mode(mode);
    }
    /// Two requests that reach the server at the same time: which of them is first is not the same
    /// every time, so the two answers are compared as a pair, without the ids. Two returns that are
    /// really there together pass the till function's own look at what is left, and the function below it
    /// stops the second: refused as well, under another code (SERVER_REFUSED), and for that reason only.
    fn at_once(&mut self, what: &str, func: &str, two: [Value; 2]) {
        let real = std::thread::scope(|t| {
            let pg = &self.pg;
            let calls = two.each_ref().map(|body| t.spawn(move || pg.call(OWNER, func, body)));
            calls.map(|c| c.join().expect("psql"))
        });
        let mock = two.each_ref().map(|body| self.m.with(|s| s.answer(OWNER, func, body)));
        let none_left = |x: &(u16, Value)| x.1["message"].as_str().is_some_and(|m| m.starts_with("Only ") && m.ends_with(" left to return on this bill."));
        let pair = |a: &[(u16, Value); 2]| {
            let mut m = a.each_ref().map(|x| {
                let mut m = meaning(func, x);
                if let Some(c) = m.get_mut("confirmed").and_then(Value::as_object_mut) {
                    c.retain(|k, _| k != "/sale_id" && k != "/return_id");
                }
                if func == "till_process_return" && m["refused"] == "SERVER_REFUSED" && none_left(x) {
                    m["refused"] = json!("TILL_RETURN_TOO_MANY");
                }
                m.to_string()
            });
            m.sort();
            m
        };
        self.asked += 2;
        let (a, b) = (pair(&mock), pair(&real));
        if a != b {
            self.differ.push(format!("{what} ({func}, two at once)\n    mock   {a:?}\n    server {b:?}\n    says   {} / {}", real[0].1["message"], real[1].1["message"]));
        }
    }
    fn ask(&mut self, what: &str, func: &str, body: Value) -> Value {
        self.ask_as(OWNER, what, func, body)
    }
}

/// What of the till's own work the server books otherwise, KNOWN and not yet decided or cured. When one
/// of these lines changes, one side has changed: look why, then write the new line here.
///
/// * the cash of a shift: the server does not take off what was paid back in cash (18.82 + 50.85 = 69.67
///   in the first), so it reports a difference where there is none;
/// * a named customer's return has no money back: the server is not told how it went back, so the till
///   offers credit only (`refund_shut`).
///
/// Two shifts with GST on top of the price, one with GST in it, one without GST.
const KNOWN: &str = r#"shift: counted {"UPI": 164.71, "CARD": 87.83, "CASH": 1378.98}, till expects {"UPI": 164.71, "CARD": 87.83, "CASH": 1378.98}, server expects {"UPI": 164.71, "CARD": 87.83, "CASH": 1448.65}, difference {"UPI": 0.00, "CARD": 0.00, "CASH": -69.67}
shift: counted {"UPI": 217.27, "CARD": 91.86, "CASH": 1408.20}, till expects {"UPI": 217.27, "CARD": 91.86, "CASH": 1408.20}, server expects {"UPI": 217.27, "CARD": 91.86, "CASH": 1480.55}, difference {"UPI": 0.00, "CARD": 0.00, "CASH": -72.35}
shift: counted {"UPI": 260.68, "CARD": 91.30, "CASH": 1425.72}, till expects {"UPI": 260.68, "CARD": 91.30, "CASH": 1425.72}, server expects {"UPI": 260.68, "CARD": 91.30, "CASH": 1497.13}, difference {"UPI": 0.00, "CARD": 0.00, "CASH": -71.41}
shift: counted {"UPI": 201.81, "CARD": 89.48, "CASH": 1333.83}, till expects {"UPI": 201.81, "CARD": 89.48, "CASH": 1333.83}, server expects {"UPI": 201.81, "CARD": 89.48, "CASH": 1399.46}, difference {"UPI": 0.00, "CARD": 0.00, "CASH": -65.63}
return: no customer, 18.82, money back: CASH 18.82
return: no customer, 50.85, money back: CASH 50.85
return: customer, 63.84, money back: none
return: no customer, 18.82, money back: CASH 18.82
return: no customer, 53.53, money back: CASH 53.53
return: customer, 60.64, money back: none
return: no customer, 17.88, money back: CASH 17.88
return: no customer, 53.53, money back: CASH 53.53
return: customer, 63.84, money back: none
return: no customer, 16.57, money back: CASH 16.57
return: no customer, 49.06, money back: CASH 49.06
return: customer, 60.15, money back: none
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 153.10, "total": 153.10, "payments": [{"amount": 76.55, "method": "CASH"}, {"amount": 76.55, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 97.58, "total": 97.58, "payments": [{"amount": 48.79, "method": "CASH"}, {"amount": 48.79, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 22.56, "total": 22.56, "payments": [{"amount": 11.28, "method": "CASH"}, {"amount": 11.28, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 161.15, "total": 161.15, "payments": [{"amount": 80.57, "method": "CASH"}, {"amount": 80.58, "method": "CARD"}], "booked_as": "CARD"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 97.57, "total": 97.57, "payments": [{"amount": 48.78, "method": "CASH"}, {"amount": 48.79, "method": "CARD"}], "booked_as": "CARD"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 97.58, "total": 97.58, "payments": [{"amount": 48.79, "method": "CASH"}, {"amount": 48.79, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 21.44, "total": 21.44, "payments": [{"amount": 10.72, "method": "CASH"}, {"amount": 10.72, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 161.16, "total": 161.16, "payments": [{"amount": 80.58, "method": "CASH"}, {"amount": 80.58, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 92.77, "total": 92.77, "payments": [{"amount": 46.38, "method": "CASH"}, {"amount": 46.39, "method": "CARD"}], "booked_as": "CARD"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 22.56, "total": 22.56, "payments": [{"amount": 11.28, "method": "CASH"}, {"amount": 11.28, "method": "CARD"}], "booked_as": "CASH"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 156.39, "total": 156.39, "payments": [{"amount": 78.19, "method": "CASH"}, {"amount": 78.20, "method": "CARD"}], "booked_as": "CARD"}
flag: SALE TENDER_BOOKED_DIFFERENTLY {"paid": 22.56, "total": 22.56, "payments": [{"amount": 11.28, "method": "CASH"}, {"amount": 11.28, "method": "CARD"}], "booked_as": "CASH"}
flag: SHIFT_CLOSE SHIFT_DIFFERENCE {"counted": {"UPI": 164.71, "CARD": 87.83, "CASH": 1378.98}, "difference": {"UPI": 0.00, "CARD": 0.00, "CASH": -69.67}, "provisional": false, "bills_on_till": 12, "bills_on_server": 12, "expected_server": {"UPI": 164.71, "CARD": 87.83, "CASH": 1448.65}}
flag: SHIFT_CLOSE SHIFT_DIFFERENCE {"counted": {"UPI": 201.81, "CARD": 89.48, "CASH": 1333.83}, "difference": {"UPI": 0.00, "CARD": 0.00, "CASH": -65.63}, "provisional": false, "bills_on_till": 12, "bills_on_server": 12, "expected_server": {"UPI": 201.81, "CARD": 89.48, "CASH": 1399.46}}
flag: SHIFT_CLOSE SHIFT_DIFFERENCE {"counted": {"UPI": 217.27, "CARD": 91.86, "CASH": 1408.20}, "difference": {"UPI": 0.00, "CARD": 0.00, "CASH": -72.35}, "provisional": false, "bills_on_till": 12, "bills_on_server": 12, "expected_server": {"UPI": 217.27, "CARD": 91.86, "CASH": 1480.55}}
flag: SHIFT_CLOSE SHIFT_DIFFERENCE {"counted": {"UPI": 260.68, "CARD": 91.30, "CASH": 1425.72}, "difference": {"UPI": 0.00, "CARD": 0.00, "CASH": -71.41}, "provisional": false, "bills_on_till": 12, "bills_on_server": 12, "expected_server": {"UPI": 260.68, "CARD": 91.30, "CASH": 1497.13}}
refunds: []"#;

fn with(body: &Value, changes: &[(&str, Value)]) -> Value {
    let mut b = body.clone();
    for (at, v) in changes {
        let (parent, name) = at.rsplit_once('/').expect("a pointer");
        let p = b.pointer_mut(parent).expect("a place in the body");
        match (name.parse::<usize>(), p.as_array_mut()) {
            (Ok(i), Some(a)) => a[i] = v.clone(),
            _ => p[name] = v.clone(),
        }
    }
    b
}

/// The till's own total of such a bill, if a till can write it: prices in whole paise, no line discount.
fn as_the_till(lines: &[Value], off: &str, mode: &str) -> Option<i64> {
    use crate::bill::{Bill, Line};
    let of = |v: &Value, k: u32| crate::wire::scaled(v, k);
    let lines = lines
        .iter()
        .map(|l| {
            let rate = of(&l["unit_price"], 4)?;
            (rate % 100 == 0 && of(&l["line_discount"], 2) == Some(0)).then_some(())?;
            Some(Line { product_id: 0, name: String::new(), code: String::new(), qty: of(&l["qty"], 3)?, loose: true, rate: rate / 100, tax_bp: u32::try_from(of(&l["gst_rate"], 2)?).ok()?, cost: 0 })
        })
        .collect::<Option<Vec<_>>>()?;
    Some(Bill { lines, discount: of(&json!(off), 2)?, customer_id: None, mode: TaxMode::parse(mode) }.totals().total)
}

/// 450 bills, 150 for each way of GST, with odd quantities, prices, GST rates, discounts and tenders; some
/// come twice, some are taken back in parts, some voided. The same seed gives the same bills.
fn by_chance(b: &mut Both, seed: u64, who: &Value, now: i64, new: &mut dyn FnMut(&[(&str, Value)]) -> Value) {
    assert_ne!(seed, 0, "0 gives nothing but zeros");
    let mut x = seed;
    let mut r = |n: u64| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x % n
    };
    let milli = |q: i64| format!("{}.{:03}", q / 1000, q % 1000);
    let pay = |m: &str| json!([{"method": m, "amount": "100000"}]);
    let before = (b.asked, b.differ.len());
    let (mut refused, mut returns, mut voids, mut figures) = (0, 0, 0, 0);
    b.pg.run("UPDATE inventory_balances SET quantity = 1000000").unwrap();
    for i in 0..450u64 {
        let mode = ["EXCLUSIVE", "INCLUSIVE", "NONE"][(i / 150) as usize];
        if i % 150 == 0 {
            b.set_mode(mode);
        }
        let id = format!("chance-{i:05}");
        let mut left: std::collections::BTreeMap<String, i64> = Default::default();
        let mut lines = Vec::new();
        for _ in 0..1 + r(5) {
            let product = format!("PRD-{:05}", 1 + r(6));
            let q = if r(2) == 0 { 1000 * (1 + r(9)) } else { 1 + r(4999) } as i64;
            let price = match r(3) {
                0 => format!("{}.{:02}", r(500), r(100)),
                1 => format!("{}", 1 + r(900)),
                _ => format!("{}.{:04}", r(90), r(10_000)),
            };
            let paise = (price.parse::<f64>().unwrap() * q as f64 / 10.0) as u64;
            let off = if r(3) == 0 && paise > 2 { r(paise / 2 + 1) } else { 0 };
            *left.entry(product.clone()).or_default() += q;
            let gst = [json!(0), json!(5), json!(12), json!(18), json!(28), json!("0.25"), json!(3)][r(7) as usize].clone();
            lines.push(json!({"product_id": product, "qty": milli(q), "unit_price": price, "line_discount": format!("{}.{:02}", off / 100, off % 100), "gst_rate": gst}));
        }
        let off = if r(2) == 0 { "0".to_string() } else { format!("{}.{:02}", r(60), r(100)) };
        let named = r(3) == 0;
        let pays = match (named, r(if named { 3 } else { 2 })) {
            (true, 0) => json!([{"method": "CREDIT", "amount": "1"}]),
            (true, 1) => json!([{"method": "CASH", "amount": "5"}, {"method": "CREDIT", "amount": "1"}]),
            (false, 1) => pay("UPI"),
            _ => pay("CASH"),
        };
        let till = as_the_till(&lines, &off, mode);
        let bill = new(&[
            ("/p_bill/sale_id", json!(id)), ("/p_bill/bill_discount", json!(off)), ("/p_bill/lines", Value::Array(lines)), ("/p_bill/client_total", till.map_or(Value::Null, |t| json!(crate::wire::money(t)))),
            ("/p_bill/customer_id", if named { who.clone() } else { json!("") }), ("/p_bill/payments", pays),
        ]);
        let sold = b.ask(&format!("seed {seed}, {mode}, bill {i}"), "till_process_sale", bill.clone());
        if sold["ok"] != true {
            refused += 1;
            continue;
        }
        if let Some(t) = till {
            figures += 1;
            assert_eq!(crate::wire::scaled(&sold["total"], 2), Some(t), "seed {seed}, {mode}, bill {i}: the till's total: {sold}");
        }
        if r(8) == 0 {
            b.ask(&format!("seed {seed}, bill {i} again"), "till_process_sale", bill);
        }
        for n in 0..r(4) {
            let mut back = Vec::new();
            for (product, l) in left.iter_mut().filter(|x| *x.1 > 0) {
                if r(3) != 0 {
                    let q = if r(3) == 0 { *l } else { 1 + r(*l as u64) as i64 };
                    *l -= q;
                    back.push(json!({"product_id": product, "qty": milli(q)}));
                }
            }
            if !back.is_empty() {
                returns += 1;
                b.ask(&format!("seed {seed}, {mode}, bill {i}, return {n}"), "till_process_return", json!({"p_return": {"return_id": format!("{id}-back-{n}"), "sale_id": id, "returned_at": crate::wire::iso(now, 330), "reason": null, "lines": back, "client_total": null}}));
            }
        }
        if r(5) == 0 {
            voids += 1;
            for what in ["void", "void again"] {
                b.ask(&format!("seed {seed}, {mode}, bill {i}, {what}"), "till_void_sale", json!({"p_sale_id": id, "p_reason": null}));
            }
        }
    }
    println!("seed {seed}: 450 bills ({refused} refused; {figures} as a till could write them, with its total to the paisa), {returns} returns, {voids} voids: {} requests, {} differ", b.asked - before.0, b.differ.len() - before.1);
}

/// 450 bills as the till writes them (each product once, prices in whole paise, no line discount), taken
/// back in up to three parts, with the refund the till works out: the server has to book the same, to the
/// paisa, and flag none. Except where the till stops at what was paid for the bill: before 20270253 the server
/// books its own figure, a paisa or a few more, and flags it. With it the server stops there too. Those are counted.
fn refunds_by_chance(b: &mut Both, seed: u64, now: i64, new: &mut dyn FnMut(&[(&str, Value)]) -> Value) {
    use crate::bill::{Bill, Line};
    let mut x = seed;
    let mut r = |n: u64| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x % n
    };
    let milli = |q: i64| format!("{}.{:03}", q / 1000, q % 1000);
    b.pg.run("UPDATE inventory_balances SET quantity = 1000000").unwrap();
    let flags = |b: &Both| b.pg.run("SELECT count(*) FROM till_bill_exceptions WHERE op = 'RETURN' AND kind <> 'REFUSED'").unwrap();
    let (before, mut asked, mut stopped, mut most) = (flags(b).trim().parse::<i64>().unwrap(), 0, 0, 0);
    for i in 0..450u64 {
        let mode = ["EXCLUSIVE", "INCLUSIVE", "NONE"][(i / 150) as usize];
        if i % 150 == 0 {
            b.set_mode(mode);
        }
        let lines: Vec<Line> = (0..1 + r(6))
            .map(|p| {
                let loose = r(2) == 0;
                let qty = if loose { 1 + r(4999) } else { 1000 * (1 + r(9)) } as i64;
                Line { product_id: p as u32 + 1, name: String::new(), code: String::new(), qty, loose, rate: 1 + r(60_000) as i64, tax_bp: [0, 500, 1200, 1800, 2800][r(5) as usize], cost: 0 }
            })
            .collect();
        let mut bill = Bill { lines, discount: 0, customer_id: None, mode: TaxMode::parse(mode) };
        let gross = bill.totals().gross as u64;
        bill.discount = [0, r(gross / 3 + 1), r(gross + 1)][r(3) as usize] as i64;
        if bill.totals().total < 0 {
            continue;
        }
        let sid = |l: &Line| format!("PRD-{:05}", l.product_id);
        let sold: Vec<Value> = bill.lines.iter().map(|l| json!({"product_id": sid(l), "qty": milli(l.qty), "unit_price": crate::wire::money(l.rate), "gst_rate": l.tax_bp / 100})).collect();
        let (id, total) = (format!("back-{i:05}"), crate::wire::money(bill.totals().total));
        let pays = json!([{"method": "CASH", "amount": total}]);
        let what = format!("seed {seed}, {mode}, refunds of bill {i}");
        let said = b.ask(&what, "till_process_sale", new(&[
            ("/p_bill/sale_id", json!(id)), ("/p_bill/bill_discount", json!(crate::wire::money(bill.discount))), ("/p_bill/lines", Value::Array(sold)), ("/p_bill/client_total", json!(total)),
            ("/p_bill/customer_id", json!("")), ("/p_bill/payments", pays),
        ]));
        assert!(said["ok"] == true && said["flags"] == json!([]), "{what}: {said}");
        let mut left: Vec<i64> = bill.lines.iter().map(|l| l.qty).collect();
        let mut given = 0;
        for n in 0..1 + r(3) {
            let back: Vec<i64> = left.iter().zip(&bill.lines).map(|(left, l)| match r(3) {
                0 => 0,
                1 => *left,
                _ if l.loose => r(*left as u64 + 1) as i64,
                _ => 1000 * r(*left as u64 / 1000 + 1) as i64,
            }).collect();
            if back.iter().all(|q| *q == 0) {
                continue;
            }
            left.iter_mut().zip(&back).for_each(|(l, q)| *l -= q);
            let last = b.closes && left.iter().all(|l| *l == 0);
            let gives: i64 = bill.refund(&back, given, last).iter().sum();
            let own = if last { gives } else { bill.refund_rule(&back).iter().sum() };
            // the server has the same limit since 20270253
            let books = if b.limit { gives } else { own };
            given += gives;
            let lines: Vec<Value> = bill.lines.iter().zip(&back).enumerate().filter(|x| *x.1 .1 > 0).map(|(at, (l, q))| json!({"product_id": sid(l), "qty": milli(*q), "line_no": at + 1})).collect();
            // as `wire` writes it, with the keys the server does not read yet
            let said = b.ask(&format!("{what}, part {n}"), "till_process_return", json!({"p_return": {"return_id": format!("{id}-{n}"), "sale_id": id, "returned_at": crate::wire::iso(now, 330), "reason": null, "lines": lines, "client_total": crate::wire::money(gives), "bill_no": "C1/26-27/1", "refund_method": "CASH", "device_id": "till-1", "shift_id": "eeeeeeee-0000-4000-8000-000000000099", "tax_mode": mode}}));
            assert!(said["ok"] == true, "{what}, part {n}: {said}");
            assert_eq!(crate::wire::scaled(&said["total_amount"], 2), Some(books), "{what}, part {n}: {bill:?} {back:?}");
            asked += 1;
            stopped += i64::from(gives < own);
            most = most.max(own - gives);
        }
    }
    assert_eq!(flags(b).trim().parse::<i64>().unwrap(), before + if b.limit { 0 } else { stopped }, "flagged: only where the till stops at what was paid and the server does not");
    println!("seed {seed}: {asked} refunds, the same to the paisa in the till and on the server; {stopped} of them would be more than was paid (by {most} paise at most): there the till gives less, and the server {}", if b.limit { "stops there too" } else { "flags it" });
}

#[test]
#[ignore = "needs the local Postgres of supabase/tests/till_mock_local.sh"]
fn the_mock_answers_as_the_server_does() {
    let port = std::env::var("TILL_PG_PORT").expect("run supabase/tests/till_mock_local.sh");
    assert_ne!(port, "5432");
    let pg = Postgres { psql: std::env::var("TILL_PSQL").unwrap_or("psql".into()), port, db: std::env::var("TILL_PG_DB").unwrap_or("rules".into()) };
    let m = Mock::start(5);
    m.seed_catalogue(40);
    // the same shop on both sides
    let mut sql = format!(
        "SET session_replication_role = replica;
         INSERT INTO tenants (id, name, plan, status) VALUES ('{TENANT}', 'Mock Kirana', 'PRO', 'ACTIVE'), ('{OTHER_TENANT}', 'Other', 'PRO', 'ACTIVE');
         INSERT INTO users (id, name, tenant_id, roles) VALUES ('{OWNER}', 'Owner', '{TENANT}', ARRAY['OWNER']), ('{OTHER_OWNER}', 'Other', '{OTHER_TENANT}', ARRAY['OWNER']);
         INSERT INTO business_profile (id, tenant_id, name, tax_mode) VALUES ('{TENANT}', '{TENANT}', 'Mock Kirana', 'EXCLUSIVE');
         INSERT INTO accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('CASH1', '{TENANT}', 'Cash', 'CASH', 0, true), ('UPI1', '{TENANT}', 'UPI', 'UPI', 0, false);
         INSERT INTO inventory_locations (id, tenant_id, name, type) VALUES ('{PLACE}', '{TENANT}', 'Shop', 'WAREHOUSE');
         INSERT INTO gl_accounts (tenant_id, code, name, type, category, normal_balance)
           SELECT t.id, a.code, a.code, a.type, a.type, a.side FROM tenants t, (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
             ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(code, type, side);\n"
    );
    m.with(|s| {
        for p in s.table_mut("products").iter() {
            let (id, name) = (p["id"].as_str().unwrap(), p["name"].as_str().unwrap());
            sql += &format!(
                "INSERT INTO products (id, tenant_id, name, \"costPrice\", \"sellingPrice\", \"taxRate\") VALUES ('{id}', '{TENANT}', '{name}', 5, 10, 0);
                 INSERT INTO inventory_balances (location_id, product_id, quantity, tenant_id) VALUES ('{PLACE}', '{id}', 100, '{TENANT}');\n"
            );
        }
        s.heard = Some(Vec::new());
    });
    pg.run(&sql).unwrap_or_else(|e| panic!("the shop: {e}"));

    // ---- a real till works against the mock; the server gets the very same requests
    let dir = std::env::temp_dir().join(format!("till-realserver-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let now = SystemClock { offset_minutes: 330 }.now();
    let mut s = crate::secure::open_till_store(&dir, &key_source(&dir), now.unix).unwrap();
    let mut h = crate::sync::start(test_spec(&dir, &m.url, fast_knobs()).unwrap()).unwrap();
    h.sign_in(EMAIL.into(), PASSWORD.into());
    assert!(wait(&h, Duration::from_secs(10), |s| s.phase == Phase::Linked && s.pulls > 0), "{:?}", h.status());
    let owner = Cashier { id: 1, name: "Selftest".into(), role: Role::Owner };
    let mut bills = Vec::new();
    let mut modes = vec![(0, "EXCLUSIVE")];
    for (round, mode) in (0u64..).zip(["EXCLUSIVE", "EXCLUSIVE", "INCLUSIVE", "NONE"]) {
        if modes.last().map(|m| m.1) != Some(mode) {
            // the shop changes its GST way: the till hears of it when it is started again
            h.stop();
            modes.push((m.with(|s| { s.tax_mode = mode.into(); s.heard.as_ref().map_or(0, Vec::len) }), mode));
            h = crate::sync::start(test_spec(&dir, &m.url, fast_knobs()).unwrap()).unwrap();
            let prices = |s: &crate::store::SqlStore| s.conn().query_row("SELECT count(*) FROM sync_marks WHERE tbl = 'products' AND cur_upd IS NULL", [], |r| r.get::<_, i64>(0)) == Ok(1);
            assert!(wait(&h, Duration::from_secs(20), |_| s.tax_mode() == TaxMode::parse(mode) && prices(&s)), "{mode}: {:?}", h.status());
        }
        s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 100_000, count_skipped: false }).unwrap();
        let c = s.add_customer(&format!("Customer {round}"), &format!("987654321{round}"), "", now).unwrap();
        let ps = s.search_products("Item", 40).0;
        for i in 0..12 {
            let pick: Vec<_> = ps.iter().skip(i as usize * 2).take(1 + (i % 3) as usize).cloned().collect();
            bills.push(sell(&mut s, &pick, (i % 4 == 0).then_some(c.id), i + round * 12).unwrap());
        }
        let first = round as usize * 12;
        s.void_bill(&bills[first + 2].id, &owner, "wrong item", now).unwrap();
        for part in [1, 5, 8] {
            let b = &bills[first + part];
            let back: Vec<i64> = b.bill.lines.iter().map(|l| if l.loose { 100 } else { 1000 }).collect();
            s.save_return(now, &b.id, &back, crate::store::first_refund(b.bill.customer_id.is_some())).unwrap();
        }
        s.close_shift(s.expected_cash(), "", now).unwrap();
        h.wake();
        assert!(wait(&h, Duration::from_secs(20), |_| owed(&s) == 0), "{:?}", h.status());
    }
    h.stop();
    let heard = m.with(|s| s.heard.take()).unwrap();
    let closes = std::env::var("TILL_CLOSING").is_ok_and(|f| !f.is_empty());
    let limit = pg.run("SELECT count(*) FROM pg_proc WHERE proname = 'sales_return_refund_capped'").unwrap().trim() != "0";
    m.with(|s| (s.bill_gst_way, s.no_limit_on_returns) = (closes, !limit));
    let mut b = Both { m, limit, closes, pg, asked: 0, differ: Vec::new() };
    let kinds: std::collections::BTreeMap<&str, usize> = heard.iter().fold(Default::default(), |mut k, x| {
        *k.entry(x.1.as_str()).or_default() += 1;
        k
    });
    println!("the till's own requests: {kinds:?}");
    for f in ["till_register", "till_status", "till_shift_open", "till_process_sale", "till_void_sale", "till_process_return", "till_shift_close", "clients"] {
        assert!(kinds.contains_key(f), "{f} was not asked");
    }
    for (i, (user, func, body, mock)) in heard.iter().enumerate() {
        if let Some((_, mode)) = modes.iter().find(|(at, _)| *at == i) {
            b.pg_mode(mode);
        }
        b.compare("the till's own", user, func, body, mock.clone());
    }
    // what the server wrote down of the till's own two shifts
    let own = b.pg.run("SELECT 'shift: counted ' || counted::text || ', till expects ' || expected_client::text || ', server expects ' || expected_server::text || ', difference ' || difference::text FROM till_shift_sessions ORDER BY opened_at, id;
        SELECT 'return: ' || CASE WHEN r.client_id IS NULL THEN 'no customer' ELSE 'customer' END || ', ' || r.total_amount || ', money back: ' || COALESCE((SELECT f.method || ' ' || f.amount FROM client_refunds f WHERE f.return_id = r.id), 'none') FROM sales_returns r ORDER BY r.created_at;
        SELECT 'flag: ' || op || ' ' || kind || ' ' || detail::text FROM till_bill_exceptions ORDER BY op, kind, bill_no, detail::text;").unwrap();
    let own = format!("{own}\nrefunds: {:?}", b.m.with(|s| s.refund_differs.clone()));
    println!("{own}");
    b.set_mode("EXCLUSIVE");
    let one = |f: &str, n: usize| heard.iter().filter(|x| x.1 == f).nth(n).unwrap().2.clone();
    let mut n = 900;
    let fy = now.fy();
    // a new bill like the till's second: an id and a number of its own, whole pieces, paid by UPI
    let base = one("till_process_sale", 1);
    let mut new = |changes: &[(&str, Value)]| {
        n += 1;
        let fresh = with(&base, &[("/p_bill/sale_id", json!(format!("test-bill-{n}"))), ("/p_bill/bill_no", json!(format!("C1/{fy}/{n}")))]);
        with(&fresh, changes)
    };

    // ---- bills
    b.ask("a new bill", "till_process_sale", new(&[]));
    b.ask("the same bill again", "till_process_sale", base.clone());
    b.ask("again with another quantity", "till_process_sale", with(&base, &[("/p_bill/lines/0/qty", json!("9"))]));
    b.ask("again with another payment", "till_process_sale", with(&base, &[("/p_bill/payments/0/method", json!("CARD"))]));
    b.ask("a voided bill again", "till_process_sale", one("till_process_sale", 2));
    b.ask("a number that is on another bill", "till_process_sale", new(&[("/p_bill/bill_no", base["p_bill"]["bill_no"].clone())]));
    for no in ["0", "007", "x", "12345678901"] {
        b.ask(&format!("bill number {no}"), "till_process_sale", new(&[("/p_bill/bill_no", json!(format!("C1/{fy}/{no}")))]));
    }
    for no in [json!(format!("C9/{fy}/1")), json!(format!("W/{fy}/1")), json!("C1/19-20/1"), json!("C1/1"), json!("1"), json!(""), Value::Null] {
        b.ask(&format!("bill number {no}"), "till_process_sale", new(&[("/p_bill/bill_no", no.clone())]));
    }
    for dev in [json!("cccccccc-0000-4000-8000-000000000001"), json!("till-1"), Value::Null] {
        b.ask(&format!("device {dev}"), "till_process_sale", new(&[("/p_bill/device_id", dev.clone())]));
    }
    b.ask_as(OTHER_OWNER, "another shop's login", "till_process_sale", new(&[]));
    b.ask_as(OTHER_OWNER, "another shop's login, an id that is taken", "till_process_sale", base.clone());
    b.ask("a customer nobody sent", "till_process_sale", new(&[("/p_bill/customer_id", json!("nobody-1"))]));
    b.ask("no customer", "till_process_sale", new(&[("/p_bill/customer_id", json!(""))]));
    b.ask("a product nobody has", "till_process_sale", new(&[("/p_bill/lines/0/product_id", json!("PRD-99999"))]));
    b.ask("a line without a product", "till_process_sale", new(&[("/p_bill/lines/0/product_id", Value::Null)]));
    let line = base["p_bill"]["lines"][0].clone();
    for (what, lines) in [("no lines", json!([])), ("lines that are none", json!("x")), ("501 lines", Value::Array(vec![line.clone(); 501]))] {
        b.ask(what, "till_process_sale", new(&[("/p_bill/lines", lines)]));
    }
    for (what, at, v) in [
        ("quantity 0", "qty", json!("0")), ("quantity -1", "qty", json!("-1")), ("quantity x", "qty", json!("x")), ("no quantity", "qty", Value::Null), ("quantity 1e3", "qty", json!("1e3")),
        ("quantity as a number", "qty", json!(2)), ("price -1", "unit_price", json!("-1")), ("price 0", "unit_price", json!("0")), ("no price", "unit_price", Value::Null),
        ("GST -5", "gst_rate", json!(-5)), ("GST 101", "gst_rate", json!(101)), ("no GST", "gst_rate", Value::Null), ("a line discount", "line_discount", json!("1")),
    ] {
        b.ask(what, "till_process_sale", new(&[(&format!("/p_bill/lines/0/{at}"), v)]));
    }
    for shift in [json!("dddddddd-0000-4000-8000-000000000001"), json!("shift-0001"), Value::Null] {
        b.ask(&format!("shift {shift}"), "till_process_sale", new(&[("/p_bill/shift_id", shift.clone())]));
    }
    let pay = |m: &str, a: &str| json!([{"method": m, "amount": a}]);
    for (what, p) in [
        ("credit without a customer", pay("CREDIT", "100000")), ("paid too little, no customer", pay("CASH", "0.01")), ("not paid, no customer", json!([])), ("paid too much", pay("CASH", "100000")),
        ("a method nobody knows", pay("BITCOIN", "1")), ("a payment of -1", pay("CASH", "-1")), ("payments that are none", json!("x")),
    ] {
        b.ask(what, "till_process_sale", new(&[("/p_bill/payments", p)]));
    }
    let who = heard.iter().find(|x| x.1 == "clients").unwrap().2["id"].clone();
    b.ask("part on credit, for a customer", "till_process_sale", new(&[("/p_bill/customer_id", who.clone()), ("/p_bill/payments", json!([{"method": "UPI", "amount": "1"}, {"method": "CREDIT", "amount": "1"}]))]));
    for (what, at, v) in [
        ("another total", "client_total", json!("1.00")), ("a total that is none", "client_total", json!("x")), ("no total", "client_total", Value::Null),
        ("a discount that is none", "bill_discount", json!("x")), ("a discount larger than the bill", "bill_discount", json!("99999")), ("a discount of -1", "bill_discount", json!("-1")),
        ("no time", "billed_at", Value::Null), ("a time that is none", "billed_at", json!("yesterday")), ("70 days old", "billed_at", json!(crate::wire::iso(now.unix - 70 * 86_400, 330))),
        ("a day ahead", "billed_at", json!(crate::wire::iso(now.unix + 86_400, 330))), ("offline: yes", "offline", json!("yes")), ("cash of -1 handed over", "cash_tendered", json!("-1")),
        ("a place nobody has", "location_id", json!("cccccccc-0000-4000-8000-000000000009")), ("more than the stock", "lines", json!([with(&line, &[("/qty", json!("5000"))])])),
    ] {
        b.ask(what, "till_process_sale", new(&[(&format!("/p_bill/{at}"), v)]));
    }
    b.ask("more than the stock, paid", "till_process_sale", new(&[("/p_bill/lines", json!([with(&line, &[("/qty", json!("5000"))])])), ("/p_bill/payments", pay("CASH", "100000"))]));
    for id in [json!("short"), json!("with a space"), json!("-starts-wrong"), Value::Null] {
        b.ask(&format!("bill id {id}"), "till_process_sale", new(&[("/p_bill/sale_id", id.clone())]));
    }
    b.ask("a bill that is none", "till_process_sale", json!({"p_bill": "x"}));
    let sent = new(&[("/p_bill/bill_no", base["p_bill"]["bill_no"].clone())]);
    b.ask("refused", "till_process_sale", sent.clone());
    b.ask("refused, and again the same", "till_process_sale", sent.clone());
    b.ask("refused, then with a free number", "till_process_sale", with(&sent, &[("/p_bill/bill_no", json!(format!("C1/{fy}/2000")))]));

    // The lines of a bill are kept as sent, in that order: by this the till sees that a bill was edited
    // (`SqlStore::other_lines`), and by this a return's `line_no` is the bill's line.
    let mut n = 0;
    for x in heard.iter().filter(|x| x.1 == "till_process_sale") {
        let id = x.2["p_bill"]["sale_id"].as_str().unwrap();
        let sent: Vec<String> = x.2["p_bill"]["lines"].as_array().unwrap().iter().enumerate().map(|(i, l)| format!("{} {} {:?} {:?}", i + 1, l["product_id"].as_str().unwrap(), crate::wire::scaled(&l["qty"], 6).unwrap(), crate::wire::scaled(&l["unit_price"], 6).unwrap())).collect();
        let kept = b.pg.run(&format!("SELECT string_agg(line_no || ' ' || product_id || ' ' || trunc(quantity * 1000000) || ' ' || trunc(rate * 1000000), ',' ORDER BY line_no) FROM sale_items WHERE sale_id = '{id}' AND deleted_at IS NULL")).unwrap();
        if !kept.is_empty() {
            assert_eq!(kept, sent.join(","), "{id}");
            n += 1;
        }
    }
    assert!(n > 20, "{n}");

    // ---- voids and returns
    let void = |id: &str| json!({"p_sale_id": id, "p_reason": null});
    b.ask("a void again", "till_void_sale", one("till_void_sale", 0));
    b.ask("a void of nothing", "till_void_sale", void("nothing-0001"));
    b.ask("a void without an id", "till_void_sale", void(""));
    b.ask_as(OTHER_OWNER, "another shop's void", "till_void_sale", void(base["p_bill"]["sale_id"].as_str().unwrap()));
    let back = one("till_process_return", 0);
    b.ask("a void after a return", "till_void_sale", void(back["p_return"]["sale_id"].as_str().unwrap()));
    b.ask("a return again", "till_process_return", back.clone());
    let back = one("till_process_return", 1);
    let mut k = 0;
    let mut again = |changes: &[(&str, Value)]| {
        k += 1;
        with(&with(&back, &[("/p_return/return_id", json!(format!("test-return-{k}")))]), changes)
    };
    b.ask("a return of more than is left", "till_process_return", again(&[("/p_return/lines/0/qty", json!("50"))]));
    b.ask("a return on a void", "till_process_return", again(&[("/p_return/sale_id", one("till_void_sale", 0)["p_sale_id"].clone())]));
    b.ask("a return on nothing", "till_process_return", again(&[("/p_return/sale_id", json!("nothing-0001"))]));
    b.ask("a return of another product", "till_process_return", again(&[("/p_return/lines/0/product_id", json!("PRD-00039"))]));
    for q in [json!("0"), json!("-1"), json!("x"), Value::Null] {
        b.ask(&format!("a return of {q}"), "till_process_return", again(&[("/p_return/lines/0/qty", q.clone())]));
    }
    b.ask("a return of nothing", "till_process_return", again(&[("/p_return/lines", json!([]))]));
    b.ask("a return without an id", "till_process_return", again(&[("/p_return/return_id", json!("short"))]));
    b.ask("a return that is none", "till_process_return", json!({"p_return": "x"}));
    b.ask("a new bill to take back", "till_process_sale", new(&[("/p_bill/sale_id", json!("test-bill-back")), ("/p_bill/lines", json!([with(&line, &[("/qty", json!("3"))])]))]));
    let some = |id: &str, q: &str, total: &str| json!({"p_return": {"return_id": id, "sale_id": "test-bill-back", "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": [{"product_id": line["product_id"], "qty": q}], "client_total": total}});
    b.ask("a refund the server works out otherwise", "till_process_return", some("test-back-1", "1", "1.00"));
    b.ask("the rest", "till_process_return", some("test-back-2", "2", "1.00"));
    b.ask("one more", "till_process_return", some("test-back-3", "1", "1.00"));

    // each way of GST, with a bill discount and one product on two lines, taken back in parts
    let of = |p: &str, q: &str, price: &str, off: &str, gst: u32| json!({"product_id": p, "qty": q, "unit_price": price, "line_discount": off, "gst_rate": gst});
    for mode in ["EXCLUSIVE", "INCLUSIVE", "NONE"] {
        b.set_mode(mode);
        for (j, off) in ["0", "7.77"].into_iter().enumerate() {
            let id = format!("test-{mode}-{j}");
            let lines = json!([of("PRD-00001", "3", "33.33", "0", 5), of("PRD-00002", "1.255", "47.35", "1.10", 18), of("PRD-00001", "2", "31.17", "0.55", 5), of("PRD-00003", "7", "9.99", "0", 12)]);
            let sold = b.ask(&format!("{mode}, {off} off"), "till_process_sale", new(&[("/p_bill/sale_id", json!(id)), ("/p_bill/bill_discount", json!(off)), ("/p_bill/lines", lines), ("/p_bill/client_total", Value::Null), ("/p_bill/payments", pay("CASH", "1000"))]));
            assert_eq!(sold["ok"], true, "{sold}");
            for (n, back) in [[("PRD-00001", "1"), ("PRD-00002", "0.333")], [("PRD-00001", "3"), ("PRD-00003", "2")], [("PRD-00002", "0.922"), ("PRD-00003", "5")]].iter().enumerate() {
                let lines: Vec<Value> = back.iter().map(|(p, q)| json!({"product_id": p, "qty": q})).collect();
                let body = json!({"p_return": {"return_id": format!("{id}-back-{n}"), "sale_id": id, "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": lines, "client_total": null}});
                let given = b.ask(&format!("{mode}, {off} off, part {n} back"), "till_process_return", body);
                assert_eq!(given["ok"], true, "{given}");
            }
        }
    }
    // What the till says and today's server does not read: `tax_mode` on a bill; `line_no`, `bill_no`,
    // `refund_method`, `device_id`, `shift_id` and `tax_mode` on a return. Whatever stands there, right or absurd, the
    // answer has the same figures. When the server reads one of them, this is where it shows.
    for mode in ["EXCLUSIVE", "INCLUSIVE", "NONE"] {
        b.set_mode(mode);
        let mut said = Vec::new();
        for (n, way) in [Value::Null, json!("EXCLUSIVE"), json!("INCLUSIVE"), json!("NONE"), json!(7)].into_iter().enumerate() {
            let id = format!("test-unread-{mode}-{n}");
            let lines = json!([of("PRD-00001", "3", "33.33", "0", 5), of("PRD-00002", "1.255", "47.35", "0", 18)]);
            let mut bill = new(&[("/p_bill/sale_id", json!(id)), ("/p_bill/bill_discount", json!("7.77")), ("/p_bill/lines", lines), ("/p_bill/client_total", Value::Null), ("/p_bill/payments", pay("CASH", "1000")), ("/p_bill/tax_mode", way.clone())]);
            let mut back = json!({"p_return": {"return_id": format!("{id}-back"), "sale_id": id, "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "client_total": null, "lines": [{"product_id": "PRD-00002", "qty": "0.333", "line_no": if n == 1 { json!(2) } else { json!("x") }}],
                "bill_no": "another", "refund_method": (["CASH", "CREDIT", "CARD", "UPI", ""][n]), "device_id": "nobody", "shift_id": 5, "tax_mode": way}});
            if n == 0 {
                // as a till that does not know the keys
                bill["p_bill"].as_object_mut().unwrap().remove("tax_mode");
                let r = back["p_return"].as_object_mut().unwrap();
                ["bill_no", "refund_method", "device_id", "shift_id", "tax_mode"].iter().for_each(|k| drop(r.remove(*k)));
                r["lines"][0].as_object_mut().unwrap().remove("line_no");
            }
            let sold = b.ask(&format!("{mode}, a bill sold as {way}"), "till_process_sale", bill);
            let given = b.ask(&format!("{mode}, its return"), "till_process_return", back);
            assert!(sold["ok"] == true && given["ok"] == true, "{sold} {given}");
            // the stock goes down from one to the next: that flag is not of the key
            let flags: Vec<&Value> = sold["flags"].as_array().unwrap().iter().filter(|f| *f != "STOCK_BELOW_ZERO").collect();
            said.push(json!([sold["total"], sold["gst"], flags, given["total_amount"]]));
        }
        assert!(said.iter().all(|x| *x == said[0]), "{mode}: a key that was not read is read now: {said:?}");
    }
    // Refused, and the owner has it sent again: written anew, with `tax_mode`, which the first try did not
    // have. To the server that is a first bill, refused or booked on its merits, and never "another copy".
    b.set_mode("EXCLUSIVE");
    let sold = [("/p_bill/sale_id", json!("test-resend")), ("/p_bill/lines", json!([of("PRD-00001", "1", "17.91", "0", 18)])), ("/p_bill/client_total", json!("17.91")), ("/p_bill/payments", pay("CASH", "17.91"))];
    let first = new(&sold);
    let anew = with(&first, &[("/p_bill/tax_mode", json!("INCLUSIVE"))]);
    let rows = |b: &Both| b.pg.run("SELECT string_agg(kind || ' ' || COALESCE(code, '') || ' ' || status || ' x' || attempts, ', ' ORDER BY kind) FROM till_bill_exceptions WHERE ref_id = 'test-resend' AND kind <> 'STOCK_BELOW_ZERO'").unwrap();
    // the answer to the first is lost: the same text again
    for (n, (what, body)) in [("sold with GST in the price", &first), ("the same text again", &first), ("written anew", &anew)].into_iter().enumerate() {
        let said = b.ask(what, "till_process_sale", body.clone());
        assert_eq!((said["refused"] == true, said["code"].as_str()), (true, Some("TILL_UNPAID_NEEDS_CUSTOMER")), "{what}: {said}");
        assert_eq!(rows(&b), format!("REFUSED TILL_UNPAID_NEEDS_CUSTOMER OPEN x{}", n + 1), "{what}");
    }
    b.set_mode("INCLUSIVE");
    let said = b.ask("written anew, and the shop has the bill's way", "till_process_sale", anew.clone());
    assert!(said["ok"] == true && said["duplicate"] == false && said["flags"].as_array().unwrap().iter().all(|f| *f == "STOCK_BELOW_ZERO") && crate::wire::scaled(&said["total"], 2) == Some(1_791), "{said}");
    assert_eq!(rows(&b), "REFUSED TILL_UNPAID_NEEDS_CUSTOMER RESOLVED x3", "settled, and no row for another copy");
    // a repeat of what was booked: the same text is a plain repeat, another text is a row for the owner
    for (body, differs) in [(&anew, false), (&first, true)] {
        let said = b.ask("booked already", "till_process_sale", body.clone());
        assert!(said["duplicate"] == true && said["payload_differs"] == differs, "{said}");
        assert_eq!(rows(&b).contains("DUPLICATE_DIFFERS"), differs);
    }
    // One product on two lines at two prices. The till gives back the line's own price; the server takes the
    // first line's and says so to the owner, until 20270253: then it books the line that the till names.
    b.set_mode("NONE");
    b.ask("a product at 10 and at 8", "till_process_sale", new(&[("/p_bill/sale_id", json!("test-two-prices")), ("/p_bill/lines", json!([of("PRD-00001", "1", "10", "0", 0), of("PRD-00001", "1", "8", "0", 0)])), ("/p_bill/client_total", json!("18")), ("/p_bill/payments", pay("CASH", "18"))]));
    let two = b.ask("the one at 8 back", "till_process_return", json!({"p_return": {"return_id": "test-two-prices-back", "sale_id": "test-two-prices", "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": [{"product_id": "PRD-00001", "qty": "1", "line_no": 2}], "client_total": "8.00"}}));
    let flag = |b: &Both, id: &str| b.pg.run(&format!("SELECT code || ' ' || (detail ->> 'client_total')::numeric(9,2) || ' ' || (detail ->> 'server_total')::numeric(9,2) || COALESCE(' ' || (detail ->> 'limited_by'), '') FROM till_bill_exceptions WHERE ref_id = '{id}'")).unwrap();
    let known = if b.limit { (Some(800), "") } else { (Some(1_000), "TOTAL_DIFFERS 8.00 10.00") };
    assert_eq!((crate::wire::scaled(&two["total_amount"], 2), flag(&b, "test-two-prices-back").as_str()), known, "the refund of one line of two prices is another now");
    // A walk-in bill of 168.00 that the web edited to less money: with 20270253 no more goes back than was paid.
    // Then the goods of a bill that has less left than they are worth.
    for (n, (paid, status, booked)) in [("60", "PARTIAL", 6_000), ("0", "UNPAID", 0), ("168", "PAID", 11_800)].into_iter().enumerate() {
        let (id, back) = (format!("test-paid-{n}"), format!("test-paid-{n}-back"));
        b.ask("a walk-in bill", "till_process_sale", new(&[("/p_bill/sale_id", json!(id)), ("/p_bill/lines", json!([of("PRD-00001", "1", "118", "0", 0), of("PRD-00002", "1", "50", "0", 0)])), ("/p_bill/client_total", json!("168")), ("/p_bill/payments", pay("CASH", "168"))]));
        b.pg.run(&format!("UPDATE sales SET \"paidAmount\" = {paid}, \"paymentStatus\" = '{status}' WHERE id = '{id}'")).unwrap();
        b.m.with(|s| {
            let row = s.table_mut("sales").iter_mut().find(|r| r["id"] == id.as_str()).unwrap();
            (row["paidAmount"], row["paymentStatus"]) = (json!(paid), json!(status));
        });
        let said = b.ask(&format!("one of two back, {paid} paid"), "till_process_return", json!({"p_return": {"return_id": back, "sale_id": id, "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": [{"product_id": "PRD-00001", "qty": "1", "line_no": 1}], "client_total": "118.00"}}));
        let cut = b.limit && booked < 11_800;
        let expect = if cut { (Some(booked), format!("REFUND_CUT 118.00 {} PAID", crate::wire::money(booked))) } else { (Some(11_800), String::new()) };
        assert_eq!((crate::wire::scaled(&said["total_amount"], 2), flag(&b, &back)), expect, "{paid} paid");
        let cuts = b.m.with(|s| s.refund_cuts.iter().filter(|c| c.ends_with(", PAID")).count());
        assert_eq!(cuts, if b.limit { (n + 1).min(2) } else { 0 }, "{paid} paid");
    }
    // the shop changes its GST way between the bill and the return
    for (n, (from, to)) in [("EXCLUSIVE", "INCLUSIVE"), ("INCLUSIVE", "EXCLUSIVE"), ("EXCLUSIVE", "NONE")].into_iter().enumerate() {
        b.set_mode(from);
        let id = format!("test-mode-{n}");
        b.ask(&format!("a bill with GST {from}"), "till_process_sale", new(&[("/p_bill/sale_id", json!(id)), ("/p_bill/lines", json!([of("PRD-00001", "3", "100", "0", 18)])), ("/p_bill/client_total", Value::Null), ("/p_bill/payments", pay("CASH", "1000"))]));
        b.set_mode(to);
        b.ask(&format!("its return when the shop has GST {to}"), "till_process_return", json!({"p_return": {"return_id": format!("{id}-back"), "sale_id": id, "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": [{"product_id": "PRD-00001", "qty": "1"}], "client_total": null}}));
    }

    // goods that end in half a paisa and a discount of the whole: with GST the total is a paisa below
    // zero and the books refuse it; without GST the discount stops at the exact goods. The till
    // follows its own total: it refuses the first two (`Msg::BelowZero`) and saves the third
    for (mode, ok) in [("EXCLUSIVE", false), ("INCLUSIVE", false), ("NONE", true)] {
        b.set_mode(mode);
        let said = b.ask(&format!("{mode}, all of 0.3 x 10.05 off"), "till_process_sale", new(&[("/p_bill/lines", json!([of("PRD-00001", "0.3", "10.05", "0", 5)])), ("/p_bill/bill_discount", json!("3.02")), ("/p_bill/client_total", Value::Null), ("/p_bill/payments", json!([]))]));
        assert_eq!(said["ok"] == true, ok, "{mode}: {said}");
    }
    // goods in whole paise: a bill of exactly zero is booked, in every way of GST
    let some = json!([of("PRD-00001", "3", "33.33", "0", 5), of("PRD-00002", "1", "47.35", "0", 18), of("PRD-00003", "7", "9.99", "0", 12)]);
    for mode in ["EXCLUSIVE", "INCLUSIVE", "NONE"] {
        b.set_mode(mode);
        for (what, lines, off) in [("one line", json!([of("PRD-00001", "1", "10", "0", 18)]), "10"), ("three lines", some.clone(), "217.27")] {
            for customer in [json!(""), who.clone()] {
                let changes = [("/p_bill/lines", lines.clone()), ("/p_bill/bill_discount", json!(off)), ("/p_bill/client_total", json!("0")), ("/p_bill/payments", json!([])), ("/p_bill/customer_id", customer.clone())];
                let said = b.ask(&format!("{mode}, all of {what} off"), "till_process_sale", new(&changes));
                assert!(said["ok"] == true && crate::wire::scaled(&said["total"], 2) == Some(0), "{mode}, {what}: {said}");
                // it moves the goods and no money
                let id = quoted(said["sale_id"].as_str().unwrap());
                let booked = b.pg.run(&format!("SELECT (SELECT count(*) FROM sale_items WHERE sale_id = {id}) || ' ' || (SELECT count(*) FROM account_transactions WHERE ref_id = {id}) || ' ' || (SELECT count(*) FROM movement_log m WHERE m::text LIKE '%' || {id} || '%')")).unwrap();
                let n = lines.as_array().unwrap().len();
                assert_eq!(booked, format!("{n} 0 {n}"), "{mode}, {what}: lines, rows in the cash book, stock moves");
                // the goods come back: no money either
                let back = json!({"p_return": {"return_id": format!("{}-back", said["sale_id"].as_str().unwrap()), "sale_id": said["sale_id"], "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": [{"product_id": lines[0]["product_id"], "qty": "1"}], "client_total": "0"}});
                let back = b.ask(&format!("{mode}, one of {what} back"), "till_process_return", back);
                assert!(back["ok"] == true && crate::wire::scaled(&back["total_amount"], 2) == Some(0), "{mode}, {what}: {back}");
            }
        }
    }
    b.set_mode("EXCLUSIVE");
    // the till does not round to the rupee; if one did, the server books its own total and flags it
    let goods = json!([of("PRD-00001", "1", "99.55", "0", 0)]);
    for (total, paid) in [("100.00", "100.00"), ("99.00", "99.00")] {
        let changes = [("/p_bill/lines", goods.clone()), ("/p_bill/client_total", json!(total)), ("/p_bill/payments", pay("CASH", paid)), ("/p_bill/customer_id", who.clone())];
        b.ask(&format!("99.55 rounded to {total}"), "till_process_sale", new(&changes));
    }

    // ---- two at once
    for i in 0..4 {
        let bill = new(&[("/p_bill/sale_id", json!(format!("test-twice-{i}"))), ("/p_bill/lines", json!([with(&line, &[("/qty", json!("3"))])]))]);
        b.at_once("the same bill", "till_process_sale", [bill.clone(), bill]);
        let (one, two) = (new(&[]), new(&[]));
        let two = with(&two, &[("/p_bill/bill_no", one["p_bill"]["bill_no"].clone())]);
        b.at_once("two bills with one number", "till_process_sale", [one, two]);
        b.at_once("two bills", "till_process_sale", [new(&[]), new(&[])]);
        let back = |n: u32, q: &str| json!({"p_return": {"return_id": format!("test-twice-{i}-back-{n}"), "sale_id": format!("test-twice-{i}"), "returned_at": crate::wire::iso(now.unix, 330), "reason": null, "lines": [{"product_id": line["product_id"], "qty": q}], "client_total": null}});
        b.at_once("the same return", "till_process_return", [back(0, "1"), back(0, "1")]);
        b.at_once("two returns of more than is left together", "till_process_return", [back(1, "2"), back(2, "2")]);
    }

    // ---- bills by chance
    if let Some(seed) = std::env::var("TILL_SEED").ok().filter(|s| !s.is_empty()) {
        let seed = seed.parse().expect("TILL_SEED is a number above 0");
        by_chance(&mut b, seed, &who, now.unix, &mut new);
        refunds_by_chance(&mut b, seed, now.unix, &mut new);
    }
    b.set_mode("EXCLUSIVE");

    // ---- shifts
    let (open, close) = (one("till_shift_open", 0), one("till_shift_close", 0));
    b.ask("a shift again", "till_shift_open", open.clone());
    let id = |i: u32| json!(format!("eeeeeeee-0000-4000-8000-{i:012}"));
    b.ask("a shift with another kind of id", "till_shift_open", with(&open, &[("/p_shift/shift_id", json!("shift-0001"))]));
    b.ask("a shift of a till nobody has", "till_shift_open", with(&open, &[("/p_shift/shift_id", id(1)), ("/p_shift/device_id", json!("cccccccc-0000-4000-8000-000000000001"))]));
    b.ask("a shift with cash of -1", "till_shift_open", with(&open, &[("/p_shift/shift_id", id(2)), ("/p_shift/opening_cash", json!("-1"))]));
    b.ask("a shift without a time", "till_shift_open", with(&open, &[("/p_shift/shift_id", id(3)), ("/p_shift/opened_at", Value::Null)]));
    b.ask_as(OTHER_OWNER, "another shop's shift", "till_shift_open", open.clone());
    b.ask("a close again", "till_shift_close", close.clone());
    b.ask("a close of nothing", "till_shift_close", with(&close, &[("/p_shift/shift_id", id(9))]));
    b.ask("a close with another kind of id", "till_shift_close", with(&close, &[("/p_shift/shift_id", json!("shift-0001"))]));
    b.ask("a shift for the closes", "till_shift_open", with(&open, &[("/p_shift/shift_id", id(4))]));
    b.ask("a count that is none", "till_shift_close", with(&close, &[("/p_shift/shift_id", id(4)), ("/p_shift/counted", json!({"CASH": "x"}))]));
    b.ask("a close without a time", "till_shift_close", with(&close, &[("/p_shift/shift_id", id(4)), ("/p_shift/closed_at", Value::Null)]));
    let early = with(&close, &[("/p_shift/shift_id", id(4)), ("/p_shift/bills_on_till", json!(1))]);
    b.ask("a close before its bill", "till_shift_close", early.clone());
    b.ask("the bill after its close", "till_process_sale", new(&[("/p_bill/shift_id", id(4))]));
    b.ask("the close once more", "till_shift_close", early);

    // ---- customers, the till itself
    let c = heard.iter().find(|x| x.1 == "clients").unwrap().2.clone();
    b.ask("a customer again", "clients", c);
    let device = open["p_shift"]["device_id"].clone();
    b.ask("the till again", "till_register", json!({"p_device_id": device, "p_label": "Counter 9"}));
    b.ask("a second till", "till_register", json!({"p_device_id": "cccccccc-0000-4000-8000-000000000002", "p_label": null}));
    b.ask("a till with a label", "till_register", json!({"p_device_id": "cccccccc-0000-4000-8000-000000000003", "p_label": "Counter 3"}));
    b.ask("a till without an id", "till_register", json!({"p_device_id": null, "p_label": null}));
    b.ask("a till with another kind of id", "till_register", json!({"p_device_id": "till-1", "p_label": null}));
    b.ask_as(OTHER_OWNER, "the same PC in another shop", "till_register", json!({"p_device_id": device, "p_label": null}));
    b.ask("status", "till_status", json!({"p_device_id": device}));
    b.ask("status of a till nobody has", "till_status", json!({"p_device_id": "cccccccc-0000-4000-8000-000000000001"}));

    let _ = std::fs::remove_dir_all(&dir);
    println!("{} requests to both, {} answers differ", b.asked, b.differ.len());
    assert!(b.differ.is_empty(), "\n{}", b.differ.join("\n"));
    assert_eq!(own, KNOWN, "the known differences are others now: see KNOWN");
}
