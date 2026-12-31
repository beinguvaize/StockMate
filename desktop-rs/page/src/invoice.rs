//! One invoice, with its figures settled, and the PDF of it.

use crate::world::{can_show, Page, width};
use bookledger_core::money::{round_div, INR};
use serde_json::{json, Value};
use typst::layout::{Abs, Frame, FrameItem, Point, Transform};
use typst_layout::PagedDocument;
use unicode_segmentation::UnicodeSegmentation;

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

/// Millionths, as the local copy keeps decimals: a rate, a percentage.
pub type Micro = i64;
/// Paise.
pub type Paise = i64;

/// A quantity with every place it has: it is printed as it is, never rounded.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Qty {
    minus: bool,
    whole: String,
    part: String,
}

impl Qty {
    /// "1.25", "-3", "1e-7": what a database or JSON writes. None = not a number, or absurdly long.
    pub fn parse(s: &str) -> Option<Qty> {
        let (minus, t) = s.trim().strip_prefix('-').map_or((false, s.trim()), |t| (true, t));
        let (t, exp) = t.split_once(['e', 'E']).map_or(Some((t, 0)), |(t, e)| Some((t, e.parse::<i32>().ok()?)))?;
        let (whole, part) = t.split_once('.').unwrap_or((t, ""));
        if whole.len() + part.len() == 0 || !whole.bytes().chain(part.bytes()).all(|b| b.is_ascii_digit()) || whole.len() + part.len() > 40 || exp.abs() > 40 {
            return None;
        }
        // the point moved: with zeros on both sides there is always enough to move over
        let point = whole.len() as i32 + exp + 40;
        let digits = format!("{0}{whole}{part}{0}", "0".repeat(40));
        let (whole, part) = digits.split_at(usize::try_from(point).ok()?);
        let (whole, part) = (whole.trim_start_matches('0').to_string(), part.trim_end_matches('0').to_string());
        Some(Qty { minus: minus && !(whole.is_empty() && part.is_empty()), whole, part })
    }
}

impl From<Micro> for Qty {
    fn from(m: Micro) -> Qty {
        let text = |n: u64| if n == 0 { String::new() } else { n.to_string() };
        let part = format!("{:06}", m.unsigned_abs() % 1_000_000);
        Qty { minus: m < 0, whole: text(m.unsigned_abs() / 1_000_000), part: part.trim_end_matches('0').to_string() }
    }
}

impl std::fmt::Display for Qty {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let whole = if self.whole.is_empty() { "0" } else { &self.whole };
        write!(f, "{}{whole}{}{}", if self.minus { "\u{2212}" } else { "" }, if self.part.is_empty() { "" } else { "." }, self.part)
    }
}

#[derive(Clone, Debug, Default)]
pub struct Line {
    pub name: String,
    pub note: String,
    pub hsn: String,
    pub unit: String,
    pub qty: Qty,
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
    pub(crate) doc: PagedDocument,
}

impl Pdf {
    /// Of a page (from 0), in thousandths of a millimetre.
    pub fn size(&self, page: usize) -> Option<(i64, i64)> {
        let s = self.doc.pages().get(page)?.frame.size();
        let um = |a: Abs| (a.to_mm() * 1000.0).round() as i64;
        Some((um(s.x), um(s.y)))
    }

    /// A page (from 0) as a picture for a printer: width and height in dots, then blue, green, red and
    /// 255 for each dot, row by row from the top.
    pub fn draw(&self, page: usize, dpi: u32) -> Option<(u32, u32, Vec<u8>)> {
        let p = self.doc.pages().get(page)?;
        let made = typst_render::render(p, &typst_render::RenderOptions { pixel_per_pt: (f64::from(dpi) / 72.0).into(), render_bleed: false });
        let (w, h) = (made.width(), made.height());
        let mut dots = made.take();
        for d in dots.chunks_exact_mut(4) {
            d.swap(0, 2);
        }
        Some((w, h, dots))
    }
}

const COMPOSITION: &str = "Composition taxable person, not eligible to collect tax on supplies";

fn money(p: Paise) -> String {
    INR.format_number(p)
}

/// 12.500000 -> "12.5"
fn plain(m: Micro) -> String {
    Qty::from(m).to_string()
}

