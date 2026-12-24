//! One invoice, with its figures settled, and the PDF of it.

use crate::world::{can_show, Page};
use bookledger_core::money::{round_div, INR};
use serde_json::{json, Value};
use typst::layout::{Frame, FrameItem};
use typst_layout::PagedDocument;

/// The four designs of the web.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Model {
    Classic,
    Modern,
    Bold,
    Compact,
}

impl Model {
    pub const ALL: [Model; 4] = [Model::Classic, Model::Modern, Model::Bold, Model::Compact];

    /// As `print_settings` names it.
    pub fn id(self) -> &'static str {
        match self {
            Model::Classic => "model-classic",
            Model::Modern => "model-modern",
            Model::Bold => "model-bold",
            Model::Compact => "model-compact",
        }
    }

    /// The design for what the shop saved on the web (`invoiceTemplate`; "" = never chose). The
    /// web's six older designs, and any value not known here, get the Classic grid: like the
    /// web's old "classic", which those shops print now, it is a bordered grid with every GST field.
    pub fn for_shop(saved: &str) -> Model {
        Model::ALL.into_iter().find(|m| m.id() == saved.trim()).unwrap_or(Model::Classic)
    }
}

/// What the document is, by the shop's GST registration.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DocKind {
    TaxInvoice,
    /// Composition scheme: no tax on it, and the declaration of rule 49.
    BillOfSupply,
    /// A shop with no GST registration.
    Invoice,
}

#[derive(Clone, Debug, Default)]
pub struct Shop {
    pub name: String,
    pub address: String,
    pub phone: String,
    pub email: String,
    pub gstin: String,
    /// "Kerala (32)"
    pub state: String,
    pub upi: String,
    pub bank_name: String,
    pub account_no: String,
    pub ifsc: String,
    /// PNG, JPEG, GIF, WebP or SVG.
    pub logo: Option<Vec<u8>>,
    pub signature: Option<Vec<u8>>,
}

#[derive(Clone, Debug, Default)]
pub struct Buyer {
    pub name: String,
    pub address: String,
    pub ship_address: String,
    pub gstin: String,
    pub state: String,
    pub phone: String,
}

/// Millionths, as the local copy keeps decimals: a quantity, a rate, a percentage.
pub type Micro = i64;
/// Paise.
pub type Paise = i64;

#[derive(Clone, Debug, Default)]
pub struct Line {
    pub name: String,
    pub note: String,
    pub hsn: String,
    pub unit: String,
    pub qty: Micro,
    pub rate: Micro,
    pub discount: Paise,
    pub discount_pct: Micro,
    pub taxable: Paise,
    pub tax_pct: Micro,
    /// With tax: what the line shows on a document without tax columns.
    pub total: Paise,
}

/// Tax split: IGST alone for another state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum By {
    CentralState { central: Paise, state: Paise },
    Integrated(Paise),
}

#[derive(Clone, Debug)]
pub struct Rate {
    pub pct: Micro,
    pub taxable: Paise,
    pub tax: By,
    pub total: Paise,
}

/// A row above the total: "Subtotal", "Discount" (negative), "CGST" ...
#[derive(Clone, Debug)]
pub struct Row {
    pub label: String,
    pub amount: Paise,
}

