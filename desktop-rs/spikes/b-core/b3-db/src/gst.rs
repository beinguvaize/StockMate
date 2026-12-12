//! Port of just enough of the web money rules to run the golden cases:
//!   src/lib/taxLine.js        computeLineTax
//!   src/lib/gstEngine.js      calculateGST (totals, round off)
//!   src/lib/documentTotals.js documentGst / documentFinalTotal
//!   src/lib/orderDiscount.js  orderDiscountShares
//!   src/lib/purchaseLineTax.js computePurchaseLineTax
//! Exact arithmetic (money::Q); rounding happens where the web rounds.

use crate::money::Q;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum TaxMode {
    Exclusive,
    Inclusive,
    None,
}

impl TaxMode {
    pub fn parse(s: &str) -> TaxMode {
        match s.trim().to_ascii_uppercase().as_str() {
            "INCLUSIVE" => TaxMode::Inclusive,
            "NONE" => TaxMode::None,
            _ => TaxMode::Exclusive,
        }
    }
}

#[derive(Clone, Debug)]
pub struct LineIn {
    pub qty: Q,
    pub rate: Q,
    pub discount_percent: Q,
    pub discount_abs: Q,
    pub tax_rate: Q,
}

#[derive(Clone, Debug)]
pub struct LineOut {
    pub gross: Q,
    pub discount: Q,
    pub taxable: Q,
    pub cgst: Q,
    pub sgst: Q,
    pub igst: Q,
}

pub struct LineTax {
    pub gross: Q,
    pub discount: Q,
    pub taxable: Q,
    pub tax: Q,
    pub cgst: Q,
    pub sgst: Q,
    pub igst: Q,
}

/// taxLine.js computeLineTax (cess omitted: no golden case carries cess).
pub fn compute_line_tax(qty: Q, rate: Q, disc_abs: Q, disc_pct: Q, tax_rate: Q, interstate: bool, inclusive: bool) -> LineTax {
    let hundred = Q::int(100);
    let gross = qty * rate;
    let discount = if !disc_pct.is_zero() { gross * disc_pct / hundred } else { disc_abs };
    let net = gross - discount;
    let divisor = Q::int(1) + tax_rate / hundred;
    let taxable = if inclusive && !divisor.is_zero() { net / divisor } else { net };
    let tax = taxable * tax_rate / hundred;
    let half = tax / Q::int(2);
    let (cgst, sgst, igst) = if interstate { (Q::zero(), Q::zero(), tax) } else { (half, half, Q::zero()) };
    LineTax { gross, discount, taxable, tax, cgst, sgst, igst }
}

pub fn is_interstate(a: &str, b: &str) -> bool {
    let a = a.trim().to_lowercase();
    let b = b.trim().to_lowercase();
    !a.is_empty() && !b.is_empty() && a != b
}

#[derive(Debug)]
pub struct GstTotals {
    pub lines: Vec<LineOut>,
    pub subtotal: i64,
    pub discount: i64,
    pub taxable: i64,
    pub cgst: i64,
    pub sgst: i64,
    pub igst: i64,
    pub total_tax: i64,
    pub round_off: i64,
    pub grand_total: i64,
    /// exact (grand - raw) before rounding, for diagnostics
    pub round_off_exact: Q,
}

/// gstEngine.calculateGST. Totals are the exact sums of unrounded lines, rounded to the paisa once.
pub fn calculate_gst(lines: &[LineIn], shop_state: &str, party_state: &str, mode: TaxMode) -> GstTotals {
    let inclusive = mode == TaxMode::Inclusive;
    let interstate = is_interstate(shop_state, party_state);
    let mut out = vec![];
    let (mut sub, mut disc, mut tx, mut c, mut s, mut i) = (Q::zero(), Q::zero(), Q::zero(), Q::zero(), Q::zero(), Q::zero());
    for l in lines {
        let r = if mode == TaxMode::None { Q::zero() } else { l.tax_rate.max(Q::zero()) };
        let dabs = if l.discount_percent.is_zero() { l.discount_abs } else { Q::zero() };
        let t = compute_line_tax(l.qty, l.rate, dabs, l.discount_percent, r, interstate, inclusive);
        sub = sub + t.gross;
        disc = disc + t.discount;
        tx = tx + t.taxable;
        c = c + t.cgst;
        s = s + t.sgst;
        i = i + t.igst;
        out.push(LineOut { gross: t.gross, discount: t.discount, taxable: t.taxable, cgst: t.cgst, sgst: t.sgst, igst: t.igst });
    }
    let total_tax = c + s + i;
    let raw = tx + total_tax;
    let grand = Q::int(raw.js_round_rupees());
    GstTotals {
        lines: out,
        subtotal: sub.paise_r(),
        discount: disc.paise_r(),
        taxable: tx.paise_r(),
        cgst: c.paise_r(),
        sgst: s.paise_r(),
        igst: i.paise_r(),
        total_tax: total_tax.paise_r(),
        round_off: (grand - raw).paise_r(),
        grand_total: grand.paise_r(),
        round_off_exact: grand - raw,
    }
}

