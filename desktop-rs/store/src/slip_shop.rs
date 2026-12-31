//! What the shop chose for its slip (the web's Settings > Printing), from the row of the server to the
//! settings of the till's file to the slip. The rules for a value that is missing or is not what it should be
//! are those of the web's `src/lib/billSettings.js`.
use crate::receipt::{Shop, SWITCHES};
use serde_json::Value;

/// The slip's part of a `business_profile` row, as rows of the till's settings. An empty one clears.
pub fn rows(profile: &Value) -> Vec<(&'static str, String)> {
    let text = |k: &str| profile.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let design = profile.get("bill_settings").filter(|v| v.is_object()).map(Value::to_string).unwrap_or_default();
    // the footer of the slip after a sale, from before the receipt had its own
    let old_footer = profile.pointer("/print_settings/docTexts/rcptFooter").and_then(Value::as_str).unwrap_or("").to_string();
    vec![
        ("shop_address", text("address")),
        ("shop_phone", text("phone")),
        ("shop_upi_id", text("upi_id")),
        ("shop_gstin", text("gst_no")),
        ("shop_gst_type", text("gst_registration_type")),
        ("shop_terms", text("invoice_terms")),
        ("bill_settings", design),
        ("receipt_footer", old_footer),
    ]
}

/// The shop as the slip prints it, from the till's settings.
pub(crate) fn shop(name: String, setting: impl Fn(&str) -> Option<String>) -> Shop {
    let get = |k: &str| setting(k).unwrap_or_default();
    let design: Value = serde_json::from_str(&get("bill_settings")).unwrap_or(Value::Null);
    let text = |v: Option<&Value>| v.and_then(Value::as_str).unwrap_or("").to_string();
    let off = |k: &&&str| match design.get(**k) {
        None | Some(Value::Null) => false, // not set: it prints
        Some(Value::Bool(on)) => !on,
        Some(Value::String(s)) => s.is_empty(),
        Some(Value::Number(n)) => n.as_f64() == Some(0.0),
        Some(_) => false,
    };
    let labels = design.get("labels").and_then(Value::as_object).into_iter().flatten();
    let old_footer = get("receipt_footer");
    Shop {
        name,
        address: get("shop_address"),
        phone: get("shop_phone"),
        upi_id: get("shop_upi_id"),
        gstin: get("shop_gstin"),
        gst_type: get("shop_gst_type"),
        terms: get("shop_terms"),
        title: text(design.get("bill_title")),
        footer: text(design.get("footer_message")),
        // the web's own words of then: not typed by the shop
        old_footer: if old_footer == "Thank you! Visit again." { String::new() } else { old_footer },
        off: SWITCHES.iter().filter(off).map(|k| k.to_string()).collect(),
        labels: labels.filter_map(|(k, v)| Some((k.clone(), v.as_str().filter(|s| !s.trim().is_empty())?.to_string()))).collect(),
    }
}
