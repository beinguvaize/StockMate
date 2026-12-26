//! Browser binding for `bookledger-core`. JSON in and JSON out:
//! `bill_totals` (a bill's totals, below), `return_totals` (what a return gives back,
//! see [`return_totals_json`]) `estimate_totals` (see [`estimate_totals_json`]), `purchase_totals`
//! (see [`purchase_totals_json`]), `loan_figures` (see [`loan_figures_json`]), `pay_run` (see
//! [`pay_run_json`]), `customer_statement`, `supplier_statement`, `receivable_ageing`, `gstr3b`,
//! `gstr1` and `day_book` (see [`customer_statement_json`] and the five after it). It only converts and calls the core; there is no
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

use bookledger_core::ageing::{ageing, overdue, Owed, Unpaid};
use bookledger_core::bill::TaxMode;
use bookledger_core::day_book;
use bookledger_core::estimate::{estimate_totals as estimate, EstimateLine};
use bookledger_core::gst_return;
use bookledger_core::loan::{loan_figures as loan, next_payment, Loan};
use bookledger_core::money::halves;
use bookledger_core::payroll::{pay_line, Pay, Person, Pf, Rates, Slabs};
use bookledger_core::purchase::{purchase_bill, PurchaseFigures, PurchaseLine, PurchaseTerms, ROUND_OFF_MAX};
use bookledger_core::returns::{refund, refund_limit, refund_on_bill, BillLeft, ReturnLine};
use bookledger_core::statement::{customer, supplier, window, Dated, Invoice, Linked, Row, Sale, SupplierBill};
use bookledger_core::wide::{wide_rule, Charges, Dec, WideLine};
use serde::{Deserialize, Serialize};
use wasm_bindgen::prelude::wasm_bindgen;

/// Bounds that keep every intermediate inside i128 and every result inside i64.
const MAX_LINES: usize = 2_000;
/// Rows of one list of a statement, or of a shop's unpaid bills.
const MAX_ROWS: usize = 20_000;
const MAX_QTY_MILLI: i64 = 100_000_000; // 100,000 units
const MAX_PRICE_E4: i64 = 100_000_000_000; // ₹1 crore a unit
/// 1,000 pieces, or a pack to the gram, with GST of up to 40% taken out of the price.
const MAX_PACK: u32 = 140_000;
const MAX_MONTHS: u32 = 600;
/// Days in a pay run, or a salary's own days. A wage is at most MAX_WAGE, so sums stay in range.
const MAX_DAYS: u32 = 3_660;
const MAX_WAGE: i64 = 100_000_000_000; // ₹100 crore in paise, ₹1 crore a day in e4
const MAX_PAISE: i64 = 10_000_000_000_000; // ₹1,000 crore
/// Digits before the point in a `price` (₹1 crore a unit, as MAX_PRICE_E4) and a fee.
const MAX_PRICE_INT_DIGITS: usize = 8;
/// The same for the price of a whole pack; one piece of it is held to MAX_PRICE_INT_DIGITS.
const MAX_PACK_PRICE_INT_DIGITS: usize = 14;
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
    /// Thousandths: a bill's or an estimate's line.
    #[serde(default)]
    qty_milli: Option<i64>,
    /// Millionths: a return's line.
    #[serde(default)]
    qty_micro: Option<i64>,
    #[serde(default)]
    price_e4: Option<i64>,
    #[serde(default)]
    price: Option<String>,
    #[serde(default)]
    line_discount_paise: i64,
    gst_bp: u32,
    /// A return's lines only.
    #[serde(default)]
    product: Option<u32>,
    /// An estimate's lines only: percent off the line, plain decimal text, 0 to 100.
    #[serde(default)]
    discount_pct: Option<String>,
    /// An estimate's lines only, with `price`: how many pieces that price is for.
    #[serde(default)]
    price_per: Option<u32>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EstimateIn {
    tax_mode: String,
    lines: Vec<LineIn>,
    #[serde(default)]
    charges: Option<String>,
    #[serde(default)]
    bill_discount: Option<String>,
}

