//! Browser binding for `bookledger-core`. ONE function: a bill as JSON in, the core's
//! totals as JSON out. It only converts and calls `bill::server_rule`; there is no
//! arithmetic here. It never panics across the boundary: bad input comes back as
//! `{"ok":false,"error":{"code":..,"message":..}}`, and the bounds below keep every
//! figure inside the core's integer types.
//!
//! In:
//! ```json
//! { "tax_mode": "INCLUSIVE" | "EXCLUSIVE" | "NONE",
//!   "bill_discount_paise": 1000,
//!   "lines": [ { "qty_milli": 1500, "price_e4": 620000,
//!                "line_discount_paise": 0, "gst_bp": 500 } ] }
//! ```
//! (quantity in thousandths, unit price in 1/10,000 rupee, discounts in paise, GST rate
//! in basis points: 5% = 500.)
//!
//! Out (every figure integer paise, as a decimal STRING so JavaScript cannot lose a
//! digit):
//! ```json
//! { "ok": true, "totals": { "subtotal": "..", "discount": "..", "taxable": "..",
//!   "gst": "..", "cgst": "..", "sgst": "..", "total": "..",
//!   "shares": [".."], "rate_e4": [".."] } }
//! ```

use bookledger_core::bill::{server_rule, RuleLine, TaxMode, PAISA};
use bookledger_core::money::{halves, round_div};
use serde::{Deserialize, Serialize};
use wasm_bindgen::prelude::wasm_bindgen;

