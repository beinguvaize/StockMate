//! Golden cases produced by the web app's own functions (golden/make_golden.mjs).
//! Writes ../evidence/b3_golden_report.txt. Fails on any mismatch that is not
//! a proven float artefact on the web side (exact value sits on a half-paisa boundary).

use b3_db::gst::*;
use b3_db::money::Q;
use serde_json::Value;

fn q(v: &Value) -> Q {
    match v {
        Value::Null => Q::zero(),
        Value::Number(n) => Q::parse(&n.to_string()).unwrap_or_else(|| {
            // serde may print 1e-5 style; go via f64 shortest repr
            let f = n.as_f64().unwrap();
            Q::parse(&format!("{f}")).expect("num")
        }),
        Value::String(s) => Q::parse(s).unwrap_or(Q::zero()),
        Value::Bool(b) => Q::int(*b as i128),
        _ => panic!("bad number {v}"),
    }
}
fn js_paise(v: &Value) -> i64 {
    let f = v.as_f64().unwrap();
    (f * 100.0).round() as i64
}

struct Check {
    fails: Vec<String>,
    float_artefacts: Vec<String>,
}

impl Check {
    fn money(&mut self, case: &str, field: &str, exact: Q, got: i64, want: &Value) {
        let w = js_paise(want);
        if got == w {
            return;
        }
        // Is the web's figure the float rendering of a value that sits on a half-paisa boundary?
        let wf = want.as_f64().unwrap();
        let boundary = (exact.to_f64() * 100.0).fract().abs();
        let on_half = (boundary - 0.5).abs() < 1e-6;
        let msg = format!("{case} :: {field}: rust={got} paise (exact {:.6}) web={wf} ({w} paise)", exact.to_f64());
        if on_half && (got - w).abs() == 1 {
            self.float_artefacts.push(msg + " -- exact value is x.xx5: Postgres/exact rounds away from zero, JS float renders it below the half");
        } else {
            self.fails.push(msg);
        }
    }
}