#[derive(Serialize)]
struct EstimateOut {
    subtotal: String,
    discount: String,
    taxable: String,
    gst: String,
    half: String,
    grand: String,
    round_off: String,
    total: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PurchaseLineIn {
    amount_paise: i64,
    #[serde(default)]
    gst_bp: Option<u32>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PurchaseIn {
    prices_include_gst: bool,
    interstate: bool,
    claimable: bool,
    #[serde(default)]
    round_off_paise: i64,
    lines: Vec<PurchaseLineIn>,
}

#[derive(Serialize)]
struct FiguresOut {
    taxable: String,
    cgst: String,
    sgst: String,
    igst: String,
    claimable: String,
    round_off: String,
    total: String,
    stock: String,
}

#[derive(Serialize)]
struct PurchaseOut {
    bill: FiguresOut,
    lines: Vec<FiguresOut>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LoanIn {
    principal_paise: i64,
    rate_pct: String,
    months: u32,
    emi_paise: Option<i64>,
    #[serde(default)]
    paid_paise: Vec<i64>,
    asked_paise: Option<i64>,
}

/// Every row is a list of whole numbers: days as yyyymmdd, money in paise, yes as 1.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CustomerIn {
    /// The first day on screen; 0 for all.
    from: i64,
    /// `[day, total, paid, on_receipts, credit, live, (day, amount)...]`
    sales: Vec<Vec<i64>>,
    /// `[day, total, paid, settled, live, sale]`, sale: its place in `sales`, or -1
    invoices: Vec<Vec<i64>>,
    /// `[day, amount]`, as the two below
    returns: Vec<Vec<i64>>,
    receipts: Vec<Vec<i64>>,
    refunds: Vec<Vec<i64>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SupplierIn {
    from: i64,
    /// `[day, (total, paid)...]`
    bills: Vec<Vec<i64>>,
    /// `[day, amount, bill, handover]`
    linked: Vec<Vec<i64>>,
    /// `[day, amount]`, as the one below
    returns: Vec<Vec<i64>>,
    on_account: Vec<Vec<i64>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AgeingIn {
    today: i64,
    customers: i64,
    /// `[day, customer, unpaid in 1/10,000 rupee]`
    bills: Vec<Vec<i64>>,
    /// Each customer's balance, for the overdue part of it; may be left out.
    #[serde(default)]
    owed: Vec<i64>,
}

/// Lists of rows of plain numbers, in the order `gst_return::gstr3b`, `gst_return::gstr1` or
/// `day_book::day_book` takes them, which also say what each row holds.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ListsIn {
    lists: Vec<Vec<Vec<i64>>>,
}

#[derive(Serialize)]
struct LoanOut {
    emi: String,
    outstanding: String,
    interest_paid: String,
    principal_paid: String,
    amount: String,
    interest: String,
    principal: String,
}

/// Plain numbers and lists of numbers only: each other type here costs the browser bytes.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PayRunIn {
    /// PF share, PF ceiling, ESI share, ESI limit, professional tax a year.
    rates: Vec<i64>,
    lines: Vec<PersonIn>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PersonIn {
    /// Salary in paise, the days it covers, the run's days, half days lost; or empty.
    salary: Vec<i64>,
    /// A day-rate person's days, when `salary` is empty.
    wages_e4: Vec<i64>,
    /// PF (0 none, 1 up to the ceiling, 2 on all of the pay), ESI (0 or 1), TDS.
    takes: Vec<i64>,
    /// Professional tax: the months it goes by, then pay up to and tax, in turn; or empty.
    slabs: Vec<i64>,
    /// Pay from earlier runs, then what they took: the four deductions and a sum without parts.
    before: Vec<i64>,
    extras: i64,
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

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReturnIn {
    tax_mode: String,
    /// The bill's `gst_after_discount` mark.
    after_discount: bool,
    #[serde(default)]
    bill_discount_paise: i64,
    bill: Vec<LineIn>,
    back: Vec<LineIn>,
    /// What the bill's standing returns already took.
    #[serde(default)]
    earlier: Vec<LineIn>,
    /// Left out: the refund is not held to the bill.
    #[serde(default)]
    left: Option<LeftIn>,
    /// What the customer owes (negative: credit held); left out for a walk-in.
    #[serde(default)]
    balance_paise: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LeftIn {
    bill_total_paise: i64,
    given_back_paise: i64,
    #[serde(default)]
    cash_left_paise: Option<i64>,
}

#[derive(Serialize)]
struct RefundOut {
    total: String,
    gst: String,
    shares: Vec<String>,
    rates: Vec<u32>,
    limit: String,
}

#[derive(Serialize)]
#[serde(untagged)]
enum Reply {
    Ok { ok: bool, totals: TotalsOut },
    Refund { ok: bool, refund: RefundOut },
    Estimate { ok: bool, estimate: EstimateOut },
    Purchase { ok: bool, purchase: PurchaseOut },
    Loan { ok: bool, loan: LoanOut },
    Statement { ok: bool, rows: Vec<Vec<String>>, window: Vec<String> },
    Ageing { ok: bool, customers: Vec<Vec<String>>, all: Vec<String> },
    /// A pay run's people, or the figures of a GST return or a day.
    Lines { ok: bool, lines: Vec<Vec<String>> },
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

/// A bill's or an estimate's quantity, in thousandths. One with more decimals has no
/// place here: the caller cannot send it, and must not round it.
fn milli(i: usize, l: &LineIn) -> Result<i64, Reply> {
    match (l.qty_milli, l.qty_micro) {
        (Some(q), None) if (1..=MAX_QTY_MILLI).contains(&q) => Ok(q),
        _ => Err(err("BAD_INPUT", format!("line {i}: give qty_milli, in range, and no qty_micro"))),
    }
}

/// A return's quantity, in millionths.
fn micro(i: usize, l: &LineIn) -> Result<i64, Reply> {
    match (l.qty_micro, l.qty_milli) {
        (Some(q), None) if (1..=MAX_QTY_MILLI * 1000).contains(&q) => Ok(q),
        _ => Err(err("BAD_INPUT", format!("line {i}: give qty_micro, in range, and no qty_milli"))),
    }
}

/// The price and GST rate every kind of line has, checked.
fn price_of(i: usize, price_e4: Option<i64>, price: &Option<String>, gst_bp: u32, max_int_digits: usize) -> Result<Dec, Reply> {
    if gst_bp > 10_000 {
        return Err(err("BAD_INPUT", format!("line {i}: gst_bp above 10000")));
    }
    match (price_e4, price) {
        (Some(p), None) if (0..=MAX_PRICE_E4).contains(&p) => Ok(Dec::from_e4(p)),
        (Some(_), None) => Err(err("BAD_INPUT", format!("line {i}: price_e4 out of range"))),
        (None, Some(s)) => {
            Dec::parse(s, max_int_digits).ok_or_else(|| err("BAD_INPUT", format!("line {i}: price is not a plain decimal of at most 18 decimals")))
        }
        _ => Err(err("BAD_INPUT", format!("line {i}: give price_e4 or price, not both or neither"))),
    }
}

/// Optional plain decimal text; left out is 0.
fn amount(s: &Option<String>, max_int_digits: usize, what: &str) -> Result<Dec, Reply> {
    match s {
        None => Ok(Dec::zero()),
        Some(s) => Dec::parse(s, max_int_digits).ok_or_else(|| err("BAD_INPUT", format!("{what} is not a plain decimal of at most 18 decimals"))),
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
    let delivery_fee = amount(&bill.delivery_fee, MAX_FEE_INT_DIGITS, "delivery_fee")?;
    let mut lines = Vec::with_capacity(bill.lines.len());
    for (i, l) in bill.lines.iter().enumerate() {
        let price = price_of(i, l.price_e4, &l.price, l.gst_bp, MAX_PRICE_INT_DIGITS)?;
        if l.price.is_some() && l.line_discount_paise != 0 {
            return Err(err("BAD_INPUT", format!("line {i}: a `price` line takes no line_discount_paise")));
        }
        if !(0..=MAX_PAISE).contains(&l.line_discount_paise) {
            return Err(err("BAD_INPUT", format!("line {i}: line_discount_paise out of range")));
        }
        if l.product.is_some() || l.discount_pct.is_some() || l.price_per.is_some() {
            return Err(err("BAD_INPUT", format!("line {i}: a bill's line takes no product, discount_pct or price_per")));
        }
        lines.push(WideLine { qty_milli: milli(i, l)?, price, line_discount: l.line_discount_paise, gst_bp: l.gst_bp });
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
    write(&reply)
}

fn write(reply: &Reply) -> String {
    serde_json::to_string(reply).unwrap_or_else(|_| r#"{"ok":false,"error":{"code":"INTERNAL","message":"could not write the reply"}}"#.to_string())
}

fn return_lines(lines: &[LineIn]) -> Result<Vec<ReturnLine>, Reply> {
    if lines.len() > MAX_LINES {
        return Err(err("BAD_INPUT", format!("more than {MAX_LINES} lines")));
    }
    lines
        .iter()
        .enumerate()
        .map(|(i, l)| match l.product {
            Some(product) if l.line_discount_paise == 0 && l.discount_pct.is_none() && l.price_per.is_none() => {
                Ok(ReturnLine { product, qty_micro: micro(i, l)?, price: price_of(i, l.price_e4, &l.price, l.gst_bp, MAX_PRICE_INT_DIGITS)?, gst_bp: l.gst_bp })
            }
            _ => Err(err("BAD_INPUT", format!("line {i}: a return's line needs a product and takes no line_discount_paise"))),
        })
        .collect()
}

fn convert_return(input: &str) -> Result<Reply, Reply> {
    let r: ReturnIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    let mode = mode_of(&r.tax_mode).ok_or_else(|| err("BAD_INPUT", format!("tax_mode {:?} is not INCLUSIVE, EXCLUSIVE or NONE", r.tax_mode)))?;
    if !(0..=MAX_PAISE).contains(&r.bill_discount_paise) {
        return Err(err("BAD_INPUT", "bill_discount_paise out of range"));
    }
    if r.balance_paise.is_some_and(|b| !(-MAX_PAISE..=MAX_PAISE).contains(&b)) {
        return Err(err("BAD_INPUT", "balance_paise out of range"));
    }
    let (bill, earlier, back) = (return_lines(&r.bill)?, return_lines(&r.earlier)?, return_lines(&r.back)?);
    let out = if let Some(l) = &r.left {
        let ok = |v: i64| (-MAX_PAISE..=MAX_PAISE).contains(&v);
        if !ok(l.bill_total_paise) || !ok(l.given_back_paise) || !l.cash_left_paise.is_none_or(ok) {
            return Err(err("BAD_INPUT", "left: an amount is out of range"));
        }
        let left = BillLeft { bill_total: l.bill_total_paise, given_back: l.given_back_paise, cash_left: l.cash_left_paise };
        refund_on_bill(&bill, r.bill_discount_paise, r.after_discount, &earlier, &back, mode, left)
            .map_err(|a| err("REFUND_ABOVE_BILL", format!("only {} paise of this bill is left to give back", a.left)))?
    } else {
        refund(&bill, r.bill_discount_paise, r.after_discount, &earlier, &back, mode)
    };
    Ok(Reply::Refund {
        ok: true,
        refund: RefundOut {
            total: out.total.to_string(),
            gst: out.gst.to_string(),
            shares: out.shares.iter().map(|s| s.to_string()).collect(),
            rates: out.rates,
            limit: refund_limit(Some(out.total), r.balance_paise).to_string(),
        },
    })
}

/// What a return gives back (`bookledger_core::returns`). In:
/// ```json
/// { "tax_mode": "EXCLUSIVE", "after_discount": true, "bill_discount_paise": 10000,
///   "bill": [ { "product": 1, "qty_micro": 2000000, "price_e4": 2500000, "gst_bp": 1800 } ],
///   "back": [ { "product": 1, "qty_micro": 1000000, "price_e4": 2500000, "gst_bp": 1800 } ],
///   "balance_paise": 0 }
/// ```
/// Two parts may be left out. `"earlier"`, lines like those of `back`, is what the bill's standing
/// returns took, each with the GST rate it was recorded with. `"left": { "bill_total_paise",
/// "given_back_paise", "cash_left_paise"? }` holds the refund to the bill, as the server does, and lets the
/// last return of a bill settle the roundings (then `earlier` and `bill` must be complete); the error code `REFUND_ABOVE_BILL` is its refusal.
/// `product` is any number that is the same on both sides; a line may give `price` as in
/// a bill. Out, paise as strings: `{ "ok": true, "refund": { "total", "gst", "shares": [],
/// "rates": [], "limit" } }`; `rates` is the GST rate (hundredths of a percent) each line took, `limit`
/// the most that may be paid back in money.
pub fn return_totals_json(input: &str) -> String {
    write(&convert_return(input).unwrap_or_else(|e| e))
}

fn convert_estimate(input: &str) -> Result<Reply, Reply> {
    let e: EstimateIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    let mode = mode_of(&e.tax_mode).ok_or_else(|| err("BAD_INPUT", format!("tax_mode {:?} is not INCLUSIVE, EXCLUSIVE or NONE", e.tax_mode)))?;
    if e.lines.len() > MAX_LINES {
        return Err(err("BAD_INPUT", format!("more than {MAX_LINES} lines")));
    }
    let mut lines = Vec::with_capacity(e.lines.len());
    for (i, l) in e.lines.iter().enumerate() {
        let digits = if l.price_per.is_some() { MAX_PACK_PRICE_INT_DIGITS } else { MAX_PRICE_INT_DIGITS };
        let price = price_of(i, l.price_e4, &l.price, l.gst_bp, digits)?;
        let discount_pct = amount(&l.discount_pct, 3, "discount_pct")?;
        if l.product.is_some() || l.line_discount_paise != 0 || discount_pct.rounded_e4() > 1_000_000 {
            return Err(err("BAD_INPUT", format!("line {i}: an estimate's line takes a discount_pct up to 100, no product, no line_discount_paise")));
        }
        if l.price_per.is_some_and(|n| l.price.is_none() || !(1..=MAX_PACK).contains(&n)) {
            return Err(err("BAD_INPUT", format!("line {i}: price_per goes with price and is 1 to {MAX_PACK}")));
        }
        if l.price_per.is_some_and(|n| !price.under(MAX_PRICE_INT_DIGITS as u32, n)) {
            return Err(err("BAD_INPUT", format!("line {i}: one piece of the pack costs more than {MAX_PRICE_INT_DIGITS} digits")));
        }
        lines.push(EstimateLine { qty_milli: milli(i, l)?, price, price_per: l.price_per.unwrap_or(1), discount_pct, gst_bp: l.gst_bp });
    }
    let r = estimate(&lines, &amount(&e.charges, MAX_FEE_INT_DIGITS, "charges")?, &amount(&e.bill_discount, MAX_FEE_INT_DIGITS, "bill_discount")?, mode);
    Ok(Reply::Estimate {
        ok: true,
        estimate: EstimateOut {
            subtotal: r.subtotal.to_string(),
            discount: r.discount.to_string(),
            taxable: r.taxable.to_string(),
            gst: r.gst.to_string(),
            half: r.half.to_string(),
            grand: r.grand.to_string(),
            round_off: r.round_off.to_string(),
            total: r.total.to_string(),
        },
    })
}

/// The totals of a quotation, proforma or challan (`bookledger_core::estimate`). In:
/// ```json
/// { "tax_mode": "EXCLUSIVE", "charges": "50", "bill_discount": "10.5",
///   "lines": [ { "qty_milli": 2000, "price_e4": 999900, "discount_pct": "10", "gst_bp": 1800 } ] }
/// ```
/// A price divided out of a pack goes as `"price": "926.50", "price_per": 3`.
/// Out, paise as strings: `{ "ok": true, "estimate": { "subtotal", "discount", "taxable",
/// "gst", "half", "grand", "round_off", "total" } }`; `half` is CGST and SGST alike.
pub fn estimate_totals_json(input: &str) -> String {
    write(&convert_estimate(input).unwrap_or_else(|e| e))
}

fn figures(f: &PurchaseFigures) -> FiguresOut {
    FiguresOut {
        taxable: f.taxable.to_string(),
        cgst: f.cgst.to_string(),
        sgst: f.sgst.to_string(),
        igst: f.igst.to_string(),
        claimable: f.claimable.to_string(),
        round_off: f.round_off.to_string(),
        total: f.total.to_string(),
        stock: f.stock.to_string(),
    }
}

fn convert_purchase(input: &str) -> Result<Reply, Reply> {
    let p: PurchaseIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    if p.lines.len() > MAX_LINES || !(-ROUND_OFF_MAX..=ROUND_OFF_MAX).contains(&p.round_off_paise) {
        return Err(err("BAD_INPUT", format!("more than {MAX_LINES} lines, or a round-off above {ROUND_OFF_MAX} paise")));
    }
    if let Some(i) = p.lines.iter().position(|l| !(0..=MAX_PAISE).contains(&l.amount_paise) || l.gst_bp.is_some_and(|bp| bp > 10_000)) {
        return Err(err("BAD_INPUT", format!("line {i}: amount_paise or gst_bp out of range")));
    }
    let lines: Vec<PurchaseLine> = p.lines.iter().map(|l| PurchaseLine { amount: l.amount_paise, gst_bp: l.gst_bp }).collect();
    let terms = PurchaseTerms { prices_include_gst: p.prices_include_gst, interstate: p.interstate, claimable: p.claimable, round_off: p.round_off_paise };
    let (lines, bill) = purchase_bill(&lines, terms);
    Ok(Reply::Purchase { ok: true, purchase: PurchaseOut { bill: figures(&bill), lines: lines.iter().map(figures).collect() } })
}

/// The figures of a purchase bill (`bookledger_core::purchase`). In:
/// ```json
/// { "prices_include_gst": false, "interstate": false, "claimable": true, "round_off_paise": -40,
///   "lines": [ { "amount_paise": 100000, "gst_bp": 1800 } ] }
/// ```
/// A line without `gst_bp` records no GST. Out: `{ "ok": true, "purchase": { "bill": F,
/// "lines": [F] } }`, F = `{ "taxable", "cgst", "sgst", "igst", "claimable", "round_off",
/// "total", "stock" }`, paise as strings. `stock` is what the line's stock is costed on.
pub fn purchase_totals_json(input: &str) -> String {
    write(&convert_purchase(input).unwrap_or_else(|e| e))
}

fn convert_loan(input: &str) -> Result<Reply, Reply> {
    let l: LoanIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    let money = |v: &i64| (0..=MAX_PAISE).contains(v);
    if l.paid_paise.len() > MAX_LINES || l.months > MAX_MONTHS {
        return Err(err("BAD_INPUT", format!("more than {MAX_LINES} payments or {MAX_MONTHS} months")));
    }
    if !money(&l.principal_paise) || !l.paid_paise.iter().chain(&l.emi_paise).chain(&l.asked_paise).all(money) {
        return Err(err("BAD_INPUT", "an amount is out of range"));
    }
    let rate_pct = Dec::parse(&l.rate_pct, 3).ok_or_else(|| err("BAD_INPUT", "rate_pct is not a plain decimal below 1000"))?;
    let terms = Loan { principal: l.principal_paise, rate_pct, months: l.months, emi: l.emi_paise };
    let f = loan(&terms, &l.paid_paise);
    let p = next_payment(&terms, &f, l.asked_paise);
    Ok(Reply::Loan {
        ok: true,
        loan: LoanOut {
            emi: f.emi.to_string(),
            outstanding: f.outstanding.to_string(),
            interest_paid: f.interest_paid.to_string(),
            principal_paid: f.principal_paid.to_string(),
            amount: p.amount.to_string(),
            interest: p.interest.to_string(),
            principal: p.principal.to_string(),
        },
    })
}

/// A loan the shop repays (`bookledger_core::loan`). In:
/// ```json
/// { "principal_paise": 10000000, "rate_pct": "12.5", "months": 12, "emi_paise": 888500,
///   "paid_paise": [888500], "asked_paise": 500000 }
/// ```
/// Without `emi_paise` the instalment is worked out; `paid_paise` is oldest first; without
/// `asked_paise` the next payment is the instalment. Out, paise as strings:
/// `{ "ok": true, "loan": { "emi", "outstanding", "interest_paid", "principal_paid",
/// "amount", "interest", "principal" } }`; the last three are the next payment.
pub fn loan_figures_json(input: &str) -> String {
    write(&convert_loan(input).unwrap_or_else(|e| e))
}

fn convert_pay_run(input: &str) -> Result<Reply, Reply> {
    let run: PayRunIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    let bad = |what: &str| err("BAD_INPUT", what);
    let money = |v: &[i64]| v.iter().all(|v| (0..=MAX_WAGE).contains(v));
    let days = |v: i64| u32::try_from(v).ok().filter(|v| *v <= MAX_DAYS);
    let rates = match run.rates[..] {
        [pf_e6, pf_ceiling, esi_e6, esi_limit, tax_year_cap] if money(&run.rates) && pf_e6.max(esi_e6) <= 1_000_000 => Rates { pf_e6, pf_ceiling, esi_e6, esi_limit, tax_year_cap },
        _ => return Err(bad("rates")),
    };
    if run.lines.len() > MAX_LINES {
        return Err(bad("lines"));
    }
    let mut lines = Vec::with_capacity(run.lines.len());
    for l in run.lines {
        if !money(&l.salary) || !money(&l.wages_e4) || l.wages_e4.len() > MAX_DAYS as usize || !money(&l.takes) || !money(&l.before) || !money(&l.slabs) || l.extras.abs() > MAX_WAGE {
            return Err(bad("a number is out of range"));
        }
        let pay = match l.salary[..] {
            [] => Pay::Days(l.wages_e4),
            [salary, cycle, period, lost] if l.wages_e4.is_empty() && cycle > 0 => match (days(cycle), days(period), days(lost / 2)) {
                (Some(cycle_days), Some(period_days), Some(_)) => Pay::Salary { salary, cycle_days, period_days, lost_halves: lost as u32 },
                _ => return Err(bad("days")),
            },
            _ => return Err(bad("salary")),
        };
        let (pf, esi, tds) = match l.takes[..] {
            [pf @ 0..=2, esi @ 0..=1, tds] => ([Pf::No, Pf::Capped, Pf::FullPay][pf as usize], esi == 1, tds),
            _ => return Err(bad("takes")),
        };
        let tax = match l.slabs[..] {
            [] => None,
            [months @ 1..=12, ref rows @ ..] if rows.len() % 2 == 0 => Some(Slabs { months: months as u32, rows: rows.chunks(2).map(|r| (r[0], r[1])).collect() }),
            _ => return Err(bad("slabs")),
        };
        let (paid_before, taken_before, taken_before_other) = match l.before[..] {
            [paid, a, b, c, d, other] if [a, b, c, d, other].iter().all(|v| v % 100 == 0) => (paid, [a, b, c, d], other),
            _ => return Err(bad("before")),
        };
        let p = pay_line(&Person { pay, pf, esi, tax, tds, paid_before, taken_before, taken_before_other, extras: l.extras }, &rates);
        let [pf, esi, tax, tds] = p.deductions;
        lines.push([p.base, p.lost, pf, esi, tax, tds, p.net].iter().map(|v| v.to_string()).collect());
    }
    Ok(Reply::Lines { ok: true, lines })
}

/// A pay run (`bookledger_core::payroll`). Money in paise; shares in millionths. In:
/// ```json
/// { "rates": [120000, 1500000, 7500, 2100000, 250000],
///   "lines": [ { "salary": [1500000, 30, 30, 1], "wages_e4": [], "takes": [1, 1, 0],
///     "slabs": [6, 1199900, 0, 100000000000, 12000], "before": [0, 0, 0, 0, 0, 0],
///     "extras": 0 } ] }
/// ```
/// What each list holds, in order, is on [`PayRunIn`] and [`PersonIn`]. Pay above the last
/// slab has no tax: the caller gives the open top slab the largest number. Out, one row a
/// person, paise as strings: `{ "ok": true, "lines": [[base, lost, pf, esi, tax, tds, net]] }`.
pub fn pay_run_json(input: &str) -> String {
    write(&convert_pay_run(input).unwrap_or_else(|e| e))
}

/// `pay_run(json) -> json`. See [`pay_run_json`].
#[wasm_bindgen]
pub fn pay_run(input: &str) -> String {
    pay_run_json(input)
}

/// `loan_figures(json) -> json`. See [`loan_figures_json`].
#[wasm_bindgen]
pub fn loan_figures(input: &str) -> String {
    loan_figures_json(input)
}

fn texts(v: &[i64]) -> Vec<String> {
    v.iter().map(|n| n.to_string()).collect()
}

fn is_day(d: i64) -> bool {
    (10_000_101..=99_991_231).contains(&d) && (1..=12).contains(&(d / 100 % 100)) && (1..=31).contains(&(d % 100))
}

/// A list in bounds: not too many rows, each at least `len` long (exactly, unless pairs may
/// follow), first a day, then numbers the core can add up.
fn rows_ok(rows: &[Vec<i64>], len: usize, pairs: bool) -> Result<(), Reply> {
    let long = |n: usize| n == len || pairs && n > len && n <= MAX_LINES && (n - len) % 2 == 0;
    if rows.iter().any(|r| !long(r.len()) || !is_day(r[0])) {
        return Err(bad_row());
    }
    small_enough(rows)
}

fn bad_row() -> Reply {
    err("BAD_INPUT", "a row is too long, too short or out of range, or there are too many")
}

fn small_enough(rows: &[Vec<i64>]) -> Result<(), Reply> {
    if rows.len() > MAX_ROWS || rows.iter().flatten().any(|v| !(-MAX_PAISE..=MAX_PAISE).contains(v)) {
        return Err(bad_row());
    }
    Ok(())
}

/// The lists of `input` if they are as asked: for each, how long its rows are and, if set,
/// how many there are.
fn read_lists(input: &str, asked: &[(usize, Option<usize>)]) -> Result<Vec<Vec<Vec<i64>>>, Reply> {
    let ListsIn { lists } = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    if lists.len() != asked.len() {
        return Err(bad_row());
    }
    for (rows, (len, count)) in lists.iter().zip(asked) {
        if rows.iter().any(|r| r.len() != *len) || count.is_some_and(|n| n != rows.len()) {
            return Err(bad_row());
        }
        small_enough(rows)?;
    }
    Ok(lists)
}

fn lines_reply(lines: Vec<Vec<i64>>) -> Reply {
    Reply::Lines { ok: true, lines: lines.iter().map(|l| texts(l)).collect() }
}

fn convert_gstr3b(input: &str) -> Result<Reply, Reply> {
    let l = read_lists(input, &[(5, Some(5)), (2, None), (4, Some(3)), (4, Some(2))])?;
    Ok(lines_reply(gst_return::gstr3b(&l[0], &l[1], &l[2], &l[3])))
}

fn convert_gstr1(input: &str) -> Result<Reply, Reply> {
    let l = read_lists(input, &[(7, None), (7, None), (4, None)])?;
    if l[1].iter().any(|r| !(0..l[0].len() as i64).contains(&r[0])) {
        return Err(err("BAD_INPUT", "a rate is on no bill"));
    }
    Ok(lines_reply(gst_return::gstr1(&l[0], &l[1], &l[2])))
}

fn convert_day_book(input: &str) -> Result<Reply, Reply> {
    let l = read_lists(input, &[(3, Some(1)), (5, None), (7, None), (4, None)])?;
    if l[3].iter().any(|r| !(0..day_book::KINDS as i64).contains(&r[1])) {
        return Err(bad_row());
    }
    let (day, saved) = (l[0][0][0], (l[0][0][1] != 0).then_some(l[0][0][2]));
    Ok(lines_reply(day_book::day_book(day, saved, &l[1], &l[2], &l[3])))
}

fn dated(rows: &[Vec<i64>]) -> Result<Vec<Dated>, Reply> {
    rows_ok(rows, 2, false)?;
    Ok(rows.iter().map(|r| (r[0], r[1])).collect())
}

fn pairs(v: &[i64]) -> Vec<Dated> {
    v.chunks(2).map(|c| (c[0], c[1])).collect()
}

fn statement_reply(rows: &[Row], from: i64) -> Reply {
    let w = window(rows, from);
    Reply::Statement {
        ok: true,
        rows: rows.iter().map(|r| texts(&[r.day, r.debit, r.credit, r.paid_back, r.balance])).collect(),
        window: texts(&[w.opening, w.closing, w.debit, w.credit, w.paid_back]),
    }
}

fn convert_customer(input: &str) -> Result<Reply, Reply> {
    let c: CustomerIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    rows_ok(&c.sales, 6, true)?;
    rows_ok(&c.invoices, 6, false)?;
    if !c.sales.iter().all(|s| s[6..].iter().step_by(2).all(|d| is_day(*d))) {
        return Err(err("BAD_INPUT", "a payment's day is not a day"));
    }
    let sales: Vec<Sale> = c.sales.iter()
        .map(|s| Sale { day: s[0], total: s[1], paid: s[2], on_receipts: s[3], credit: s[4] == 1, live: s[5] == 1, taken: pairs(&s[6..]) })
        .collect();
    let invoices: Vec<Invoice> = c.invoices.iter()
        .map(|i| Invoice { day: i[0], total: i[1], paid: i[2], settled: i[3] == 1, live: i[4] == 1, sale: usize::try_from(i[5]).ok() })
        .collect();
    Ok(statement_reply(&customer(&sales, &invoices, &dated(&c.returns)?, &dated(&c.receipts)?, &dated(&c.refunds)?), c.from))
}

fn convert_supplier(input: &str) -> Result<Reply, Reply> {
    let s: SupplierIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    rows_ok(&s.bills, 1, true)?;
    rows_ok(&s.linked, 4, false)?;
    if s.linked.iter().any(|p| !(0..s.bills.len() as i64).contains(&p[2])) {
        return Err(err("BAD_INPUT", "a payment is on no bill"));
    }
    let bills: Vec<SupplierBill> = s.bills.iter().map(|b| SupplierBill { day: b[0], lines: pairs(&b[1..]) }).collect();
    let linked: Vec<Linked> = s.linked.iter().map(|p| Linked { day: p[0], amount: p[1], bill: p[2] as usize, handover: p[3] }).collect();
    Ok(statement_reply(&supplier(&bills, &linked, &dated(&s.returns)?, &dated(&s.on_account)?), s.from))
}

fn convert_ageing(input: &str) -> Result<Reply, Reply> {
    let a: AgeingIn = serde_json::from_str(input).map_err(|e| err("BAD_JSON", e.to_string()))?;
    rows_ok(&[vec![a.today]], 1, false)?;
    rows_ok(&a.bills, 3, false)?;
    if !(0..=MAX_ROWS as i64).contains(&a.customers) || a.bills.iter().any(|b| !(0..a.customers).contains(&b[1])) {
        return Err(err("BAD_INPUT", "a bill is nobody's"));
    }
    if a.owed.len() > MAX_ROWS || a.owed.iter().any(|v| v.abs() > MAX_PAISE) {
        return Err(err("BAD_INPUT", "a balance is out of range, or there are too many"));
    }
    let bills: Vec<Unpaid> = a.bills.iter().map(|b| Unpaid { day: b[0], who: b[1] as usize, unpaid_e4: b[2] }).collect();
    let (each, all) = ageing(&bills, a.customers as usize, a.today);
    let row = |o: &Owed, balance: i64| {
        let [a, b, c, d, e, f] = o.groups;
        texts(&[o.total, a, b, c, d, e, f, o.bills, o.oldest, overdue(o, balance)])
    };
    let customers = each.iter().enumerate().map(|(n, o)| row(o, a.owed.get(n).copied().unwrap_or(0))).collect();
    Ok(Reply::Ageing { ok: true, customers, all: row(&all, 0) })
}

/// A customer's statement (`bookledger_core::statement`). In:
/// ```json
/// { "from": 20261101, "sales": [[20261103, 100000, 40000, 10000, 0, 1, 20261103, 30000]],
///   "invoices": [[20261103, 100000, 40000, 0, 1, 0]], "returns": [[20261105, 5000]],
///   "receipts": [[20261104, 10000]], "refunds": [] }
/// ```
/// What each row holds, in order, is on [`CustomerIn`]. Out, as strings: `{ "ok": true,
/// "rows": [[day, debit, credit, paid_back, balance]], "window": [opening, closing, debit,
/// credit, paid_back] }`.
pub fn customer_statement_json(input: &str) -> String {
    write(&convert_customer(input).unwrap_or_else(|e| e))
}

/// A supplier's statement. In: see [`SupplierIn`]. Out: as [`customer_statement_json`].
pub fn supplier_statement_json(input: &str) -> String {
    write(&convert_supplier(input).unwrap_or_else(|e| e))
}

/// How old the money owed is (`bookledger_core::ageing`). In: see [`AgeingIn`]. Out, as
/// strings, a row a customer (or supplier) and one for all: `{ "ok": true, "customers":
/// [[total, 0-30, 31-60, 61-90, 91-120, 121-150, over 150, bills, days of the oldest, overdue
/// part of the balance]], "all": [..] }`. The overdue part is 0 without a balance, and in `all`.
pub fn receivable_ageing_json(input: &str) -> String {
    write(&convert_ageing(input).unwrap_or_else(|e| e))
}

/// The figures of a GSTR-3B (`bookledger_core::gst_return`). In: see [`ListsIn`]. Out, as
/// strings: `{ "ok": true, "lines": [[..], ..] }`, the lines `gst_return::gstr3b` lists.
pub fn gstr3b_json(input: &str) -> String {
    write(&convert_gstr3b(input).unwrap_or_else(|e| e))
}

/// The figures of a GSTR-1. In and out as [`gstr3b_json`], for `gst_return::gstr1`.
pub fn gstr1_json(input: &str) -> String {
    write(&convert_gstr1(input).unwrap_or_else(|e| e))
}

/// A day of the Day Book. In: see [`ListsIn`], with the day itself first, `[day, opening is
/// saved, saved opening]`. Out as [`gstr3b_json`], the lines `day_book::day_book` lists.
pub fn day_book_json(input: &str) -> String {
    write(&convert_day_book(input).unwrap_or_else(|e| e))
}

/// `gstr3b(json) -> json`. See [`gstr3b_json`].
#[wasm_bindgen]
pub fn gstr3b(input: &str) -> String {
    gstr3b_json(input)
}

/// `gstr1(json) -> json`. See [`gstr1_json`].
#[wasm_bindgen]
pub fn gstr1(input: &str) -> String {
    gstr1_json(input)
}

/// `day_book(json) -> json`. See [`day_book_json`].
#[wasm_bindgen]
pub fn day_book(input: &str) -> String {
    day_book_json(input)
}

/// `customer_statement(json) -> json`. See [`customer_statement_json`].
#[wasm_bindgen]
pub fn customer_statement(input: &str) -> String {
    customer_statement_json(input)
}

/// `supplier_statement(json) -> json`. See [`supplier_statement_json`].
#[wasm_bindgen]
pub fn supplier_statement(input: &str) -> String {
    supplier_statement_json(input)
}

/// `receivable_ageing(json) -> json`. See [`receivable_ageing_json`].
#[wasm_bindgen]
pub fn receivable_ageing(input: &str) -> String {
    receivable_ageing_json(input)
}

/// `purchase_totals(json) -> json`. See [`purchase_totals_json`].
#[wasm_bindgen]
pub fn purchase_totals(input: &str) -> String {
    purchase_totals_json(input)
}

/// `estimate_totals(json) -> json`. See [`estimate_totals_json`].
#[wasm_bindgen]
pub fn estimate_totals(input: &str) -> String {
    estimate_totals_json(input)
}

/// `bill_totals(json) -> json`. See the crate notes for both shapes.
#[wasm_bindgen]
pub fn bill_totals(input: &str) -> String {
    bill_totals_json(input)
}

/// `return_totals(json) -> json`. See [`return_totals_json`].
#[wasm_bindgen]
pub fn return_totals(input: &str) -> String {
    return_totals_json(input)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_return() {
        let bill = r#"{"product":1,"qty_micro":2000000,"price_e4":2500000,"gst_bp":1800},{"product":2,"qty_micro":1000000,"price":"500","gst_bp":500}"#;
        let one = r#"{"product":1,"qty_micro":1000000,"price":"250","gst_bp":0}"#;
        let ask = |balance: &str| return_totals_json(&format!(r#"{{"tax_mode":"EXCLUSIVE","after_discount":true,"bill_discount_paise":10000,"bill":[{bill}],"back":[{one}]{balance}}}"#));
        assert_eq!(ask(""), r#"{"ok":true,"refund":{"total":"26550","gst":"4050","shares":["2500"],"rates":[1800],"limit":"26550"}}"#);
        assert!(ask(r#","balance_paise":20000"#).ends_with(r#""limit":"6550"}}"#));
        for bad in [
            r#"{"tax_mode":"NONE","bill":[],"back":[]}"#.to_string(),
            r#"{"tax_mode":"none","after_discount":true,"bill":[],"back":[]}"#.to_string(),
            r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":1,"qty_micro":0,"price_e4":1,"gst_bp":0}]}"#.to_string(),
            // thousandths, or both: refused, not read as millionths
            r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":1,"qty_milli":1000,"price_e4":1,"gst_bp":0}]}"#.to_string(),
            r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":1,"qty_milli":1,"qty_micro":1000,"price_e4":1,"gst_bp":0}]}"#.to_string(),
            r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":1,"qty_micro":0.5,"price_e4":1,"gst_bp":0}]}"#.to_string(),
            r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"qty_micro":1000,"price_e4":1,"gst_bp":0}]}"#.to_string(),
            r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":-1,"qty_micro":1000,"price_e4":1,"gst_bp":0}]}"#.to_string(),
        ] {
            assert!(return_totals_json(&bad).starts_with(r#"{"ok":false"#), "{bad}");
        }
        // Two rates, one unit back already, and the refund held to the bill.
        let two = r#"{"product":1,"qty_micro":1000000,"price":"100","gst_bp":500},{"product":1,"qty_micro":1000000,"price":"100","gst_bp":1800}"#;
        let more = |bill: &str, rest: &str| return_totals_json(&format!(r#"{{"tax_mode":"EXCLUSIVE","after_discount":true,"bill":[{bill}],"back":[{{"product":1,"qty_micro":1000000,"price":"100","gst_bp":500}}]{rest}}}"#));
        assert!(more(two, "").contains(r#""total":"10500""#));
        let gone = r#","earlier":[{"product":1,"qty_micro":1000000,"price":"100","gst_bp":500}]"#;
        assert!(more(two, gone).contains(r#""total":"11800""#));
        assert!(more(two, r#","left":{"bill_total_paise":22300,"given_back_paise":12000}"#).contains(r#""total":"10300","gst":"500""#));
        let once = r#"{"product":1,"qty_micro":1000000,"price":"100","gst_bp":500}"#;
        assert!(more(once, r#","left":{"bill_total_paise":10000,"given_back_paise":0}"#).contains("REFUND_ABOVE_BILL"));
        assert!(more(once, r#","left":{"bill_total_paise":10500,"given_back_paise":0,"cash_left_paise":5000}"#).contains(r#""limit":"5000""#));
        for bad in [r#","left":{"bill_total_paise":1}"#, r#","earlier":[{"product":1,"qty_micro":0,"price":"1","gst_bp":0}]"#, r#","left":{"bill_total_paise":9000000000000000000,"given_back_paise":0}"#] {
            assert!(more(once, bad).contains("BAD_"), "{bad}");
        }
        // The largest return allowed does not overflow.
        let big = vec![r#"{"product":1,"qty_micro":100000000000,"price":"99999999.999999999999999999","gst_bp":2800}"#; MAX_LINES].join(",");
        for mode in ["INCLUSIVE", "EXCLUSIVE", "NONE"] {
            let out = return_totals_json(&format!(r#"{{"tax_mode":"{mode}","after_discount":true,"bill_discount_paise":{MAX_PAISE},"bill":[{big}],"back":[{big}]}}"#));
            assert!(out.starts_with(r#"{"ok":true"#), "{mode}");
        }
    }

    #[test]
    fn a_purchase() {
        let ask = |rest: &str, line: &str| purchase_totals_json(&format!(r#"{{"prices_include_gst":false,"interstate":false,"claimable":true{rest},"lines":[{{"amount_paise":100000{line}}}]}}"#));
        let f = r#"{"taxable":"100000","cgst":"9000","sgst":"9000","igst":"0","claimable":"18000","round_off":"-40","total":"117960","stock":"100000"}"#;
        assert_eq!(ask(r#","round_off_paise":-40"#, r#","gst_bp":1800"#), format!(r#"{{"ok":true,"purchase":{{"bill":{f},"lines":[{f}]}}}}"#));
        for (rest, line) in [(r#","round_off_paise":101"#, ""), (r#","round_off_paise":-9223372036854775808"#, ""), (r#","x":1"#, ""), ("", r#","gst_bp":10001"#), ("", r#","gst_bp":-1"#), ("", r#","qty":1"#)] {
            assert!(ask(rest, line).starts_with(r#"{"ok":false"#), "{rest}{line}");
        }
        assert!(purchase_totals_json(r#"{"prices_include_gst":true,"interstate":true,"claimable":true,"lines":[{"amount_paise":-1}]}"#).contains("BAD_INPUT"));
        let big = vec![format!(r#"{{"amount_paise":{MAX_PAISE},"gst_bp":10000}}"#); MAX_LINES].join(",");
        assert!(purchase_totals_json(&format!(r#"{{"prices_include_gst":false,"interstate":true,"claimable":true,"lines":[{big}]}}"#)).contains(r#""total":"40000000000000000""#));
    }

    #[test]
    fn an_estimate() {
        let ask = |line: &str, rest: &str| estimate_totals_json(&format!(r#"{{"tax_mode":"EXCLUSIVE","lines":[{{"qty_milli":2000,"price_e4":999900,"gst_bp":1800{line}}}]{rest}}}"#));
        assert_eq!(
            ask(r#","discount_pct":"10""#, r#","charges":"50.25","bill_discount":"10.5""#),
            r#"{"ok":true,"estimate":{"subtotal":"19998","discount":"2000","taxable":"17998","gst":"3240","half":"1620","grand":"21200","round_off":"-38","total":"25175"}}"#
        );
        for (line, rest) in [(r#","discount_pct":"100.1""#, ""), (r#","discount_pct":"-1""#, ""), (r#","discount_pct":5"#, ""), (r#","product":1"#, ""), (r#","line_discount_paise":5"#, ""), ("", r#","charges":"-1""#), ("", r#","x":1"#)] {
            assert!(ask(line, rest).starts_with(r#"{"ok":false"#), "{line}{rest}");
        }
        // The other two functions refuse a percent.
        assert!(bill_totals_json(r#"{"tax_mode":"NONE","lines":[{"qty_milli":1,"price_e4":1,"gst_bp":0,"discount_pct":"5"}]}"#).starts_with(r#"{"ok":false"#));
        assert!(return_totals_json(r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":1,"qty_micro":1000,"price_e4":1,"gst_bp":0,"discount_pct":"5"}]}"#).starts_with(r#"{"ok":false"#));
        // A price out of a pack: 926.50 for 3, and 3 of them. Estimates only, and only with `price`.
        let pack = |price: &str| format!(r#"{{"tax_mode":"NONE","lines":[{{"qty_milli":3000,{price},"gst_bp":0}}]}}"#);
        assert!(estimate_totals_json(&pack(r#""price":"926.50","price_per":3"#)).contains(r#""subtotal":"92650""#));
        for bad in [r#""price":"1","price_per":0"#, r#""price":"1","price_per":140001"#, r#""price":"300000000","price_per":3"#, r#""price":"1","price_per":1.5"#, r#""price_e4":1,"price_per":3"#] {
            assert!(estimate_totals_json(&pack(bad)).starts_with(r#"{"ok":false"#), "{bad}");
        }
        // A pack can cost more than one piece may: 299,999,999.99 for 3 (Rs 30 crore).
        assert!(estimate_totals_json(&pack(r#""price":"299999999.99","price_per":3"#)).contains(r#""subtotal":"29999999999""#));
        assert!(bill_totals_json(&pack(r#""price":"926.50","price_per":3"#)).starts_with(r#"{"ok":false"#));
        assert!(return_totals_json(r#"{"tax_mode":"NONE","after_discount":true,"bill":[],"back":[{"product":1,"qty_micro":1000,"price":"1","price_per":3,"gst_bp":0}]}"#).starts_with(r#"{"ok":false"#));
        // The largest estimate allowed does not overflow, whatever the packs.
        let packs: Vec<String> = (0..MAX_LINES).map(|i| format!(r#"{{"qty_milli":100000000,"price":"99999999.999999999999999999","price_per":{},"gst_bp":10000}}"#, 140_000 - i)).collect();
        let out = estimate_totals_json(&format!(r#"{{"tax_mode":"INCLUSIVE","lines":[{}]}}"#, packs.join(",")));
        assert!(out.starts_with(r#"{"ok":true"#) && !out.contains("9223372036854775807"));
        let big = vec![r#"{"qty_milli":100000000,"price":"99999999.999999999999999999","discount_pct":"0.000000000000000001","gst_bp":10000}"#; MAX_LINES].join(",");
        for mode in ["INCLUSIVE", "EXCLUSIVE", "NONE"] {
            let out = estimate_totals_json(&format!(r#"{{"tax_mode":"{mode}","lines":[{big}],"charges":"99999999999.99"}}"#));
            assert!(out.starts_with(r#"{"ok":true"#) && !out.contains("9223372036854775807"), "{mode}");
        }
    }

    #[test]
    fn a_pay_run() {
        let ask = |rates: &str, salary: &str, wages: &str, takes: &str, slabs: &str, before: &str| {
            pay_run_json(&format!(r#"{{"rates":[{rates}],"lines":[{{"salary":[{salary}],"wages_e4":[{wages}],"takes":[{takes}],"slabs":[{slabs}],"before":[{before}],"extras":0}}]}}"#))
        };
        let (made_up, none) = ("100000,1000000,10000,2000000,120000", "0,0,0,0,0,0");
        assert_eq!(ask(made_up, "1500000,30,30,1", "", "1,1,0", "6,1000,0,100000000000,12000", none), r#"{"ok":true,"lines":[["1475000","25000","100000","14800","2000","0","1358200"]]}"#);
        assert_eq!(ask(made_up, "", "4000000,2000000", "1,1,0", "", none), r#"{"ok":true,"lines":[["60000","0","6000","600","0","0","53400"]]}"#);
        for (salary, wages, takes, slabs, before) in [
            ("1,0,1,0", "", "0,0,0", "", none), ("-1,1,1,0", "", "0,0,0", "", none), ("1,1,1", "", "0,0,0", "", none), ("1,1,1,0", "1", "0,0,0", "", none),
            ("1,1,3661,0", "", "0,0,0", "", none), ("", "-1", "0,0,0", "", none), ("", "1.5", "0,0,0", "", none), ("", "1", "3,0,0", "", none),
            ("", "1", "0,2,0", "", none), ("", "1", "0,0", "", none), ("", "1", "0,0,0", "0,1,1", none), ("", "1", "0,0,0", "1,1", none), ("", "1", "0,0,0", "", "0,50,0,0,0,0"), ("", "1", "0,0,0", "", "0"),
        ] {
            assert!(ask(made_up, salary, wages, takes, slabs, before).starts_with(r#"{"ok":false"#), "{salary} {wages} {takes} {slabs} {before}");
        }
        for rates in ["1000001,1,1,1,1", "1,1,1,1", "1,1,1,1,-1"] {
            assert!(ask(rates, "", "1", "0,0,0", "", none).starts_with(r#"{"ok":false"#), "{rates}");
        }
        // The largest allowed: no panic.
        let big = MAX_WAGE;
        assert!(ask(&format!("1000000,{big},1000000,{big},{big}"), &format!("{big},1,3660,0"), "", &format!("2,1,{big}"), &format!("12,{big},{big}"), none).starts_with(r#"{"ok":true"#));
    }

    #[test]
    fn a_loan() {
        assert_eq!(
            loan_figures_json(r#"{"principal_paise":1000000,"rate_pct":"12","months":12,"paid_paise":[100000,5000],"asked_paise":20000}"#),
            r#"{"ok":true,"loan":{"emi":"88800","outstanding":"914100","interest_paid":"19100","principal_paid":"85900","amount":"20000","interest":"9100","principal":"10900"}}"#
        );
        for bad in [r#""rate_pct":"-1","months":1"#, r#""rate_pct":"1000","months":1"#, r#""rate_pct":"1","months":601"#, r#""rate_pct":"1","months":1.5"#, r#""rate_pct":"1","months":1,"emi_paise":-1"#, r#""rate_pct":"1","months":1,"paid_paise":[-1]"#, r#""rate_pct":"1","months":1,"x":1"#] {
            assert!(loan_figures_json(&format!(r#"{{"principal_paise":100,{bad}}}"#)).starts_with(r#"{"ok":false"#), "{bad}");
        }
        // Never paid, at the highest rate: no panic.
        let never = vec!["0"; MAX_LINES].join(",");
        assert!(loan_figures_json(&format!(r#"{{"principal_paise":{MAX_PAISE},"rate_pct":"999.999999999999999999","months":600,"paid_paise":[{never}]}}"#)).starts_with(r#"{"ok":true"#));
    }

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
            r#"{"tax_mode":"NONE","lines":[{"qty_micro":1500,"price_e4":1,"gst_bp":0}]}"#,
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

    #[test]
    fn statements_and_ageing() {
        let ok = |sale: &str| customer_statement_json(&format!(r#"{{"from":20261104,"sales":[{sale}],"invoices":[[20261103,100000,40000,0,1,0]],"returns":[[20261105,5000]],"receipts":[[20261104,10000]],"refunds":[]}}"#));
        assert_eq!(
            ok("[20261103,100000,40000,10000,0,1,20261103,30000]"),
            r#"{"ok":true,"rows":[["20261103","100000","0","0","100000"],["20261103","0","30000","0","70000"],["20261104","0","10000","0","60000"],["20261105","0","5000","0","55000"]],"window":["70000","55000","0","15000","0"]}"#
        );
        for bad in ["[20261103,1,1,0,0]", "[20261303,1,1,0,0,1]", "[20261103,10000000000001,1,0,0,1]", "[20261103,1,1,0,0,1,20261103]", "[20261103,1,1,0,0,1,5,1]"] {
            assert!(ok(bad).contains("BAD_INPUT"), "{bad}");
        }
        let pay = |bill: i64| supplier_statement_json(&format!(r#"{{"from":0,"bills":[[20261101,1000,300]],"linked":[[20261102,200,{bill},1]],"returns":[],"on_account":[]}}"#));
        assert_eq!(pay(0), r#"{"ok":true,"rows":[["20261101","1000","100","0","900"],["20261102","0","200","0","700"]],"window":["0","700","1000","300","0"]}"#);
        assert!(pay(1).contains("BAD_INPUT") && pay(-1).contains("BAD_INPUT"));
        let old = |who: i64| receivable_ageing_json(&format!(r#"{{"today":20261224,"customers":1,"bills":[[20261101,{who},10050]],"owed":[202]}}"#));
        assert_eq!(old(0), r#"{"ok":true,"customers":[["101","0","101","0","0","0","0","1","53","202"]],"all":["101","0","101","0","0","0","0","1","53","0"]}"#);
        assert!(old(1).contains("BAD_INPUT"));
    }

    #[test]
    fn gst_returns() {
        let month = |inter: &str| gstr3b_json(&format!(r#"{{"lists":[[[1000,0,90,90,0],[0,0,0,0,0],[0,0,0,0,0],[0,0,0,0,0],[0,0,0,0,0]],[{inter}],[[50,0,0,0],[50,0,0,0],[0,0,0,0]],[[1000,0,90,90],[0,0,0,0]]]}}"#));
        assert!(month("").starts_with(r#"{"ok":true,"lines":[["1000","0","90","90","0"],["0","0"],["0","90","90","0"],["0","50","0","0"],["50","0","0","0"],["0","40","90","0"],["0","0","0","0"]"#));
        for bad in ["[1]", "[1,2,3]", "[1,10000000000001]", "[1,-9223372036854775808]", "[1,1.5]"] {
            assert!(month(bad).contains(r#""ok":false"#), "{bad}");
        }
        let bill = |on: i64| gstr1_json(&format!(r#"{{"lists":[[[0,0,118,100,0,9,9]],[[{on},0,1800,100,0,9,9]],[]]}}"#));
        assert_eq!(bill(0), r#"{"ok":true,"lines":[["1","118","100","0","9","9"],["0","0","0","0","0","0"],["0","0","0","0","0","0"],["1","100","0","9","9","118"],["0","0","0","0","0","0"],["2"],[],["0","0","1800","1","100","0","9","9"]]}"#);
        assert!(gstr1_json(r#"{"lists":[[],[]]}"#).contains("BAD_INPUT"));
        assert!(bill(1).contains("BAD_INPUT") && bill(-1).contains("BAD_INPUT"));
    }

    #[test]
    fn a_day_book() {
        let ask = |day: &str, row: &str| day_book_json(&format!(r#"{{"lists":[[{day}],[[20261101,1,1,500,0]],[[100,0,1,0,1,0,1]],[[20261102,0,0,30],{row}]]}}"#));
        let out = ask("[20261103,0,0]", "[20261103,4,0,7]");
        assert!(out.starts_with(r#"{"ok":true,"lines":[["530","523","0","0","7","0","100"],["0","0"]"#), "{out}");
        assert!(ask("[20261103,1,9]", "[20261103,7,3,7]").contains(r#"[["9","9","0","0","0","7","100"]"#));
        for (day, row) in [("", "[1,4,0,7]"), ("[1,0]", "[1,4,0,7]"), ("[1,0,0]", "[1,8,0,7]"), ("[1,0,0]", "[1,-1,0,7]"), ("[1,0,0]", "[1,4,0]"), ("[1,0,0],[2,0,0]", "[1,4,0,7]")] {
            assert!(ask(day, row).contains("BAD_INPUT"), "{day} {row}");
        }
    }
}