/// How long a word may be to stay whole: letters, and their width in sizes of the text.
type Most = (usize, f64);

/// `s` with places to break in every word that is longer than `most`: a word with no spaces that is
/// wider than its column would run over the next one, or off the paper. Never inside a letter with
/// its signs.
fn breakable(s: &str, most: Most) -> String {
    s.split_inclusive(char::is_whitespace)
        .map(|w| {
            let letters: Vec<&str> = w.graphemes(true).collect();
            if letters.len() <= most.0 && w.trim_end().chars().map(width).sum::<f64>() <= most.1 {
                return w.to_string();
            }
            // after a virama the next letter belongs to this one
            letters.iter().map(|l| if l.ends_with(['\u{94d}', '\u{d4d}']) { l.to_string() } else { format!("{l}\u{200b}") }).collect()
        })
        .collect()
}

/// The longest word that surely has room, in every design: in a column of the items or a small field ...
const IN_COLUMN: Most = (20, 13.0);
/// ... the number of the invoice, which is printed larger ...
const IN_NUMBER: Most = (20, 11.0);
/// ... an HSN code or a unit. With a longer one the column gets a fixed width, so that the description keeps its room ...
const IN_CODE: Most = (10, 7.0);
/// ... a name ...
const IN_NAME: Most = (24, 18.0);
/// ... a line of its own.
const IN_LINE: Most = (40, 26.5);
/// More letters than this in one cell, and the row may go on over the page.
const LONG: usize = 600;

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
    let wide = |of: fn(&Line) -> &String| inv.lines.iter().any(|l| of(l).chars().count() > IN_CODE.0 || breakable(of(l), IN_CODE) != *of(l));
    let (small, name, line) = (|s: &str| breakable(s, IN_COLUMN), |s: &str| breakable(s, IN_NAME), |s: &str| breakable(s, IN_LINE));
    let lines: Vec<Value> = inv.lines.iter().map(|l| json!({
        "name": small(&l.name), "note": if p.note { small(&l.note) } else { String::new() },
        "long": l.name.chars().count() + if p.note { l.note.chars().count() } else { 0 } > LONG,
        "hsn": if l.hsn.is_empty() { "—".into() } else { breakable(&l.hsn, IN_CODE) },
        "qty": breakable(&l.qty.to_string(), IN_COLUMN), "unit": breakable(&l.unit, IN_CODE), "rate": rate(l.rate),
        "discount": if l.discount > 0 { money(l.discount) } else { String::new() },
        "pct": if l.discount_pct > 0 { format!("{}%", plain(l.discount_pct)) } else { String::new() },
        "taxable": money(l.taxable), "tax": format!("{}%", plain(l.tax_pct)), "total": money(l.total),
    })).collect();
    let shop = json!({
        "name": name(&inv.shop.name), "address": line(&inv.shop.address),
        "phone": if p.phone { line(&inv.shop.phone) } else { String::new() },
        "email": if p.phone { line(&inv.shop.email) } else { String::new() },
        "gstin": if locked(p.gstin) && inv.kind != DocKind::Invoice { inv.shop.gstin.as_str() } else { "" },
        "state": inv.shop.state,
        "upi": if p.bank { small(&inv.shop.upi) } else { String::new() },
        "bank": if p.bank {
            let s = &inv.shop;
            [small(&s.bank_name), if s.account_no.is_empty() { String::new() } else { format!("A/c {}", s.account_no) }, if s.ifsc.is_empty() { String::new() } else { format!("IFSC {}", s.ifsc) }]
                .into_iter().filter(|x| !x.is_empty()).collect::<Vec<_>>().join(" · ")
        } else { String::new() },
    });
    let buyer = json!({
        "name": name(&inv.buyer.name),
        "address": if locked(p.client_address) { line(&inv.buyer.address) } else { String::new() },
        "ship": line(&inv.buyer.ship_address),
        "gstin": if !inv.buyer.gstin.is_empty() { inv.buyer.gstin.as_str() } else if tax_doc { "Unregistered" } else { "" },
        "state": inv.buyer.state,
        "phone": if p.phone { line(&inv.buyer.phone) } else { String::new() },
    });
    json!({
        "model": model.id(),
        "accent": inv.accent,
        "title": match inv.kind { DocKind::TaxInvoice => "Tax Invoice", DocKind::BillOfSupply => "Bill of Supply", DocKind::Invoice => "Invoice" },
        "bill": inv.kind == DocKind::BillOfSupply,
        "tax": tax_doc,
        "declaration": if inv.kind == DocKind::BillOfSupply { COMPOSITION } else { "" },
        "logo": logo, "signature": signature, "qr": qr,
        "shop": shop, "buyer": buyer,
        "number": breakable(&inv.number, IN_NUMBER), "file_title": inv.number, "file_author": inv.shop.name, "date": inv.date, "due": inv.due, "place": small(&inv.place_of_supply),
        "reverse": if inv.reverse_charge { "Yes" } else { "No" },
        "eway": small(&inv.eway), "vehicle": small(&inv.vehicle),
        "wide_hsn": wide(|l| &l.hsn), "wide_unit": wide(|l| &l.unit),
        "hsn": locked(p.hsn), "unit": p.unit, "discount": p.discount,
        "lines": lines,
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
        "terms": if p.terms { inv.terms.iter().map(|t| small(t)).collect() } else { Vec::new() },
        "long_terms": p.terms && inv.terms.iter().map(|t| t.chars().count()).sum::<usize>() > LONG,
        "sign": p.sign, "sign_label": small(&inv.sign_label),
        "footer": if p.footer { line(&inv.footer) } else { String::new() },
        "custom": inv.custom.iter().map(|(l, v)| [small(l), small(v)]).collect::<Vec<_>>(),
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
            FrameItem::Text(t) => parts.push(t.text.replace("\u{200b}", "").trim().to_string()),
            FrameItem::Group(g) => parts.push(text_of(&g.frame)),
            _ => {}
        }
    }
    parts.retain(|p| !p.is_empty());
    parts.join(" ")
}