/// documentTotals.documentFinalTotal: max(0, grand + charges - bill discount).
pub fn document_final_total(grand_paise: i64, charges: Q, bill_discount: Q) -> i64 {
    (Q::paise(grand_paise) + charges - bill_discount).max(Q::zero()).paise_r()
}

/// orderDiscount.orderDiscountShares -> (discount given, shares) in paise.
pub fn order_discount_shares(values: &[Q], discount: Q) -> (i64, Vec<i64>) {
    let total = values.iter().fold(Q::zero(), |a, b| a + *b);
    let d = Q::paise(discount.paise_r()).max(Q::zero()).min(Q::paise(total.paise_r()));
    if !(d > Q::zero()) || !(total > Q::zero()) {
        return (0, values.iter().map(|_| 0).collect());
    }
    let last = values.len() - 1;
    let mut shares: Vec<i64> = values.iter().enumerate().map(|(i, v)| if i == last { 0 } else { (d * *v / total).paise_r() }).collect();
    let others: i64 = shares.iter().sum();
    shares[last] = d.paise_r() - others;
    (d.paise_r(), shares)
}

// ---------------------------------------------------------------- purchases

pub fn clean_gstin(g: &str) -> String {
    g.trim().to_uppercase().chars().filter(|c| !c.is_whitespace()).collect()
}

/// ^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[0-9A-Z]{1}Z[0-9A-Z]{1}$
pub fn is_valid_gstin(g: &str) -> bool {
    let b: Vec<char> = clean_gstin(g).chars().collect();
    if b.len() != 15 {
        return false;
    }
    let d = |c: char| c.is_ascii_digit();
    let u = |c: char| c.is_ascii_uppercase();
    b[0..2].iter().all(|c| d(*c))
        && b[2..7].iter().all(|c| u(*c))
        && b[7..11].iter().all(|c| d(*c))
        && u(b[11])
        && (d(b[12]) || u(b[12]))
        && b[13] == 'Z'
        && (d(b[14]) || u(b[14]))
}