#[test]
fn golden_cases_match_web() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/golden/web_golden.json");
    let doc: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let cases = doc["cases"].as_array().unwrap();
    let mut c = Check { fails: vec![], float_artefacts: vec![] };
    let mut counts: std::collections::BTreeMap<String, (usize, usize)> = Default::default();
    let mut line_checks = 0usize;
    let (mut compat_total, mut compat_pass, mut compat_fail) = (0usize, 0usize, Vec::<String>::new());
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let kind = if case["random"].as_bool() == Some(true) { "random-doc".to_string() } else { case["kind"].as_str().unwrap().to_string() };
        let before = c.fails.len() + c.float_artefacts.len();
        let i = &case["input"];
        let e = &case["expect"];
        match case["kind"].as_str().unwrap() {
            "doc" => {
                let gst_on = i["gstOn"].as_bool().unwrap();
                let mode = if gst_on { TaxMode::parse(i["mode"].as_str().unwrap()) } else { TaxMode::None };
                let lines: Vec<LineIn> = i["lines"].as_array().unwrap().iter().map(|l| LineIn {
                    qty: q(&l["qty"]), rate: q(&l["rate"]), discount_percent: q(&l["disc"]), discount_abs: Q::zero(),
                    tax_rate: if gst_on { q(&l["taxRate"]) } else { Q::zero() },
                }).collect();
                let g = calculate_gst(&lines, i["shop"].as_str().unwrap(), i["party"].as_str().unwrap(), mode);
                for (f, exact, got) in [
                    ("subtotal", g.lines.iter().fold(Q::zero(), |a, l| a + l.gross), g.subtotal),
                    ("discount", g.lines.iter().fold(Q::zero(), |a, l| a + l.discount), g.discount),
                    ("taxable", g.lines.iter().fold(Q::zero(), |a, l| a + l.taxable), g.taxable),
                    ("cgst", g.lines.iter().fold(Q::zero(), |a, l| a + l.cgst), g.cgst),
                    ("sgst", g.lines.iter().fold(Q::zero(), |a, l| a + l.sgst), g.sgst),
                    ("igst", g.lines.iter().fold(Q::zero(), |a, l| a + l.igst), g.igst),
                    ("totalTax", g.lines.iter().fold(Q::zero(), |a, l| a + l.cgst + l.sgst + l.igst), g.total_tax),
                    ("roundOff", g.round_off_exact, g.round_off),
                    ("grandTotal", Q::paise(g.grand_total), g.grand_total),
                ] {
                    c.money(name, f, exact, got, &e[f]);
                }
                {
                    let fl: Vec<(f64, f64, f64, f64, f64)> = i["lines"].as_array().unwrap().iter().map(|l| (
                        l["qty"].as_f64().unwrap_or(0.0), l["rate"].as_f64().unwrap_or(0.0), l["disc"].as_f64().unwrap_or(0.0), 0.0,
                        if gst_on { l["taxRate"].as_f64().unwrap_or(0.0) } else { 0.0 })).collect();
                    let (per, tot) = calculate_gst_webcompat(&fl, i["shop"].as_str().unwrap(), i["party"].as_str().unwrap(), mode);
                    compat_total += 1;
                    let names = ["subtotal", "discount", "taxable", "cgst", "sgst", "igst", "totalTax", "roundOff", "grandTotal"];
                    let mut ok = names.iter().zip(tot).all(|(f, v)| js_paise(&e[*f]) == v);
                    for (lo, le) in per.iter().zip(e["lines"].as_array().unwrap()) {
                        for (k, f) in ["taxable", "cgst", "sgst", "igst"].iter().enumerate() {
                            if le[*f].as_f64().unwrap().to_bits() != lo[k].to_bits() { ok = false; }
                        }
                    }
                    if ok { compat_pass += 1 } else { if compat_fail.is_empty() { eprintln!("DBG {name} {per:?} {tot:?} {}", e); } compat_fail.push(name.to_string()) }
                }
                let fin = document_final_total(g.grand_total, q(&i["charges"]), q(&i["billDiscount"]));
                c.money(name, "final", Q::paise(fin), fin, &e["final"]);
                for (k, (lo, le)) in g.lines.iter().zip(e["lines"].as_array().unwrap()).enumerate() {
                    for (f, v) in [("taxable", lo.taxable), ("cgst", lo.cgst), ("sgst", lo.sgst), ("igst", lo.igst)] {
                        line_checks += 1;
                        c.money(name, &format!("line{k}.{f}"), v, v.paise_r(), &le[f]);
                    }
                }
            }
            "odisc" => {
                let vals: Vec<Q> = i["values"].as_array().unwrap().iter().map(q).collect();
                let (d, shares) = order_discount_shares(&vals, q(&i["discount"]));
                c.money(name, "discount", Q::paise(d), d, &e["discount"]);
                for (k, (s, w)) in shares.iter().zip(e["shares"].as_array().unwrap()).enumerate() {
                    c.money(name, &format!("share{k}"), Q::paise(*s), *s, w);
                }
                if shares.len() != e["shares"].as_array().unwrap().len() { c.fails.push(format!("{name}: share count")); }
            }
            "billdisc" => {
                let ls = i["lines"].as_array().unwrap();
                let vals: Vec<Q> = ls.iter().map(|l| q(&l["qty"]) * q(&l["rate"])).collect();
                let (_, shares) = order_discount_shares(&vals, q(&i["billDiscount"]));
                for (k, (s, w)) in shares.iter().zip(e["shares"].as_array().unwrap()).enumerate() {
                    c.money(name, &format!("share{k}"), Q::paise(*s), *s, w);
                }
                let lines: Vec<LineIn> = ls.iter().zip(&shares).map(|(l, s)| LineIn {
                    qty: q(&l["qty"]), rate: q(&l["rate"]), discount_percent: Q::zero(), discount_abs: Q::paise(*s), tax_rate: q(&l["taxRate"]),
                }).collect();
                let g = calculate_gst(&lines, "Karnataka", "Karnataka", TaxMode::Exclusive);
                for (f, got) in [("taxable", g.taxable), ("cgst", g.cgst), ("sgst", g.sgst), ("totalTax", g.total_tax), ("roundOff", g.round_off), ("grandTotal", g.grand_total)] {
                    c.money(name, f, Q::paise(got), got, &e[f]);
                }
            }
            "purchase" => {
                let b = &i["business"];
                let bus = Business {
                    gst_no: b["gst_no"].as_str().unwrap_or("").into(),
                    state_code: b["state_code"].as_str().unwrap_or("").into(),
                    tax_mode: b["tax_mode"].as_str().unwrap_or("").into(),
                    registration_type: b["gst_registration_type"].as_str().unwrap_or("").into(),
                };
                let rate = if i["rate"].is_null() { None } else { Some(q(&i["rate"])) };
                let t = purchase_line_tax(q(&i["amount"]), rate, &bus, i["supplierGstin"].as_str().unwrap_or(""), i["inclusive"].as_bool());
                for (k, w) in e.as_object().unwrap() {
                    let ok = match k.as_str() {
                        "recorded" => w.as_bool() == Some(t.recorded),
                        "interstate" => w.as_bool() == Some(t.interstate),
                        "itcEligible" => w.as_bool() == Some(t.itc_eligible),
                        "taxRate" => if w.is_null() { t.tax_rate.is_none() } else { t.tax_rate.map(|r| r == q(w)).unwrap_or(false) },
                        "supplierGstin" => w.as_str().map(String::from) == t.supplier_gstin,
                        "placeOfSupply" => w.as_str().map(String::from) == t.place_of_supply,
                        "taxable" => js_paise(w) == t.taxable,
                        "cgst" => js_paise(w) == t.cgst,
                        "sgst" => js_paise(w) == t.sgst,
                        "igst" => js_paise(w) == t.igst,
                        "tax" => js_paise(w) == t.tax,
                        "billTotal" => js_paise(w) == t.bill_total,
                        "stockAmount" => js_paise(w) == t.stock_amount,
                        "taxOnTop" => js_paise(w) == t.tax_on_top,
                        other => { c.fails.push(format!("{name}: unknown field {other}")); true }
                    };
                    if !ok { c.fails.push(format!("{name} :: {k}: rust={t:?} web={w}")); }
                }
            }
            k => panic!("kind {k}"),
        }
        let ent = counts.entry(kind).or_default();
        ent.1 += 1;
        if c.fails.len() + c.float_artefacts.len() == before { ent.0 += 1; }
    }
    let mut rep = String::new();
    let total: usize = counts.values().map(|v| v.1).sum();
    let pass: usize = counts.values().map(|v| v.0).sum();
    rep.push_str(&format!("golden cases: {pass}/{total} pass exactly ({line_checks} per-line GST figures checked)\n"));
    for (k, (p, n)) in &counts { rep.push_str(&format!("  {k:<12} {p}/{n}\n")); }
    rep.push_str(&format!("\nhard mismatches: {}\n", c.fails.len()));
    for f in &c.fails { rep.push_str(&format!("  FAIL {f}\n")); }
    rep.push_str(&format!("\nweb float artefacts (exact engine rounds the true half-paisa away from zero): {}\n", c.float_artefacts.len()));
    for f in &c.float_artefacts { rep.push_str(&format!("  DIFF {f}\n")); }
    rep.push_str(&format!("\nweb-compat f64 engine (bit-identical per-line floats + toFixed totals): {compat_pass}/{compat_total} doc carts; fails: {compat_fail:?}\n"));
    let out = concat!(env!("CARGO_MANIFEST_DIR"), "/../evidence/b3_golden_report.txt");
    std::fs::write(out, &rep).unwrap();
    println!("{rep}");
    assert!(c.fails.is_empty(), "hard mismatches, see report");
    assert!(compat_fail.is_empty(), "web-compat engine differs from the browser");
}