/// Is any text of this frame off the paper? The template has room for all of it; this is for what
/// nobody thought of. A row or a box that cannot go on over the page would lose its end silently.
fn off_paper(f: &Frame, at: Transform, paper: Point) -> bool {
    let slack = Abs::pt(1.0);
    f.items().any(|(pos, item)| match item {
        FrameItem::Text(t) => {
            let (from, to) = (pos.transform(at), (*pos + Point::with_x(t.width())).transform(at));
            from.x < -slack || from.y < -slack || to.x > paper.x + slack || to.y > paper.y + slack
        }
        FrameItem::Group(g) => off_paper(&g.frame, at.pre_concat(Transform::translate(pos.x, pos.y)).pre_concat(g.transform), paper),
        _ => false,
    })
}

/// The invoice as a PDF file. About 5 ms; the first one in a run 30 ms.
pub fn pdf(inv: &Invoice, model: Model) -> Result<Pdf, String> {
    let (doc, mut problems) = lay_out(inv, model)?;
    let off: Vec<String> = doc.pages().iter().enumerate().filter(|(_, p)| off_paper(&p.frame, Transform::identity(), p.frame.size().to_point())).map(|(i, _)| (i + 1).to_string()).collect();
    if !off.is_empty() {
        problems.push(format!("Some of the text does not fit on the paper: page {}.", off.join(", ")));
    }
    let bytes = typst_pdf::pdf(&doc, &typst_pdf::PdfOptions::default()).map_err(|e| e.iter().map(|e| e.message.to_string()).collect::<Vec<_>>().join("; "))?;
    let text = doc.pages().iter().map(|p| text_of(&p.frame)).collect();
    Ok(Pdf { bytes, pages: doc.pages().len(), text, problems, doc })
}


#[cfg(test)]
mod tests {
    use super::*;

    /// Every piece of text with its place: page, left, right, base line, size.
    fn places(f: &Frame, at: Transform, out: &mut Vec<(f64, f64, f64, f64, String)>) {
        for (pos, item) in f.items() {
            match item {
                FrameItem::Text(t) => {
                    let (from, to) = (pos.transform(at), (*pos + Point::with_x(t.width())).transform(at));
                    if !t.text.replace("\u{200b}", "").trim().is_empty() {
                        out.push((from.x.to_pt(), to.x.to_pt(), from.y.to_pt(), t.size.to_pt(), t.text.to_string()));
                    }
                }
                FrameItem::Group(g) => places(&g.frame, at.pre_concat(Transform::translate(pos.x, pos.y)).pre_concat(g.transform), out),
                _ => {}
            }
        }
    }