#[derive(Default)]
pub struct Business {
    pub gst_no: String,
    pub state_code: String,
    pub tax_mode: String,
    pub registration_type: String,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum RegType {
    Regular,
    Composition,
    Unregistered,
}

pub fn registration_type(b: &Business) -> RegType {
    match b.registration_type.trim().to_uppercase().as_str() {
        "REGULAR" => return RegType::Regular,
        "COMPOSITION" => return RegType::Composition,
        "UNREGISTERED" => return RegType::Unregistered,
        _ => {}
    }
    if b.tax_mode.trim().eq_ignore_ascii_case("NONE") || b.gst_no.trim().is_empty() {
        RegType::Unregistered
    } else {
        RegType::Regular
    }
}

/// shopStateCode: explicit 2-digit code, else the GSTIN's first two digits.
/// (The state-name lookup branch, stateCodeFor, is not ported: no golden case uses it.)
pub fn shop_state_code(b: &Business) -> String {
    let e = b.state_code.trim();
    if e.len() == 2 && e.chars().all(|c| c.is_ascii_digit()) {
        return e.to_string();
    }
    let g = clean_gstin(&b.gst_no);
    if g.len() >= 2 && g[..2].chars().all(|c| c.is_ascii_digit()) {
        return g[..2].to_string();
    }
    String::new()
}

#[derive(Debug)]
pub struct PurchaseTax {
    pub recorded: bool,
    pub inclusive: bool,
    pub interstate: bool,
    pub tax_rate: Option<Q>,
    pub taxable: i64,
    pub cgst: i64,
    pub sgst: i64,
    pub igst: i64,
    pub tax: i64,
    pub tax_on_top: i64,
    pub bill_total: i64,
    pub itc_eligible: bool,
    pub supplier_gstin: Option<String>,
    pub place_of_supply: Option<String>,
    pub stock_amount: i64,
}

pub fn purchase_line_tax(amount: Q, rate: Option<Q>, business: &Business, supplier_gstin: &str, inclusive: Option<bool>) -> PurchaseTax {
    let rate = rate.filter(|r| *r >= Q::zero() && *r <= Q::int(100));
    let mode = if business.tax_mode.trim().is_empty() { "EXCLUSIVE".to_string() } else { business.tax_mode.trim().to_uppercase() };
    let inclusive = inclusive.unwrap_or(mode != "EXCLUSIVE");
    let gstin = clean_gstin(supplier_gstin);
    let registered = is_valid_gstin(&gstin);
    let home = shop_state_code(business);
    let sup_state = if registered { gstin[..2].to_string() } else { String::new() };
    let interstate = !home.is_empty() && !sup_state.is_empty() && home != sup_state;
    let itc = registration_type(business) == RegType::Regular && registered;
    let supplier_gstin = if registered { Some(gstin.clone()) } else { None };
    let place = if home.is_empty() { None } else { Some(home.clone()) };
    let amt = amount.paise_r();
    let Some(r) = rate else {
        return PurchaseTax {
            recorded: false, inclusive, interstate, tax_rate: None, taxable: amt, cgst: 0, sgst: 0, igst: 0, tax: 0,
            tax_on_top: 0, bill_total: amt, itc_eligible: false, supplier_gstin, place_of_supply: place, stock_amount: amt,
        };
    };
    let l = compute_line_tax(Q::int(1), amount, Q::zero(), Q::zero(), r, interstate, inclusive);
    let taxable = l.taxable.paise_r();
    let igst = l.igst.paise_r();
    let (cgst, sgst) = if interstate {
        (l.cgst.paise_r(), l.sgst.paise_r())
    } else {
        let whole = l.tax.paise_r();
        let c = Q::new(whole as i128, 200).paise_r();
        (c, whole - c)
    };
    let tax = cgst + sgst + igst;
    let taxable_out = if inclusive { amt - tax } else { taxable };
    let bill_total = if inclusive { amt } else { taxable_out + tax };
    PurchaseTax {
        recorded: true, inclusive, interstate, tax_rate: Some(r), taxable: taxable_out, cgst, sgst, igst, tax,
        tax_on_top: if inclusive { 0 } else { tax }, bill_total, itc_eligible: itc, supplier_gstin, place_of_supply: place,
        stock_amount: if itc && bill_total > 0 { bill_total - tax } else { bill_total },
    }
}

// ------------------------------------------------- web-compat (f64) variant

/// Exact value of an f64 as a rational (for JS toFixed / Math.round semantics).
pub fn f64_to_q(x: f64) -> Q {
    if x == 0.0 { return Q::zero(); }
    let bits = x.to_bits();
    let sign = if bits >> 63 == 1 { -1i128 } else { 1 };
    let exp = ((bits >> 52) & 0x7ff) as i32;
    let frac = (bits & ((1u64 << 52) - 1)) as i128;
    let (m, e) = if exp == 0 { (frac, -1074) } else { (frac | (1i128 << 52), exp - 1075) };
    if e >= 0 { Q::int(sign * (m << e)) } else {
        let mut m = m; let mut e = e;
        while e < 0 && m % 2 == 0 { m /= 2; e += 1; }
        assert!(-e < 120, "f64 too small for i128 rational");
        Q::new(sign * m, 1i128 << (-e))
    }
}
/// JS Number.prototype.toFixed(2) -> paise (ties: the larger n, on the exact binary value).
pub fn js_to_fixed2_paise(x: f64) -> i64 {
    let q = f64_to_q(x) * Q::int(100);
    q.js_round_rupees() as i64
}

/// calculateGST exactly as the browser computes it: f64, same operation order,
/// toFixed(2) on the float sums, Math.round for the grand total.
pub fn calculate_gst_webcompat(lines: &[(f64, f64, f64, f64, f64)], shop: &str, party: &str, mode: TaxMode) -> (Vec<[f64; 4]>, [i64; 9]) {
    let inclusive = mode == TaxMode::Inclusive;
    let inter = is_interstate(shop, party);
    let (mut sub, mut disc, mut tx, mut c, mut s, mut i) = (0f64, 0f64, 0f64, 0f64, 0f64, 0f64);
    let mut per = vec![];
    for &(qty, rate, dpct, dabs, tr) in lines {
        let r = if mode == TaxMode::None { 0.0 } else if tr.is_finite() && tr >= 0.0 { tr } else { 0.0 };
        let dabs = if dpct != 0.0 { 0.0 } else { dabs };
        let gross = qty * rate;
        let discount = if dpct != 0.0 { (gross * dpct) / 100.0 } else { dabs };
        let net = gross - discount;
        let divisor = 1.0 + (r + 0.0) / 100.0;
        let taxable = if inclusive && divisor != 0.0 { net / divisor } else { net };
        let tax = (taxable * r) / 100.0;
        let (lc, ls, li) = if inter { (0.0, 0.0, tax) } else { (tax / 2.0, tax / 2.0, 0.0) };
        sub += gross; disc += discount; tx += taxable; c += lc; s += ls; i += li;
        per.push([taxable, lc, ls, li]);
    }
    let total_tax = c + s + i;
    let raw = tx + total_tax;
    let grand = f64_to_q(raw).js_round_rupees() as f64;
    let round_off = grand - raw;
    (per, [sub, disc, tx, c, s, i, total_tax, round_off, grand].map(js_to_fixed2_paise))
}