#[derive(Clone, Debug)]
pub struct Totals {
    pub taxable: Paise,
    pub tax: By,
    pub total_tax: Paise,
    pub round_off: Paise,
    pub payable: Paise,
    pub paid: Paise,
    pub balance: Paise,
    /// What the customer owed before.
    pub previous: Paise,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TaxTable {
    Off,
    Below,
    Beside,
}

/// What the shop chose to print (Customise invoice).
#[derive(Clone, Debug)]
pub struct Parts {
    pub logo: bool,
    pub gstin: bool,
    pub hsn: bool,
    pub client_address: bool,
    pub phone: bool,
    pub words: bool,
    pub terms: bool,
    pub sign: bool,
    pub note: bool,
    pub party_balance: bool,
    pub bank: bool,
    pub discount: bool,
    pub unit: bool,
    pub tax_table: TaxTable,
    pub footer: bool,
}

impl Default for Parts {
    fn default() -> Parts {
        Parts { logo: true, gstin: true, hsn: true, client_address: true, phone: true, words: true, terms: true, sign: true, note: false, party_balance: false, bank: true, discount: true, unit: true, tax_table: TaxTable::Below, footer: true }
    }
}

#[derive(Clone, Debug)]
pub struct Invoice {
    pub kind: DocKind,
    pub shop: Shop,
    pub buyer: Buyer,
    pub number: String,
    /// As they are printed: "17 Dec 2026".
    pub date: String,
    pub due: String,
    pub place_of_supply: String,
    pub reverse_charge: bool,
    pub eway: String,
    pub vehicle: String,
    pub lines: Vec<Line>,
    pub rates: Vec<Rate>,
    /// A discounted bill: these rows, adding up to the total, take the place of the usual ones.
    pub rows: Option<Vec<Row>>,
    pub totals: Totals,
    /// SGST is UTGST in a union territory without a legislature.
    pub union_territory: bool,
    /// The UPI payment address with the amount in it; empty = no code.
    pub upi_uri: String,
    pub terms: Vec<String>,
    pub footer: String,
    pub sign_label: String,
    /// The shop's own fields: (label, value).
    pub custom: Vec<(String, String)>,
    pub parts: Parts,
    /// "#1e3a5f"
    pub accent: String,
}

#[derive(Clone, Debug)]
pub struct Pdf {
    pub bytes: Vec<u8>,
    pub pages: usize,
    /// The text of each page, as it is printed: for a search, and for the tests.
    pub text: Vec<String>,
    /// What the person who prints should know: a picture that could not be read, letters that no
    /// font of the app has. Empty = all well.
    pub problems: Vec<String>,
}

const COMPOSITION: &str = "Composition taxable person, not eligible to collect tax on supplies";

fn money(p: Paise) -> String {
    INR.format_number(p)
}

/// 12.500000 -> "12.5"
fn plain(m: Micro) -> String {
    let (whole, part) = (m.unsigned_abs() / 1_000_000, m.unsigned_abs() % 1_000_000);
    let part = format!("{part:06}");
    let part = part.trim_end_matches('0');
    format!("{}{whole}{}{part}", if m < 0 { "\u{2212}" } else { "" }, if part.is_empty() { "" } else { "." })
}

fn rate(m: Micro) -> String {
    money(round_div(m as i128, 10_000))
}

/// "Rupees Five Hundred and Seventy Five and Fifty Paise Only", in crore and lakh.
pub fn words(p: Paise) -> String {
    const ONES: [&str; 20] = ["", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve", "Thirteen", "Fourteen", "Fifteen", "Sixteen", "Seventeen", "Eighteen", "Nineteen"];
    const TENS: [&str; 10] = ["", "", "Twenty", "Thirty", "Forty", "Fifty", "Sixty", "Seventy", "Eighty", "Ninety"];
    fn below_100(n: u64, out: &mut Vec<&'static str>) {
        if n < 20 {
            out.push(ONES[n as usize]);
        } else {
            out.push(TENS[(n / 10) as usize]);
            out.push(ONES[(n % 10) as usize]);
        }
    }
    fn number(n: u64, out: &mut Vec<&'static str>) {
        let before = out.len();
        if n >= 10_000_000 {
            number(n / 10_000_000, out);
            out.push("Crore");
        }
        for (size, name) in [(100_000, "Lakh"), (1_000, "Thousand"), (100, "Hundred")] {
            let k = n % 10_000_000 / size % if size == 100 { 10 } else { 100 };
            if k > 0 {
                below_100(k, out);
                out.push(name);
            }
        }
        if n % 100 > 0 {
            if out.len() > before {
                out.push("and");
            }
            below_100(n % 100, out);
        }
    }
    let mut out = vec![if p < 0 { "Minus Rupees" } else { "Rupees" }];
    let (rupees, paise) = (p.unsigned_abs() / 100, p.unsigned_abs() % 100);
    if rupees == 0 {
        out.push("Zero");
    }
    number(rupees, &mut out);
    if paise > 0 {
        out.push("and");
        below_100(paise, &mut out);
        out.push("Paise");
    }
    out.push("Only");
    out.retain(|w| !w.is_empty());
    out.join(" ")
}

fn tax(t: By) -> Value {
    match t {
        By::CentralState { central, state } => json!([money(central), money(state)]),
        By::Integrated(t) => json!([money(t)]),
    }
}

/// What the template reads: every figure as it is printed.
fn data(inv: &Invoice, model: Model, logo: bool, signature: bool, qr: bool) -> Value {
    let p = &inv.parts;
    let tax_doc = inv.kind == DocKind::TaxInvoice;
    let t = &inv.totals;
    let inter = matches!(t.tax, By::Integrated(_));
    let heads: &[&str] = if inter { &["IGST"] } else if inv.union_territory { &["CGST", "UTGST"] } else { &["CGST", "SGST"] };

    let mut rows: Vec<(String, Paise)> = Vec::new();
    match &inv.rows {
        Some(r) => rows.extend(r.iter().map(|r| (r.label.clone(), r.amount))),
        None => {
            if tax_doc {
                rows.push(("Taxable value".into(), t.taxable));
                match t.tax {
                    By::CentralState { central, state } => rows.extend([(heads[0].into(), central), (heads[1].into(), state)]),
                    By::Integrated(i) => rows.push((heads[0].into(), i)),
                }
            } else {
                rows.push(("Value of goods".into(), t.taxable + t.total_tax));
            }
            if t.round_off != 0 {
                rows.push(("Round off".into(), t.round_off));
            }
        }
    }
    let rupees = |p| INR.format(p);
    // The law wants the GSTINs, the HSN code and the buyer's address on a tax invoice.
    let locked = |on: bool| on || tax_doc;
    json!({
        "model": model.id(),
        "accent": inv.accent,
        "title": match inv.kind { DocKind::TaxInvoice => "Tax Invoice", DocKind::BillOfSupply => "Bill of Supply", DocKind::Invoice => "Invoice" },
        "bill": inv.kind == DocKind::BillOfSupply,
        "tax": tax_doc,
        "declaration": if inv.kind == DocKind::BillOfSupply { COMPOSITION } else { "" },
        "logo": logo, "signature": signature, "qr": qr,
        "shop": {
            "name": inv.shop.name, "address": inv.shop.address,
            "phone": if p.phone { inv.shop.phone.as_str() } else { "" },
            "email": if p.phone { inv.shop.email.as_str() } else { "" },
            "gstin": if locked(p.gstin) && inv.kind != DocKind::Invoice { inv.shop.gstin.as_str() } else { "" },
            "state": inv.shop.state,
            "upi": if p.bank { inv.shop.upi.as_str() } else { "" },
            "bank": if p.bank {
                let s = &inv.shop;
                [s.bank_name.clone(), if s.account_no.is_empty() { String::new() } else { format!("A/c {}", s.account_no) }, if s.ifsc.is_empty() { String::new() } else { format!("IFSC {}", s.ifsc) }]
                    .into_iter().filter(|x| !x.is_empty()).collect::<Vec<_>>().join(" · ")
            } else { String::new() },
        },
        "buyer": {
            "name": inv.buyer.name,
            "address": if locked(p.client_address) { inv.buyer.address.as_str() } else { "" },
            "ship": inv.buyer.ship_address,
            "gstin": if !inv.buyer.gstin.is_empty() { inv.buyer.gstin.as_str() } else if tax_doc { "Unregistered" } else { "" },
            "state": inv.buyer.state,
            "phone": if p.phone { inv.buyer.phone.as_str() } else { "" },
        },
        "number": inv.number, "date": inv.date, "due": inv.due, "place": inv.place_of_supply,
        "reverse": if inv.reverse_charge { "Yes" } else { "No" },
        "eway": inv.eway, "vehicle": inv.vehicle,
        "hsn": locked(p.hsn), "unit": p.unit, "discount": p.discount,
        "lines": inv.lines.iter().map(|l| json!({
            "name": l.name, "note": if p.note { l.note.as_str() } else { "" },
            "hsn": if l.hsn.is_empty() { "—" } else { l.hsn.as_str() },
            "qty": plain(l.qty), "unit": l.unit, "rate": rate(l.rate),
            "discount": if l.discount > 0 { money(l.discount) } else { String::new() },
            "pct": if l.discount_pct > 0 { format!("{}%", plain(l.discount_pct)) } else { String::new() },
            "taxable": money(l.taxable), "tax": format!("{}%", plain(l.tax_pct)), "total": money(l.total),
        })).collect::<Vec<_>>(),
        "table": match p.tax_table { _ if !tax_doc => "off", TaxTable::Off => "off", TaxTable::Below => "below", TaxTable::Beside => "beside" },
        "heads": heads,
        "rates": inv.rates.iter().map(|r| json!({"pct": format!("{}%", plain(r.pct)), "taxable": money(r.taxable), "tax": tax(r.tax), "total": money(r.total)})).collect::<Vec<_>>(),
        "taxes": {"taxable": money(t.taxable), "tax": tax(t.tax), "total": money(t.total_tax)},
        "rows": rows.into_iter().map(|(l, a)| json!([l, money(a)])).collect::<Vec<_>>(),
        "total": rupees(t.payable),
        "paid": if t.paid > 0 { money(-t.paid) } else { String::new() },
        "balance": rupees(t.balance),
        "previous": if p.party_balance && t.previous != 0 { json!([money(t.previous), rupees(t.previous + t.payable)]) } else { Value::Null },
        "words": if p.words { words(t.payable) } else { String::new() },
        "terms": if p.terms { inv.terms.clone() } else { Vec::new() },
        "sign": p.sign, "sign_label": inv.sign_label,
        "footer": if p.footer { inv.footer.as_str() } else { "" },
        "custom": inv.custom,
    })
}

/// Black squares on white, as an SVG the template can place.
fn qr_svg(text: &str) -> Option<Vec<u8>> {
    let code = qrcode::QrCode::with_error_correction_level(text, qrcode::EcLevel::M).ok()?;
    let n = code.width();
    let mut path = String::new();
    for (i, c) in code.to_colors().into_iter().enumerate() {
        if c == qrcode::Color::Dark {
            path.push_str(&format!("M{} {}h1v1h-1z", i % n, i / n));
        }
    }
    Some(format!("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {n} {n}\" shape-rendering=\"crispEdges\"><path d=\"{path}\"/></svg>").into_bytes())
}

/// Every text of the data, for `can_show`.
pub(crate) fn letters(v: &Value, out: &mut Vec<char>) {
    match v {
        Value::String(s) => out.extend(s.chars().filter(|c| !can_show(*c))),
        Value::Array(a) => a.iter().for_each(|v| letters(v, out)),
        Value::Object(o) => o.values().for_each(|v| letters(v, out)),
        _ => {}
    }
}

/// Is this a picture the page can show? Tried on its own, so that a broken logo costs the logo
/// and not the invoice.
fn readable(picture: &[u8]) -> bool {
    let page = Page::new("#set page(width: 40pt, height: 40pt, margin: 0pt)\n#image(\"/p\", width: 40pt, height: 40pt, fit: \"contain\")", vec![("/p", picture.to_vec())]);
    typst::compile::<PagedDocument>(&page).output.is_ok_and(|d| typst_pdf::pdf(&d, &Default::default()).is_ok())
}

pub(crate) fn lay_out(inv: &Invoice, model: Model) -> Result<(PagedDocument, Vec<String>), String> {
    let mut problems = Vec::new();
    let mut files = Vec::new();
    let mut picture = |on: bool, name, bytes: &Option<Vec<u8>>, what: &str| match bytes {
        Some(b) if on && readable(b) => {
            files.push((name, b.clone()));
            true
        }
        Some(_) if on => {
            problems.push(format!("The {what} could not be read and is left out."));
            false
        }
        _ => false,
    };
    let logo = picture(inv.parts.logo, "/logo", &inv.shop.logo, "logo");
    let signature = picture(inv.parts.sign, "/signature", &inv.shop.signature, "signature");
    let qr = (!inv.upi_uri.is_empty()).then(|| qr_svg(&inv.upi_uri)).flatten();
    if qr.is_none() && !inv.upi_uri.is_empty() {
        problems.push("The UPI code could not be made and is left out.".into());
    }
    let mut d = data(inv, model, logo, signature, qr.is_some());
    files.extend(qr.map(|q| ("/qr", q)));
    if !(inv.accent.len() == 7 && inv.accent.starts_with('#') && inv.accent[1..].bytes().all(|b| b.is_ascii_hexdigit())) {
        d["accent"] = json!("#111418");
    }
    let mut unknown = Vec::new();
    letters(&d, &mut unknown);
    unknown.sort();
    unknown.dedup();
    if !unknown.is_empty() {
        problems.push(format!("No font here has these letters: {}", unknown.iter().take(20).map(char::to_string).collect::<Vec<_>>().join(" ")));
    }
    files.push(("/d.json", d.to_string().into_bytes()));
    let page = Page::new(include_str!("invoice.typ"), files);
    let made = typst::compile::<PagedDocument>(&page);
    // Typst keeps what it worked out; a shop that prints all day must not fill the memory.
    typst::comemo::evict(4);
    match made.output {
        Ok(doc) => Ok((doc, problems)),
        Err(e) => Err(e.iter().map(|e| e.message.to_string()).collect::<Vec<_>>().join("; ")),
    }
}

pub(crate) fn text_of(f: &Frame) -> String {
    let mut parts = Vec::new();
    for (_, item) in f.items() {
        match item {
            FrameItem::Text(t) => parts.push(t.text.trim().to_string()),
            FrameItem::Group(g) => parts.push(text_of(&g.frame)),
            _ => {}
        }
    }
    parts.retain(|p| !p.is_empty());
    parts.join(" ")
}

/// The invoice as a PDF file. About 5 ms; the first one in a run 30 ms.
pub fn pdf(inv: &Invoice, model: Model) -> Result<Pdf, String> {
    let (doc, problems) = lay_out(inv, model)?;
    let bytes = typst_pdf::pdf(&doc, &typst_pdf::PdfOptions::default()).map_err(|e| e.iter().map(|e| e.message.to_string()).collect::<Vec<_>>().join("; "))?;
    let text = doc.pages().iter().map(|p| text_of(&p.frame)).collect();
    Ok(Pdf { bytes, pages: doc.pages().len(), text, problems })
}

