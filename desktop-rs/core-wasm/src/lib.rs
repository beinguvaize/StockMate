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
//! Optional, for the web's bills (stage 2; old inputs work and answer as before):
//! - a line may give `"price": "33.333333333333336"` (plain decimal text, at most 18
//!   decimals) INSTEAD of `price_e4`, for a packet price divided by its size; such a
//!   line takes no `line_discount_paise`;
//! - `"delivery_fee": "40.00"` (plain decimal text, rupees) and `"service_charge_bp": 1000`
//!   (10% of the item total before discount), which the server has no fields for; they
//!   follow the web POS (see `bookledger_core::wide`).
//!
//! Out (every figure integer paise, as a decimal STRING so JavaScript cannot lose a
//! digit):
//! ```json
//! { "ok": true, "totals": { "subtotal": "..", "discount": "..", "taxable": "..",
//!   "gst": "..", "cgst": "..", "sgst": "..", "total": "..",
//!   "shares": [".."], "rate_e4": [".."],
//!   "delivery": "..", "service": "..",
//!   "by_rate": [ { "gst_bp": 500, "taxable": "..", "gst": ".." } ] } }
//! ```
//! `delivery`, `service` and `by_rate` were added in stage 2 (`by_rate`: one entry per GST
//! rate, lowest first, empty for NONE; see `bookledger_core::wide`). Every figure, old
//! and new, comes from `wide::wide_rule`, which gives `bill::server_rule`'s figures on
//! the inputs stage 1 accepted (tested in the core).

use bookledger_core::bill::TaxMode;
use bookledger_core::money::halves;
use bookledger_core::wide::{wide_rule, Charges, Dec, WideLine};
use serde::{Deserialize, Serialize};
use wasm_bindgen::prelude::wasm_bindgen;