/// Bounds that keep every intermediate inside i128 and every result inside i64.
const MAX_LINES: usize = 2_000;
const MAX_QTY_MILLI: i64 = 100_000_000; // 100,000 units
const MAX_PRICE_E4: i64 = 100_000_000_000; // ₹1 crore a unit
const MAX_PAISE: i64 = 10_000_000_000_000; // ₹1,000 crore

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BillIn {
    tax_mode: String,
    #[serde(default)]
    bill_discount_paise: i64,
    lines: Vec<LineIn>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LineIn {
    qty_milli: i64,
    price_e4: i64,
    #[serde(default)]
    line_discount_paise: i64,
    gst_bp: u32,
}

#[derive(Serialize)]
struct TotalsOut {
    subtotal: String,
    discount: String,
    taxable: String,
    gst: String,
    cgst: String,
    sgst: String,
    total: String,
    shares: Vec<String>,
    rate_e4: Vec<String>,
}

#[derive(Serialize)]
struct ErrorOut {
    code: &'static str,
    message: String,
}

#[derive(Serialize)]
#[serde(untagged)]
enum Reply {
    Ok { ok: bool, totals: TotalsOut },
    Err { ok: bool, error: ErrorOut },
}

fn err(code: &'static str, message: impl Into<String>) -> Reply {
    Reply::Err { ok: false, error: ErrorOut { code, message: message.into() } }
}

fn mode_of(s: &str) -> Option<TaxMode> {
    // Exact codes only: the core's own `TaxMode::parse` treats anything unknown as
    // INCLUSIVE, which would hide a mapping fault on the caller's side.
    match s {
        "INCLUSIVE" => Some(TaxMode::Inclusive),
        "EXCLUSIVE" => Some(TaxMode::Exclusive),
        "NONE" => Some(TaxMode::None),
        _ => None,
    }
}

fn convert(input: &str) -> Result<(Vec<RuleLine>, i64, TaxMode), Reply> {
    let bill: BillIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    let mode = mode_of(&bill.tax_mode).ok_or_else(|| err("BAD_INPUT", format!("tax_mode {:?} is not INCLUSIVE, EXCLUSIVE or NONE", bill.tax_mode)))?;
    if bill.lines.len() > MAX_LINES {
        return Err(err("BAD_INPUT", format!("more than {MAX_LINES} lines")));
    }
    if !(0..=MAX_PAISE).contains(&bill.bill_discount_paise) {
        return Err(err("BAD_INPUT", "bill_discount_paise out of range"));
    }
    let mut lines = Vec::with_capacity(bill.lines.len());
    for (i, l) in bill.lines.iter().enumerate() {
        if !(1..=MAX_QTY_MILLI).contains(&l.qty_milli) {
            return Err(err("BAD_INPUT", format!("line {i}: qty_milli out of range")));
        }
        if !(0..=MAX_PRICE_E4).contains(&l.price_e4) {
            return Err(err("BAD_INPUT", format!("line {i}: price_e4 out of range")));
        }
        if !(0..=MAX_PAISE).contains(&l.line_discount_paise) {
            return Err(err("BAD_INPUT", format!("line {i}: line_discount_paise out of range")));
        }
        if l.gst_bp > 10_000 {
            return Err(err("BAD_INPUT", format!("line {i}: gst_bp above 10000")));
        }
        lines.push(RuleLine { qty_milli: l.qty_milli, price_e4: l.price_e4, line_discount: l.line_discount_paise, gst_bp: l.gst_bp });
    }
    Ok((lines, bill.bill_discount_paise, mode))
}

/// The binding's whole job, callable from native tests.
pub fn bill_totals_json(input: &str) -> String {
    let reply = match convert(input) {
        Err(e) => e,
        Ok((lines, disc, mode)) => {
            let r = server_rule(&lines, disc, mode);
            let (cgst, sgst) = halves(r.gst);
            Reply::Ok {
                ok: true,
                totals: TotalsOut {
                    subtotal: r.subtotal.to_string(),
                    // The discount the core applied, to the paisa (as `Bill::totals`).
                    discount: round_div(r.discount_exact, PAISA).to_string(),
                    taxable: r.taxable.to_string(),
                    gst: r.gst.to_string(),
                    cgst: cgst.to_string(),
                    sgst: sgst.to_string(),
                    total: r.total.to_string(),
                    shares: r.shares.iter().map(|s| s.to_string()).collect(),
                    rate_e4: r.rate_e4.iter().map(|s| s.to_string()).collect(),
                },
            }
        }
    };
    serde_json::to_string(&reply).unwrap_or_else(|_| r#"{"ok":false,"error":{"code":"INTERNAL","message":"could not write the reply"}}"#.to_string())
}

/// `bill_totals(json) -> json`. See the crate notes for both shapes.
#[wasm_bindgen]
pub fn bill_totals(input: &str) -> String {
    bill_totals_json(input)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_contract_example() {
        // EXCLUSIVE ₹100 at 18% + ₹50 at 5%, ₹10 off -> GST 19.13, total 159.13
        let out = bill_totals_json(r#"{"tax_mode":"EXCLUSIVE","bill_discount_paise":1000,"lines":[
            {"qty_milli":1000,"price_e4":1000000,"gst_bp":1800},
            {"qty_milli":1000,"price_e4":500000,"line_discount_paise":0,"gst_bp":500}]}"#);
        assert_eq!(
            out,
            r#"{"ok":true,"totals":{"subtotal":"15000","discount":"1000","taxable":"14000","gst":"1913","cgst":"957","sgst":"956","total":"15913","shares":["667","333"],"rate_e4":["1000000","500000"]}}"#
        );
    }

    #[test]
    fn bad_input_is_an_error_not_a_panic() {
        for bad in [
            "",
            "not json",
            r#"{"tax_mode":"inclusive","lines":[]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":0,"price_e4":1,"gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1,"price_e4":-1,"gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1,"price_e4":1,"gst_bp":10001}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1,"price_e4":1,"gst_bp":-5}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1.5,"price_e4":1,"gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","bill_discount_paise":-1,"lines":[]}"#,
            r#"{"tax_mode":"NONE","lines":[],"extra":1}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":99999999999999999999,"price_e4":1,"gst_bp":0}]}"#,
        ] {
            let out = bill_totals_json(bad);
            assert!(out.starts_with(r#"{"ok":false,"error":{"code":""#), "{bad} -> {out}");
        }
    }

    #[test]
    fn the_largest_bill_allowed_does_not_overflow() {
        let line = format!(r#"{{"qty_milli":{MAX_QTY_MILLI},"price_e4":{MAX_PRICE_E4},"line_discount_paise":0,"gst_bp":2800}}"#);
        let lines = vec![line; MAX_LINES].join(",");
        for mode in ["INCLUSIVE", "EXCLUSIVE", "NONE"] {
            let out = bill_totals_json(&format!(r#"{{"tax_mode":"{mode}","bill_discount_paise":{MAX_PAISE},"lines":[{lines}]}}"#));
            assert!(out.starts_with(r#"{"ok":true"#), "{mode}");
        }
    }
}