    /// Texts that are printed over each other.
    fn over_each_other(inv: &Invoice, model: Model) -> Vec<String> {
        let (doc, _) = lay_out(inv, model).unwrap();
        let mut found = Vec::new();
        for p in doc.pages() {
            let mut all = Vec::new();
            places(&p.frame, Transform::identity(), &mut all);
            for (i, a) in all.iter().enumerate() {
                for b in &all[i + 1..] {
                    // letters stand on the base line and are about 0.7 of their size high
                    let high = a.2 - a.3 * 0.7 < b.2 - 0.5 && b.2 - b.3 * 0.7 < a.2 - 0.5;
                    if high && a.0 < b.1 - 0.5 && b.0 < a.1 - 0.5 {
                        found.push(format!("{}: {:?} and {:?}", model.id(), a.4, b.4));
                    }
                }
            }
        }
        found
    }

    /// Words without a space, of wide letters, in every field: the longest that stays whole, and
    /// one of as many letters as may stay whole if they are narrow.
    #[test]
    fn wide_words_run_over_nothing() {
        let mut wrong = Vec::new();
        for letter in ["W", "M", "m", "@", "A", "8", "\u{d28}", "\u{d13}", "\u{915}"] {
            for (logo, whole) in [(true, true), (true, false), (false, true)] {
                let w = |most: Most| {
                    let n = if whole { most.0.min((most.1 / width(letter.chars().next().unwrap())) as usize) } else { most.0 };
                    let word = letter.repeat(n);
                    assert!(!whole || breakable(&word, most) == word);
                    word
                };
                let inv = Invoice {
                    kind: DocKind::TaxInvoice,
                    shop: Shop { name: w(IN_NAME), address: w(IN_LINE), phone: w(IN_LINE), email: w(IN_LINE), gstin: "32ABCDE1234F1Z5".into(), state: "Kerala".into(), upi: w(IN_COLUMN), bank_name: w(IN_COLUMN), account_no: "123456789012345678".into(), ifsc: "ABCD0123456".into(), logo: logo.then(|| include_bytes!("../tests/pixel.png").to_vec()), signature: None },
                    buyer: Buyer { name: w(IN_NAME), address: w(IN_LINE), ship_address: w(IN_LINE), gstin: "32ABCDE1234F1Z5".into(), state: "Kerala".into(), phone: w(IN_LINE) },
                    number: w(IN_COLUMN), date: "24 Dec 2026".into(), due: "24 Dec 2026".into(), place_of_supply: w(IN_COLUMN), eway: w(IN_COLUMN), vehicle: w(IN_COLUMN),
                    lines: vec![Line { name: w(IN_COLUMN), note: w(IN_COLUMN), hsn: w(IN_CODE), unit: w(IN_CODE), qty: Qty::from(1_500_000), rate: 100_000_000, taxable: 15_000, tax_pct: 5_000_000, total: 15_750, ..Default::default() }],
                    sign_label: w(IN_COLUMN), terms: vec![w(IN_COLUMN)], footer: w(IN_LINE), custom: vec![(w(IN_COLUMN), w(IN_COLUMN))],
                    reverse_charge: false, rows: None, union_territory: false, upi_uri: "upi://pay?pa=shop@bank".into(), accent: "#1e3a5f".into(),
                    rates: vec![Rate { pct: 5_000_000, taxable: 15_000, tax: By::CentralState { central: 375, state: 375 }, total: 750 }],
                    totals: Totals { taxable: 15_000, tax: By::CentralState { central: 375, state: 375 }, total_tax: 750, round_off: 0, payable: 15_750, paid: 5_000, balance: 10_750, previous: 20_000 },
                    parts: Parts { note: true, party_balance: true, ..Default::default() },
                };
                for model in Model::ALL {
                    wrong.extend(over_each_other(&inv, model));
                    wrong.extend(pdf(&inv, model).unwrap().problems);
                }
            }
        }
        assert!(wrong.is_empty(), "{} places:\n{}", wrong.len(), wrong.join("\n"));
    }
}