/// Bounds that keep every intermediate inside i128 and every result inside i64.
const MAX_LINES: usize = 2_000;
const MAX_QTY_MILLI: i64 = 100_000_000; // 100,000 units
const MAX_PRICE_E4: i64 = 100_000_000_000; // ₹1 crore a unit
const MAX_PAISE: i64 = 10_000_000_000_000; // ₹1,000 crore
/// Digits before the point in a `price` (₹1 crore a unit, as MAX_PRICE_E4) and a fee.
const MAX_PRICE_INT_DIGITS: usize = 8;
const MAX_FEE_INT_DIGITS: usize = 11;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BillIn {
    tax_mode: String,
    #[serde(default)]
    bill_discount_paise: i64,
    lines: Vec<LineIn>,
    #[serde(default)]
    delivery_fee: Option<String>,
    #[serde(default)]
    service_charge_bp: u32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LineIn {
    qty_milli: i64,
    #[serde(default)]
    price_e4: Option<i64>,
    #[serde(default)]
    price: Option<String>,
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
    delivery: String,
    service: String,
    by_rate: Vec<RateOut>,
}

#[derive(Serialize)]
struct RateOut {
    gst_bp: u32,
    taxable: String,
    gst: String,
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

fn convert(input: &str) -> Result<(Vec<WideLine>, i64, TaxMode, Charges), Reply> {
    let bill: BillIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    let mode = mode_of(&bill.tax_mode).ok_or_else(|| err("BAD_INPUT", format!("tax_mode {:?} is not INCLUSIVE, EXCLUSIVE or NONE", bill.tax_mode)))?;
    if bill.lines.len() > MAX_LINES {
        return Err(err("BAD_INPUT", format!("more than {MAX_LINES} lines")));
    }
    if !(0..=MAX_PAISE).contains(&bill.bill_discount_paise) {
        return Err(err("BAD_INPUT", "bill_discount_paise out of range"));
    }
    if bill.service_charge_bp > 10_000 {
        return Err(err("BAD_INPUT", "service_charge_bp above 10000"));
    }
    let delivery_fee = match &bill.delivery_fee {
        None => Dec::zero(),
        Some(s) => Dec::parse(s, MAX_FEE_INT_DIGITS).ok_or_else(|| err("BAD_INPUT", "delivery_fee is not a plain decimal of at most 18 decimals"))?,
    };
    let mut lines = Vec::with_capacity(bill.lines.len());
    for (i, l) in bill.lines.iter().enumerate() {
        if !(1..=MAX_QTY_MILLI).contains(&l.qty_milli) {
            return Err(err("BAD_INPUT", format!("line {i}: qty_milli out of range")));
        }
        let price = match (l.price_e4, &l.price) {
            (Some(p), None) => {
                if !(0..=MAX_PRICE_E4).contains(&p) {
                    return Err(err("BAD_INPUT", format!("line {i}: price_e4 out of range")));
                }
                Dec::from_e4(p)
            }
            (None, Some(s)) => {
                if l.line_discount_paise != 0 {
                    return Err(err("BAD_INPUT", format!("line {i}: a `price` line takes no line_discount_paise")));
                }
                Dec::parse(s, MAX_PRICE_INT_DIGITS).ok_or_else(|| err("BAD_INPUT", format!("line {i}: price is not a plain decimal of at most 18 decimals")))?
            }
            _ => return Err(err("BAD_INPUT", format!("line {i}: give price_e4 or price, not both or neither"))),
        };
        if !(0..=MAX_PAISE).contains(&l.line_discount_paise) {
            return Err(err("BAD_INPUT", format!("line {i}: line_discount_paise out of range")));
        }
        if l.gst_bp > 10_000 {
            return Err(err("BAD_INPUT", format!("line {i}: gst_bp above 10000")));
        }
        lines.push(WideLine { qty_milli: l.qty_milli, price, line_discount: l.line_discount_paise, gst_bp: l.gst_bp });
    }
    Ok((lines, bill.bill_discount_paise, mode, Charges { delivery_fee, service_charge_bp: bill.service_charge_bp }))
}

/// The binding's whole job, callable from native tests.
pub fn bill_totals_json(input: &str) -> String {
    let reply = match convert(input) {
        Err(e) => e,
        Ok((lines, disc, mode, charges)) => {
            let r = wide_rule(&lines, disc, mode, &charges);
            let (cgst, sgst) = halves(r.gst);
            Reply::Ok {
                ok: true,
                totals: TotalsOut {
                    subtotal: r.subtotal.to_string(),
                    // The discount the core applied, to the paisa (as `Bill::totals`).
                    discount: r.discount.to_string(),
                    taxable: r.taxable.to_string(),
                    gst: r.gst.to_string(),
                    cgst: cgst.to_string(),
                    sgst: sgst.to_string(),
                    total: r.total.to_string(),
                    shares: r.shares.iter().map(|s| s.to_string()).collect(),
                    rate_e4: r.rate_e4.iter().map(|s| s.to_string()).collect(),
                    delivery: r.delivery.to_string(),
                    service: r.service.to_string(),
                    by_rate: r.by_rate.iter().map(|x| RateOut { gst_bp: x.gst_bp, taxable: x.taxable.to_string(), gst: x.gst.to_string() }).collect(),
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
            r#"{"ok":true,"totals":{"subtotal":"15000","discount":"1000","taxable":"14000","gst":"1913","cgst":"957","sgst":"956","total":"15913","shares":["667","333"],"rate_e4":["1000000","500000"],"delivery":"0","service":"0","by_rate":[{"gst_bp":500,"taxable":"4667","gst":"233"},{"gst_bp":1800,"taxable":"9333","gst":"1680"}]}}"#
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
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price_e4":1,"price":"1","gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price":"1e5","gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price":"-1","gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price":1.5,"gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price":"123456789","gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price":"0.1234567890123456789","gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[{"qty_milli":1000,"price":"1.5","line_discount_paise":5,"gst_bp":0}]}"#,
            r#"{"tax_mode":"NONE","lines":[],"delivery_fee":"-1"}"#,
            r#"{"tax_mode":"NONE","lines":[],"delivery_fee":40}"#,
            r#"{"tax_mode":"NONE","lines":[],"service_charge_bp":10001}"#,
        ] {
            let out = bill_totals_json(bad);
            assert!(out.starts_with(r#"{"ok":false,"error":{"code":""#), "{bad} -> {out}");
        }
    }

    #[test]
    fn web_inputs_packet_price_and_charges() {
        // ₹100 a packet of 3 at 5% EXCLUSIVE, ₹40 delivery, 10% service on ₹100.00
        let out = bill_totals_json(r#"{"tax_mode":"EXCLUSIVE","lines":[
            {"qty_milli":3000,"price":"33.333333333333336","gst_bp":500}],
            "delivery_fee":"40","service_charge_bp":1000}"#);
        assert_eq!(
            out,
            r#"{"ok":true,"totals":{"subtotal":"10000","discount":"0","taxable":"10000","gst":"500","cgst":"250","sgst":"250","total":"15500","shares":["0"],"rate_e4":["333333"],"delivery":"4000","service":"1000","by_rate":[{"gst_bp":500,"taxable":"10000","gst":"500"}]}}"#
        );
    }

    #[test]
    fn the_largest_web_bill_allowed_does_not_overflow() {
        let line = r#"{"qty_milli":100000000,"price":"99999999.999999999999999999","gst_bp":2800}"#;
        let lines = vec![line; MAX_LINES].join(",");
        for mode in ["INCLUSIVE", "EXCLUSIVE", "NONE"] {
            let out = bill_totals_json(&format!(r#"{{"tax_mode":"{mode}","bill_discount_paise":{MAX_PAISE},"delivery_fee":"99999999999.999999999999999999","service_charge_bp":10000,"lines":[{lines}]}}"#));
            assert!(out.starts_with(r#"{"ok":true"#), "{mode}");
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
