//! The printed receipt: what goes on it, and where.
//!
//! The model ([`Receipt`]) is filled ONLY from what the till stored when the bill (or
//! the return) was saved: the stored line amounts, the stored gross / discount / GST /
//! total, the stored payments and change. Nothing here works a bill figure out again.
//!
//! The layout is the shop's one receipt design (the web's `src/components/invoice/POSReceipt.jsx`), block by
//! block, with the shop's own switches, title, labels and footer (`Shop`):
//!
//!   SHOP NAME / address / Ph: / GSTIN:
//!   title
//!   #number                      date
//!   Bill To: / GSTIN: / Pay:
//!   ITEM               QT  RATE   AMT
//!   name and GST rate, then quantity / rate / amount per line
//!   Items / Qty, Subtotal, Discount, CGST, SGST
//!   TOTAL
//!   Bill amount, Paid on this bill, Still due on this bill, the customer's account
//!   *** PAID *** or *** PAYMENT DUE *** or *** VOIDED ***
//!   Counter, Cashier, how it was paid, the change      <- the till's own block
//!   footer / UPI / Balance Due / terms
//!
//! As on the web there are two of it. The slip right after the sale has "Pay:" and "Items / Qty", and leaves
//! out the customer's account and the shop's terms; a reprint (`Receipt::again`) is the other way round.
//! What a reprint says is due is what can still be due: the bill may have been paid at the office since, and
//! only the customer's balance, when the till has it fresh, tells ([`Due`]).
//! `title` says what each is called. The web's logo, barcode and pay QR are pictures: this has none.
//!
//! Words come from the screens' translations (`ui/receipt.slint`, `@tr`); [`Words`]
//! holds them, with the English source text as the default.

use crate::bill::{format_qty, TaxMode};
use crate::clock::Stamp;
use crate::money::Currency;
use crate::method::Method;
use std::collections::BTreeMap;

/// The parts of the slip that a shop can switch off, as the web names them (`bill_settings`). Not here:
/// `show_barcode` (a picture) and `show_customer_phone` (the till keeps its last 4 digits only).
pub const SWITCHES: [&str; 15] = [
    "show_business_name",
    "show_address",
    "show_phone",
    "show_gstin",
    "show_bill_no",
    "show_date",
    "show_customer_name",
    "show_customer_gstin",
    "show_tax_breakdown",
    "show_discount",
    "show_party_balance",
    "show_payment_status",
    "show_footer",
    "show_upi",
    "show_terms",
];

/// The shop's details and what it chose for its slip. A shop that chose nothing prints everything.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Shop {
    pub name: String,
    pub address: String,
    pub phone: String,
    pub upi_id: String,
    pub gstin: String,
    /// The GST registration as the web keeps it: REGULAR, COMPOSITION, UNREGISTERED, or empty.
    pub gst_type: String,
    pub terms: String,
    /// The shop's own title for a bill; empty: it never set one.
    pub title: String,
    /// The shop's own footer; empty: the words of the design.
    pub footer: String,
    /// The footer typed for the slip after a sale, before the design had its own.
    pub old_footer: String,
    /// Those of [`SWITCHES`] that are off.
    pub off: Vec<String>,
    /// The shop's own words for billTo, phone, gstin, subtotal, total and upi.
    pub labels: BTreeMap<String, String>,
}

impl Shop {
    fn shows(&self, switch: &str) -> bool {
        debug_assert!(SWITCHES.contains(&switch), "{switch}");
        !self.off.iter().any(|o| o == switch)
    }
    fn label<'a>(&'a self, key: &str, word: &'a str) -> &'a str {
        self.labels.get(key).map_or(word, String::as_str)
    }
}

/// A named customer.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SlipCustomer {
    pub name: String,
    pub gstin: String,
    /// All that they owe the shop (below zero: an advance). None: the till cannot say.
    pub owes: Option<i64>,
}

/// Thermal paper width.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Paper {
    #[default]
    Mm80,
    Mm58,
}

impl Paper {
    /// Characters per line in the printer's Font A (12 × 24 dots).
    pub fn cols(self) -> usize {
        match self {
            Paper::Mm80 => 48,
            Paper::Mm58 => 32,
        }
    }
    /// Printable dots per line at 203 dpi.
    pub fn dots(self) -> usize {
        match self {
            Paper::Mm80 => 576,
            Paper::Mm58 => 384,
        }
    }
    pub fn code(self) -> &'static str {
        match self {
            Paper::Mm80 => "80",
            Paper::Mm58 => "58",
        }
    }
    pub fn parse(s: &str) -> Paper {
        if s.trim() == "58" {
            Paper::Mm58
        } else {
            Paper::Mm80
        }
    }
}

/// One printed line of the bill, as stored.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DocLine {
    pub name: String,
    /// Thousandths.
    pub qty: i64,
    /// Price per unit as sold (stored on the line).
    pub rate: i64,
    /// The stored line amount (a return: the stored refund for this line).
    pub amount: i64,
    /// GST rate in basis points.
    pub tax_bp: u32,
    /// "g" or "ml" for goods sold by the kilo or the litre, else empty.
    pub small: &'static str,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DocKind {
    Sale,
    /// A return against `bill_number`, refunded by `method`.
    Return { bill_number: String, method: Method },
}

/// Everything a receipt prints, from the saved document.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Receipt {
    pub kind: DocKind,
    pub number: String,
    pub at: Stamp,
    /// "Counter 1".
    pub counter: String,
    pub cashier: String,
    /// None: walk-in.
    pub customer: Option<SlipCustomer>,
    pub mode: TaxMode,
    pub lines: Vec<DocLine>,
    /// The stored figures (a return: gross = total = the stored refund, no GST stored).
    pub gross: i64,
    pub discount: i64,
    pub tax: i64,
    pub total: i64,
    /// Stored payments (a return: empty).
    pub payments: Vec<(Method, i64)>,
    pub change: i64,
    pub voided: bool,
    /// Not the slip handed over with the goods: printed again later, or looked at.
    pub again: bool,
    pub shop: Shop,
}

impl Receipt {
    /// Paid at the counter: every stored payment except Credit (on the customer's account).
    pub fn paid(&self) -> i64 {
        self.payments.iter().filter(|p| p.0 != Method::Credit).map(|p| p.1).sum()
    }
    /// The web's `slipFullyPaid`: paid now covers the bill.
    pub fn fully_paid(&self) -> bool {
        self.paid() >= self.total
    }
    /// Cash was taken on this bill (the drawer opens for it).
    pub fn took_cash(&self) -> bool {
        matches!(self.kind, DocKind::Sale) && self.payments.iter().any(|p| p.0 == Method::Cash && p.1 > 0)
    }
}

/// The receipt's words. Templates hold "{}" where the data goes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Words {
    pub cash_bill: String,
    pub credit_bill: String,
    pub return_slip: String,
    pub bill_no: String,
    pub return_no: String,
    pub against: String,
    /// A label of the design; the shop can have its own.
    pub bill_to: String,
    pub ph: String,
    pub gstin: String,
    pub pay: String,
    pub refund_by: String,
    pub cashier: String,
    pub item: String,
    pub qty: String,
    pub rate: String,
    pub amt: String,
    pub items_qty: String,
    pub subtotal: String,
    pub discount: String,
    /// "Incl. {}": tax that is in the prices, shown and not added.
    pub tax_incl: String,
    pub round_off: String,
    pub total: String,
    pub refund_total: String,
    pub bill_amount: String,
    pub paid_on_bill: String,
    pub still_due: String,
    /// A reprint that cannot say what is still due: these two are of the day of the sale, and stay true.
    pub paid_then: String,
    pub due_then: String,
    pub older_due: String,
    pub owe_now: String,
    pub advance: String,
    pub advance_note: String,
    pub status_paid: String,
    pub status_due: String,
    /// "Paid: {}", "{}" = each way and its amount.
    pub paid: String,
    pub cash_received: String,
    pub change: String,
    pub balance_due: String,
    pub footer_cash: String,
    pub footer_credit: String,
    pub upi: String,
    pub thanks: String,
    pub voided: String,
    /// The printer test slip (settings dialog).
    pub test_title: String,
    /// "{}" = "80 mm, 48 characters"-style detail, filled with the paper width.
    pub test_paper: String,
    pub test_ok: String,
    /// The shift summary slip (close shift, Ctrl+P). Labels follow the close shift screen.
    pub shift_title: String,
    /// "Opened: {}" / "Printed: {}", "{}" = date · time.
    pub shift_opened: String,
    pub shift_printed: String,
    /// The summary is printed from the close shift screen, before F10 closes it.
    pub shift_still_open: String,
    pub paid_by: String,
    pub expected: String,
    pub opening_cash: String,
    pub cash_sales: String,
    pub cash_refunds: String,
    pub expected_drawer: String,
    pub counted: String,
    pub not_counted: String,
    pub difference: String,
    pub cash_matches: String,
    /// "{}" = the amount.
    pub short_by: String,
    pub over_by: String,
    /// "{}" = the cashier's note for the owner.
    pub note: String,
    pub bills_returns: String,
    pub sales: String,
    pub returns: String,
    pub discounts_given: String,
    pub net: String,
    pub waiting_send: String,
    pub held_left: String,
    /// CASH, UPI, CARD, CREDIT (index = Method as usize).
    pub methods: [String; 4],
    pub months: [String; 12],
    pub am: String,
    pub pm: String,
}

impl Default for Words {
    fn default() -> Self {
        Words::english()
    }
}

impl Words {
    /// The English source text (the same strings as `ui/receipt.slint`; the self-test
    /// checks they have not drifted apart).
    pub fn english() -> Words {
        let s = |x: &str| x.to_string();
        Words {
            cash_bill: s("Cash Bill"),
            credit_bill: s("Credit Bill"),
            return_slip: s("Return"),
            bill_no: s("#{}"),
            return_no: s("Return #{}"),
            against: s("Against bill #{}"),
            bill_to: s("Bill To:"),
            ph: s("Ph:"),
            gstin: s("GSTIN:"),
            pay: s("Pay: {}"),
            refund_by: s("Refund: {}"),
            cashier: s("Cashier: {}"),
            item: s("Item"),
            qty: s("Qt"),
            rate: s("Rate"),
            amt: s("Amt"),
            items_qty: s("Items / Qty"),
            subtotal: s("Subtotal"),
            discount: s("Discount"),
            tax_incl: s("Incl. {}"),
            round_off: s("Round Off"),
            total: s("TOTAL"),
            refund_total: s("REFUND"),
            bill_amount: s("Bill amount"),
            paid_on_bill: s("Paid on this bill"),
            still_due: s("Still due on this bill"),
            paid_then: s("Paid at the counter"),
            due_then: s("Due at the time of sale"),
            older_due: s("Older bills still due"),
            owe_now: s("YOU OWE NOW"),
            advance: s("ADVANCE WITH US"),
            advance_note: s("(we will use it on your next bill)"),
            status_paid: s("*** PAID ***"),
            status_due: s("*** PAYMENT DUE ***"),
            paid: s("Paid: {}"),
            cash_received: s("Cash received {}"),
            change: s("Change {}"),
            balance_due: s("Balance Due: {}"),
            footer_cash: s("This is a cash bill. Not a tax invoice."),
            footer_credit: s("Not a tax invoice."),
            upi: s("UPI:"),
            thanks: s("Thank You for Your Business!"),
            voided: s("*** VOIDED ***"),
            test_title: s("Printer test"),
            test_paper: s("Paper: {} mm"),
            test_ok: s("If this is clear, the printer is ready."),
            shift_title: s("Shift summary"),
            shift_opened: s("Opened: {}"),
            shift_printed: s("Printed: {}"),
            shift_still_open: s("Printed before the shift was closed."),
            paid_by: s("Paid by"),
            expected: s("Expected"),
            opening_cash: s("Opening cash"),
            cash_sales: s("Cash sales"),
            cash_refunds: s("Cash refunds"),
            expected_drawer: s("Expected in drawer"),
            counted: s("Counted"),
            not_counted: s("Not typed yet"),
            difference: s("Difference"),
            cash_matches: s("Counted cash matches."),
            short_by: s("Short by {}"),
            over_by: s("Over by {}"),
            note: s("Note: {}"),
            bills_returns: s("Bills / Returns"),
            sales: s("Sales"),
            returns: s("Returns"),
            discounts_given: s("Discounts given"),
            net: s("NET"),
            waiting_send: s("Bills waiting to send"),
            held_left: s("Held bills left"),
            methods: [s("CASH"), s("UPI"), s("CARD"), s("CREDIT")],
            months: ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].map(s),
            am: s("am"),
            pm: s("pm"),
        }
    }

    fn method(&self, m: Method) -> &str {
        &self.methods[m as usize]
    }
}

/// Fills the first "{}" of a template.
pub fn fill(template: &str, arg: &str) -> String {
    template.replacen("{}", arg, 1)
}

/// "12 Dec 2026" (the web's formatDate, en-IN).
pub fn date_text(at: &Stamp, w: &Words) -> String {
    let mon = w.months.get((at.month as usize).wrapping_sub(1)).cloned().unwrap_or_default();
    format!("{} {} {}", at.day, mon, at.year)
}

/// "9:02 am" (the web's formatTime: 12-hour, lower-case am/pm).
pub fn time_text(at: &Stamp, w: &Words) -> String {
    let h12 = match at.hour % 12 {
        0 => 12,
        h => h,
    };
    format!("{}:{:02} {}", h12, at.minute, if at.hour < 12 { &w.am } else { &w.pm })
}

/// Type size of a printed row. Text mode: Tall = double height (same columns),
/// Large = double width and height (half the columns).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Size {
    #[default]
    Normal,
    Tall,
    Large,
}

/// One row of the receipt, before it is fitted to a paper width.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Row {
    /// Centred, wrapped.
    Center { text: String, bold: bool, size: Size },
    /// Label on the left, value right-aligned (money).
    Pair { left: String, right: String, bold: bool, size: Size },
    /// The item table's heading.
    Head { item: String, qty: String, rate: String, amt: String },
    /// An item: its name (wrapped), then quantity, rate and amount right-aligned.
    Item { name: String, qty: String, rate: String, amount: String },
    /// Dashed rule across the paper.
    Rule,
    /// Blank lines.
    Feed(u8),
}

fn pair(left: impl Into<String>, right: impl Into<String>) -> Row {
    Row::Pair { left: left.into(), right: right.into(), bold: false, size: Size::Normal }
}

fn center(text: impl Into<String>, bold: bool) -> Row {
    Row::Center { text: text.into(), bold, size: Size::Normal }
}

fn bold_pair(left: impl Into<String>, right: impl Into<String>) -> Row {
    Row::Pair { left: left.into(), right: right.into(), bold: true, size: Size::Normal }
}

/// The shop's own title for its bills, for a reprint. None: the till's own words, "Cash Bill" or "Credit Bill".
/// The web prints TAX INVOICE for a shop that set none, whatever its GST registration. The till does not:
/// which words fit which registration (`shop.gst_type`) waits for the owner's tax adviser, and goes here.
fn own_title(shop: &Shop) -> Option<&str> {
    Some(shop.title.trim()).filter(|t| !t.is_empty())
}

/// What the slip is called, and the line that says what it is not.
fn title<'a>(r: &'a Receipt, w: &'a Words) -> (&'a str, Option<&'a str>) {
    match r.kind {
        DocKind::Return { .. } => (&w.return_slip, Some(&w.footer_credit)),
        DocKind::Sale => match own_title(&r.shop).filter(|_| r.again) {
            Some(own) => (own, None),
            None if r.fully_paid() => (&w.cash_bill, Some(&w.footer_cash)),
            None => (&w.credit_bill, Some(&w.footer_credit)),
        },
    }
}

/// Subtotal, discount and tax, so that they add up to the total (the web's `receiptTotals.js`; the till works
/// GST out after the discount). A row that the shop switched off is in the subtotal.
fn totals(r: &Receipt, w: &Words, cur: &Currency, tax_label: &str) -> Vec<Row> {
    let num = |m: i64| cur.format_number(m);
    let shows = |k: &str| r.shop.shows(k);
    let tax = if shows("show_tax_breakdown") && r.mode != TaxMode::None { r.tax } else { 0 };
    // GST that is in the prices is taken out of the subtotal, or with a discount shown beside it
    let beside = r.mode == TaxMode::Inclusive && r.discount > 0;
    let added = if beside { 0 } else { tax };
    let discount = if shows("show_discount") { r.discount } else { 0 };
    let all = r.gross + if r.mode == TaxMode::Exclusive { r.tax } else { 0 };
    let subtotal = all - added - (r.discount - discount);
    let mut out = vec![pair(r.shop.label("subtotal", &w.subtotal), num(subtotal))];
    if discount > 0 {
        out.push(pair(w.discount.clone(), format!("- {}", num(discount))));
    }
    if tax > 0 {
        let name = |t: &str| if beside { fill(&w.tax_incl, t) } else { t.to_string() };
        if tax_label == "GST" {
            // the odd paisa is on CGST
            out.push(pair(name("CGST"), num(tax - tax / 2)));
            out.push(pair(name("SGST"), num(tax / 2)));
        } else {
            out.push(pair(name(tax_label), num(tax)));
        }
    }
    let rest = r.total - (subtotal - discount + added);
    if rest != 0 {
        out.push(pair(w.round_off.clone(), num(rest)));
    }
    out
}

/// What a slip can say of the part that was not paid at the counter.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Due {
    /// Nothing was left to pay.
    Nothing,
    /// Not paid: the slip of the sale.
    Still,
    /// A reprint. It may have been paid at the office since: also when the customer owes as much as this or
    /// more, for that can be for other bills.
    Then,
    /// The customer owes less than this: some of it was paid since. Their balance says it.
    PaidSince,
}

fn due_of(r: &Receipt, due: i64, account: Option<i64>) -> Due {
    match account {
        _ if due <= 0 => Due::Nothing,
        _ if !r.again => Due::Still,
        Some(owes) if owes < due => Due::PaidSince,
        _ => Due::Then,
    }
}

/// The shop's terms as the design prints them: two lines, and nothing of a payment that is due when nothing is.
fn terms(raw: &str, owes_nothing: bool) -> String {
    let two = raw.split('\n').take(2).collect::<Vec<_>>().join("\n");
    if !owes_nothing {
        return two;
    }
    let due = |s: &str| {
        let words: Vec<String> = s.to_lowercase().split_whitespace().map(String::from).collect();
        words.windows(2).any(|p| p[0].ends_with("payment") && p[1].starts_with("due"))
    };
    let kept: Vec<&str> = two.split('.').map(str::trim).filter(|s| !s.is_empty() && !due(s)).collect();
    if kept.is_empty() { String::new() } else { kept.join(". ") + "." }
}

/// The receipt as rows. `tax_label` is "GST" (or "VAT").
pub fn rows(r: &Receipt, w: &Words, cur: &Currency, tax_label: &str) -> Vec<Row> {
    let mut out = Vec::new();
    let (shop, sale) = (&r.shop, r.kind == DocKind::Sale);
    let num = |m: i64| cur.format_number(m);
    let shows = |switch: &str, text: &str| shop.shows(switch) && !text.trim().is_empty();
    let labelled = |key: &str, word: &str, text: &str| format!("{} {}", shop.label(key, word), text.trim());
    // ---- shop
    if shows("show_business_name", &shop.name) {
        out.push(Row::Center { text: shop.name.trim().to_uppercase(), bold: true, size: Size::Large });
    }
    if shows("show_address", &shop.address) {
        out.extend(shop.address.lines().map(str::trim).filter(|l| !l.is_empty()).map(|l| center(l, false)));
    }
    if shows("show_phone", &shop.phone) {
        out.push(center(labelled("phone", &w.ph, &shop.phone), false));
    }
    if shows("show_gstin", &shop.gstin) {
        out.push(center(labelled("gstin", &w.gstin, &shop.gstin), false));
    }
    if !out.is_empty() {
        out.push(Row::Rule);
    }
    // ---- title and meta
    let (name, notice) = title(r, w);
    out.push(center(name.to_uppercase(), true));
    out.push(Row::Rule);
    let no = match r.kind {
        DocKind::Sale if !shop.shows("show_bill_no") => String::new(),
        DocKind::Sale => fill(&w.bill_no, &r.number),
        DocKind::Return { .. } => fill(&w.return_no, &r.number),
    };
    let when = if shop.shows("show_date") { format!("{} \u{b7} {}", date_text(&r.at, w), time_text(&r.at, w)) } else { String::new() };
    if !no.is_empty() || !when.is_empty() {
        out.push(pair(no, when));
    }
    if let DocKind::Return { bill_number, .. } = &r.kind {
        out.push(pair(fill(&w.against, bill_number), ""));
    }
    if let Some(c) = &r.customer {
        if shows("show_customer_name", &c.name) {
            out.push(pair(labelled("billTo", &w.bill_to, &c.name), ""));
        }
        if shows("show_customer_gstin", &c.gstin) {
            out.push(pair(labelled("gstin", &w.gstin, &c.gstin), ""));
        }
    }
    match &r.kind {
        DocKind::Sale => {
            let mut ways: Vec<&str> = Vec::new();
            for (m, _) in &r.payments {
                if !ways.contains(&w.method(*m)) {
                    ways.push(w.method(*m));
                }
            }
            // a free bill has no payment
            if !r.again && !ways.is_empty() {
                out.push(pair(fill(&w.pay, &ways.join(" + ")), ""));
            }
        }
        DocKind::Return { method, .. } => out.push(pair(fill(&w.refund_by, w.method(*method)), "")),
    }
    out.push(Row::Rule);
    // ---- items
    out.push(Row::Head { item: w.item.to_uppercase(), qty: w.qty.to_uppercase(), rate: w.rate.to_uppercase(), amt: w.amt.to_uppercase() });
    out.push(Row::Rule);
    for l in &r.lines {
        let mut name = l.name.clone();
        if !l.small.is_empty() && l.qty < 1_000 {
            name += &format!(" \u{b7} {} {}", l.qty, l.small); // thousandths of a kilo are grams
        }
        if sale && r.mode != TaxMode::None && l.tax_bp > 0 {
            name += &format!(" \u{b7} {tax_label} {}%", format_qty(i64::from(l.tax_bp) * 10));
        }
        out.push(Row::Item { name, qty: format_qty(l.qty), rate: num(l.rate), amount: num(l.amount) });
    }
    out.push(Row::Rule);
    if !r.again || !sale {
        out.push(pair(w.items_qty.clone(), format!("{} / {}", r.lines.len(), format_qty(r.lines.iter().map(|l| l.qty).sum()))));
    }
    // ---- money
    let due = r.total - r.paid();
    let account = r.customer.as_ref().and_then(|c| c.owes).filter(|_| r.again);
    let left = due_of(r, due, account);
    if sale {
        out.extend(totals(r, w, cur, tax_label));
    }
    out.push(Row::Rule);
    let word = if sale { shop.label("total", &w.total) } else { &w.refund_total };
    out.push(Row::Pair { left: word.to_string(), right: cur.format(r.total), bold: true, size: Size::Tall });
    out.push(Row::Rule);
    if sale && !r.voided {
        out.push(pair(w.bill_amount.clone(), num(r.total)));
        let paid = if matches!(left, Due::Then | Due::PaidSince) { &w.paid_then } else { &w.paid_on_bill };
        out.push(pair(paid.clone(), num(r.paid())));
        match left {
            Due::Still => out.push(bold_pair(w.still_due.clone(), num(due))),
            Due::Then => out.push(pair(w.due_then.clone(), num(due))),
            Due::Nothing | Due::PaidSince => {}
        }
        if let Some(owes) = account.filter(|_| shop.shows("show_party_balance")) {
            // of an open bill the till does not know how much of it that is
            if owes > 0 && left == Due::Nothing {
                out.push(pair(w.older_due.clone(), num(owes)));
            }
            out.push(bold_pair(if owes < 0 { w.advance.clone() } else { w.owe_now.clone() }, num(owes.abs())));
            if owes < 0 {
                out.push(center(w.advance_note.clone(), false));
            }
        }
        out.push(Row::Rule);
    }
    // a voided bill says so whatever the shop switched off
    let status = match left {
        _ if r.voided => Some(&w.voided),
        _ if !shop.shows("show_payment_status") => None,
        Due::Nothing => Some(&w.status_paid),
        Due::Still => Some(&w.status_due),
        Due::Then | Due::PaidSince => None,
    };
    if let Some(status) = status.filter(|_| sale) {
        out.push(center(status.clone(), true));
        out.push(Row::Rule);
    }
    // ---- the till's own
    out.push(pair(r.counter.clone(), fill(&w.cashier, &r.cashier)));
    let paid: Vec<String> = r.payments.iter().filter(|p| p.0 != Method::Credit).map(|(m, a)| format!("{} {}", w.method(*m), num(*a))).collect();
    if paid.len() > 1 || (r.again && !paid.is_empty()) {
        out.push(pair(fill(&w.paid, &paid.join(" + ")), ""));
    }
    if r.change > 0 {
        let cash: i64 = r.payments.iter().filter(|p| p.0 == Method::Cash).map(|p| p.1).sum();
        out.push(pair(fill(&w.cash_received, &num(cash + r.change)), fill(&w.change, &num(r.change))));
    }
    // ---- footer
    let mut foot = Vec::new();
    if shop.shows("show_footer") {
        let own = [&shop.footer, if r.again { &shop.footer } else { &shop.old_footer }].into_iter().map(|f| f.trim()).find(|f| !f.is_empty());
        foot.push(center(own.unwrap_or(&w.thanks), true));
    }
    foot.extend(notice.map(|n| center(n, false)));
    if sale && shows("show_upi", &shop.upi_id) {
        foot.push(center(labelled("upi", &w.upi, &shop.upi_id), false));
        if left == Due::Still && !r.voided {
            foot.push(center(fill(&w.balance_due, &cur.format(due)), false));
        }
    }
    if sale && r.again && shows("show_terms", &shop.terms) {
        let owes_nothing = account.unwrap_or(due) <= 0;
        foot.extend(terms(&shop.terms, owes_nothing).lines().map(str::trim).filter(|l| !l.is_empty()).map(|l| center(l, false)));
    }
    if !foot.is_empty() {
        out.push(Row::Rule);
        out.append(&mut foot);
    }
    out
}

/// The printer test slip: shop name, paper width, a full-width rule, money on the
/// right edge and the Indian scripts the till prints (raster mode).
pub fn test_rows(shop: &Shop, w: &Words, cur: &Currency, paper: Paper) -> Vec<Row> {
    vec![
        Row::Center { text: shop.name.trim().to_uppercase(), bold: true, size: Size::Large },
        Row::Rule,
        Row::Center { text: w.test_title.to_uppercase(), bold: true, size: Size::Normal },
        Row::Center { text: fill(&w.test_paper, paper.code()), bold: false, size: Size::Normal },
        Row::Rule,
        Row::Head { item: w.item.to_uppercase(), qty: w.qty.to_uppercase(), rate: w.rate.to_uppercase(), amt: w.amt.to_uppercase() },
        Row::Item { name: "മലയാളം · हिन्दी · English".into(), qty: "1".into(), rate: cur.format_number(1_00), amount: cur.format_number(1_00) },
        Row::Rule,
        Row::Pair { left: w.total.clone(), right: cur.format(1_00), bold: true, size: Size::Tall },
        Row::Rule,
        Row::Center { text: w.test_ok.clone(), bold: false, size: Size::Normal },
    ]
}

/// The open shift's figures, as the close shift screen shows them. The till works them
/// out once (`Till::shift_summary`) for both the screen and the printed slip, so the
/// two cannot disagree. Amounts in paise; voided bills are left out.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShiftSummary {
    pub shop: Shop,
    pub counter: String,
    pub cashier: String,
    pub opened_at: Stamp,
    pub printed_at: Stamp,
    pub bills: usize,
    pub returns: usize,
    /// Expected per method, refunds taken off: [cash in drawer, upi, card, credit].
    pub expected: [i64; 4],
    pub opening_cash: i64,
    pub cash_sales: i64,
    pub cash_refunds: i64,
    /// What the cashier typed, if anything yet.
    pub counted: Option<i64>,
    pub note: String,
    pub sales: i64,
    /// All refunds, every method.
    pub refunds: i64,
    pub discounts: i64,
    pub waiting: usize,
    pub held: usize,
}

impl ShiftSummary {
    pub fn net(&self) -> i64 {
        self.sales - self.refunds
    }
    /// Counted minus expected cash (None until the cashier types a count).
    pub fn difference(&self) -> Option<i64> {
        self.counted.map(|c| c - self.expected[0])
    }
}

/// The shift summary slip (close shift, Ctrl+P): the close shift screen's figures in
/// its order. Prints only what the till already shows; works nothing out but the
/// difference the screen shows too.
pub fn shift_rows(s: &ShiftSummary, w: &Words, cur: &Currency) -> Vec<Row> {
    let money = |m: i64| cur.format(m);
    let when = |at: &Stamp| format!("{} \u{b7} {}", date_text(at, w), time_text(at, w));
    let mut out = Vec::new();
    if !s.shop.name.trim().is_empty() {
        out.push(Row::Center { text: s.shop.name.trim().to_uppercase(), bold: true, size: Size::Large });
    }
    out.push(Row::Rule);
    out.push(Row::Center { text: w.shift_title.to_uppercase(), bold: true, size: Size::Normal });
    out.push(pair(s.counter.clone(), fill(&w.cashier, &s.cashier)));
    out.push(pair(fill(&w.shift_opened, &when(&s.opened_at)), ""));
    out.push(pair(fill(&w.shift_printed, &when(&s.printed_at)), ""));
    out.push(Row::Center { text: w.shift_still_open.clone(), bold: false, size: Size::Normal });
    out.push(Row::Rule);
    // ---- paid by: expected per method
    out.push(Row::Pair { left: w.paid_by.to_uppercase(), right: w.expected.to_uppercase(), bold: true, size: Size::Normal });
    for (i, m) in [Method::Cash, Method::Upi, Method::Card, Method::Credit].into_iter().enumerate() {
        out.push(pair(w.method(m).to_string(), money(s.expected[i])));
    }
    out.push(Row::Rule);
    // ---- cash in the drawer
    out.push(pair(w.opening_cash.clone(), money(s.opening_cash)));
    out.push(pair(w.cash_sales.clone(), money(s.cash_sales)));
    if s.cash_refunds != 0 {
        out.push(pair(w.cash_refunds.clone(), money(-s.cash_refunds)));
    }
    out.push(Row::Pair { left: w.expected_drawer.clone(), right: money(s.expected[0]), bold: true, size: Size::Normal });
    match (s.counted, s.difference()) {
        (Some(c), Some(d)) => {
            out.push(pair(w.counted.clone(), money(c)));
            let signed = if d > 0 { format!("+{}", money(d)) } else { money(d) };
            out.push(Row::Pair { left: w.difference.clone(), right: signed, bold: true, size: Size::Normal });
            let verdict = match d {
                0 => w.cash_matches.clone(),
                d if d < 0 => fill(&w.short_by, &money(-d)),
                d => fill(&w.over_by, &money(d)),
            };
            out.push(Row::Center { text: verdict, bold: d != 0, size: Size::Normal });
        }
        _ => out.push(pair(w.counted.clone(), w.not_counted.clone())),
    }
    if !s.note.trim().is_empty() {
        out.push(Row::Center { text: fill(&w.note, s.note.trim()), bold: false, size: Size::Normal });
    }
    out.push(Row::Rule);
    // ---- shift total
    out.push(pair(w.bills_returns.clone(), format!("{} / {}", s.bills, s.returns)));
    out.push(pair(w.sales.clone(), money(s.sales)));
    if s.refunds != 0 {
        out.push(pair(w.returns.clone(), money(-s.refunds)));
    }
    if s.discounts != 0 {
        out.push(pair(w.discounts_given.clone(), money(s.discounts)));
    }
    out.push(Row::Rule);
    out.push(Row::Pair { left: w.net.clone(), right: money(s.net()), bold: true, size: Size::Tall });
    out.push(Row::Rule);
    out.push(pair(w.waiting_send.clone(), s.waiting.to_string()));
    out.push(pair(w.held_left.clone(), s.held.to_string()));
    out.push(Row::Feed(1));
    out
}

// ---------------------------------------------------------------------------- text mode

/// Widths of the item table's number columns (characters), for a paper width.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cols {
    pub qty: usize,
    pub rate: usize,
    pub amt: usize,
}

/// The web's columns (Qty w-8, Rate w-14, Amt w-16 of a 302 px slip), in characters.
pub fn cols_for(cols: usize) -> Cols {
    if cols >= 48 {
        Cols { qty: 7, rate: 11, amt: 12 }
    } else {
        Cols { qty: 5, rate: 9, amt: 10 }
    }
}

/// One line as the printer's own font prints it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TLine {
    pub text: String,
    pub bold: bool,
    pub size: Size,
}

fn width(s: &str) -> usize {
    s.chars().count()
}

/// Word wrap to `w` characters; a word longer than a line is cut.
pub fn wrap(s: &str, w: usize) -> Vec<String> {
    let w = w.max(1);
    let mut out = Vec::new();
    let mut cur = String::new();
    for word in s.split_whitespace() {
        let mut word: String = word.to_string();
        loop {
            let sep = usize::from(!cur.is_empty());
            if width(&cur) + sep + width(&word) <= w {
                if sep == 1 {
                    cur.push(' ');
                }
                cur.push_str(&word);
                break;
            }
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
                continue;
            }
            // a single word wider than the line: cut it
            let head: String = word.chars().take(w).collect();
            let rest: String = word.chars().skip(w).collect();
            out.push(head);
            word = rest;
            if word.is_empty() {
                break;
            }
        }
    }
    if !cur.is_empty() || out.is_empty() {
        out.push(cur);
    }
    out
}

fn right(s: &str, w: usize) -> String {
    format!("{}{s}", " ".repeat(w.saturating_sub(width(s))))
}

fn centred(s: &str, w: usize) -> String {
    format!("{}{s}", " ".repeat(w.saturating_sub(width(s)) / 2))
}

/// Left text and right text on one line when they fit, else the left wrapped and the
/// right on its own line, right-aligned. Never wider than `w`.
fn pair_lines(left: &str, right_s: &str, w: usize) -> Vec<String> {
    if right_s.is_empty() {
        return wrap(left, w);
    }
    if width(left) + 1 + width(right_s) <= w {
        return vec![format!("{left}{}{right_s}", " ".repeat(w - width(left) - width(right_s)))];
    }
    let mut v = if left.trim().is_empty() { vec![] } else { wrap(left, w) };
    for r in wrap(right_s, w) {
        v.push(right(&r, w));
    }
    v
}

/// The rows fitted to `cols` characters (the printer's Font A). No line is wider than
/// the paper; money is right-aligned to the last column.
pub fn text_lines(rows: &[Row], cols: usize) -> Vec<TLine> {
    let c = cols_for(cols);
    let mut out = Vec::new();
    let mut push = |text: String, bold: bool, size: Size| out.push(TLine { text, bold, size });
    for row in rows {
        match row {
            Row::Center { text, bold, size } => {
                let w = if *size == Size::Large { cols / 2 } else { cols };
                for l in wrap(text, w) {
                    push(centred(&l, w), *bold, *size);
                }
            }
            Row::Pair { left, right: r, bold, size } => {
                let w = if *size == Size::Large { cols / 2 } else { cols };
                for l in pair_lines(left, r, w) {
                    push(l, *bold, *size);
                }
            }
            Row::Head { item, qty, rate, amt } => {
                let rest = cols - c.qty - c.rate - c.amt;
                let item: String = item.chars().take(rest.saturating_sub(1)).collect();
                push(format!("{item}{}{}{}{}", " ".repeat(rest - width(&item)), right(qty, c.qty), right(rate, c.rate), right(amt, c.amt)), true, Size::Normal);
            }
            Row::Item { name, qty, rate, amount } => {
                for l in wrap(name, cols) {
                    push(l, false, Size::Normal);
                }
                // each figure in its column with a space before it; a figure too wide
                // for its column (a very large amount) falls back to "qty x rate  amount"
                if width(qty) <= c.qty && width(rate) < c.rate && width(amount) < c.amt {
                    let rest = cols - c.qty - c.rate - c.amt;
                    push(format!("{}{}{}{}", " ".repeat(rest), right(qty, c.qty), right(rate, c.rate), right(amount, c.amt)), false, Size::Normal);
                } else {
                    for l in pair_lines(&format!("{qty} x {rate}"), amount, cols) {
                        push(l, false, Size::Normal);
                    }
                }
            }
            Row::Rule => push("-".repeat(cols), false, Size::Normal),
            Row::Feed(n) => {
                for _ in 0..*n {
                    push(String::new(), false, Size::Normal);
                }
            }
        }
    }
    out
}

/// What the printer's built-in font can print: ASCII. ₹ becomes "Rs.", the minus sign
/// and the middle dot "-"; anything else outside ASCII (an Indian-script name) becomes
/// one "?" per run. Text mode is for shops whose names are all in English.
pub fn ascii(s: &str) -> String {
    let mut o = String::with_capacity(s.len());
    let mut unknown = false;
    for ch in s.chars() {
        let rep: Option<&str> = match ch {
            ' '..='~' => {
                o.push(ch);
                unknown = false;
                continue;
            }
            '₹' => Some("Rs."),
            '\u{2212}' | '\u{b7}' | '\u{2013}' | '\u{2014}' => Some("-"),
            '\u{2018}' | '\u{2019}' => Some("'"),
            '\u{201c}' | '\u{201d}' => Some("\""),
            '\u{a0}' => Some(" "),
            _ => None,
        };
        match rep {
            Some(r) => {
                o.push_str(r);
                unknown = false;
            }
            None => {
                if !unknown {
                    o.push('?');
                }
                unknown = true;
            }
        }
    }
    o
}

/// The rows with every text made printable by the built-in font ([`ascii`]).
pub fn ascii_rows(rows: &[Row]) -> Vec<Row> {
    rows.iter()
        .map(|r| match r {
            Row::Center { text, bold, size } => Row::Center { text: ascii(text), bold: *bold, size: *size },
            Row::Pair { left, right, bold, size } => Row::Pair { left: ascii(left), right: ascii(right), bold: *bold, size: *size },
            Row::Head { item, qty, rate, amt } => Row::Head { item: ascii(item), qty: ascii(qty), rate: ascii(rate), amt: ascii(amt) },
            Row::Item { name, qty, rate, amount } => Row::Item { name: ascii(name), qty: ascii(qty), rate: ascii(rate), amount: ascii(amount) },
            other => other.clone(),
        })
        .collect()
}

// ---------------------------------------------------------------------------- sample

/// Sample shop for previews and tests (made up).
pub fn sample_shop() -> Shop {
    Shop {
        name: "Demo Kirana Store".into(),
        address: "12/345 Market Road, Kozhikode 673001".into(),
        phone: "98470 12345".into(),
        upi_id: "demokirana@okaxis".into(),
        ..Shop::default()
    }
}

/// Test-only samples, also used by the till's own tests (feature `test-support`, which
/// the till turns on only through its dev-dependencies).
#[cfg(any(test, feature = "test-support"))]
#[doc(hidden)]
pub mod tests_support {
    use super::*;

    pub fn sample() -> Receipt {
        sample_of(DocKind::Sale, TaxMode::Inclusive)
    }

    pub fn line(name: &str, qty: i64, rate: i64, amount: i64) -> DocLine {
        DocLine { name: name.into(), qty, rate, amount, tax_bp: 500, small: "" }
    }

    pub fn sample_of(kind: DocKind, mode: TaxMode) -> Receipt {
        Receipt {
            kind,
            number: "C1/26-27/14".into(),
            at: Stamp::civil(2026, 12, 12, 16, 5, 330),
            counter: "Counter 1".into(),
            cashier: "Anil".into(),
            customer: None,
            mode,
            lines: vec![line("Wheat atta 5 kg", 1000, 28_500, 28_500), line("വെളിച്ചെണ്ണ 1L", 2000, 21_000, 42_000), line("Tomato loose (kg)", 500, 4_525, 2_263)],
            gross: 72_763,
            discount: 763,
            tax: 3_429,
            total: 72_000,
            payments: vec![(Method::Cash, 72_000)],
            change: 3_000,
            voided: false,
            again: false,
            shop: sample_shop(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::money::INR;

    use super::tests_support::{line, sample_of as sample};

    fn lines_of(r: &Receipt, cols: usize) -> Vec<TLine> {
        text_lines(&ascii_rows(&rows(r, &Words::english(), &INR, "GST")), cols)
    }

    #[test]
    fn no_line_is_wider_than_the_paper() {
        // long names in three scripts, huge amounts, every mode and both widths
        let mut seed = 11u64;
        let names = ["Sunflower oil premium refined double filtered 5 L jar", "വെളിച്ചെണ്ണ ശുദ്ധമായ നാടൻ 1 ലിറ്റർ", "बासमती चावल प्रीमियम पुराना 25 kg", "X", "Supercalifragilisticexpialidocious-extra-long-word-without-spaces"];
        for case in 0..400 {
            let mut r = sample(if case % 4 == 3 { DocKind::Return { bill_number: "C1/26-27/123456".into(), method: Method::Upi } } else { DocKind::Sale }, [TaxMode::Inclusive, TaxMode::Exclusive, TaxMode::None][case % 3]);
            r.lines.clear();
            for i in 0..(case % 7 + 1) {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let big = (seed >> 20) % 10_000_000_000_000;
                r.lines.push(line(names[(seed as usize >> 7) % names.len()], ((seed >> 40) % 100_000 + 1) as i64, (big % 99_999_999) as i64, big as i64 * (i as i64 + 1)));
            }
            r.total = (seed >> 3) as i64 % 10_000_000_000_000;
            r.gross = r.total * 2;
            r.discount = r.total / 3;
            r.payments = vec![(Method::Upi, r.total / 2), (Method::Cash, r.total - r.total / 2)];
            r.customer = Some(SlipCustomer { name: "Radha Stores and General Merchants Kozhikode".into(), gstin: "32ABCDE1234F1Z5".into(), owes: Some(r.total * 3) });
            r.again = case % 2 == 0;
            for cols in [32, 48] {
                for t in lines_of(&r, cols) {
                    let w = if t.size == Size::Large { cols / 2 } else { cols };
                    assert!(t.text.chars().count() <= w, "{cols} cols: {:?} is {} wide", t.text, t.text.chars().count());
                }
                // and the raster input: every raw row survives (no row lost)
                assert!(rows(&r, &Words::english(), &INR, "GST").len() > r.lines.len());
            }
        }
    }

    #[test]
    fn money_is_right_aligned_and_is_the_saved_figure() {
        for cols in [32, 48] {
            let r = sample(DocKind::Sale, TaxMode::Inclusive);
            let lines = lines_of(&r, cols);
            let find = |label: &str| lines.iter().find(|l| l.text.starts_with(label)).unwrap_or_else(|| panic!("{label} in {lines:?}")).text.clone();
            // TOTAL is the stored total, to the paisa, ending at the last column
            let total = find("TOTAL");
            assert!(total.ends_with("Rs.720.00") && total.chars().count() == cols, "{total:?}");
            assert!(find("Subtotal").ends_with(" 727.63"));
            assert!(find("Discount").ends_with("- 7.63"));
            // the odd paisa is on CGST
            assert!(find("Incl. CGST").ends_with(" 17.15") && find("Incl. SGST").ends_with(" 17.14"));
            assert!(find("Cash received 750.00").chars().count() <= cols);
            assert!(lines.iter().any(|l| l.text.ends_with("Change 30.00")), "{lines:?}");
            // the stored line amount (2,263 paise for 0.5 kg), not qty x rate again
            assert!(lines.iter().any(|l| l.text.ends_with("0.5     45.25     22.63") || l.text.ends_with("0.5    45.25     22.63") || (l.text.contains("0.5") && l.text.ends_with("22.63"))), "{lines:?}");
            for l in &lines {
                assert!(l.text.chars().count() <= cols);
            }
        }
    }

    #[test]
    fn every_tax_mode_prints_the_web_rows() {
        let r = sample(DocKind::Sale, TaxMode::Exclusive);
        let t: Vec<String> = lines_of(&r, 48).into_iter().map(|l| l.text).collect();
        assert!(t.iter().any(|l| l.starts_with("CGST") && l.ends_with(" 17.15")), "{t:?}");
        // these figures are not those of a bill with GST on top: what is over gets a name, never hidden
        assert!(t.iter().any(|l| l.starts_with("Round Off")), "{t:?}");
        let r = sample(DocKind::Sale, TaxMode::None);
        let t: Vec<String> = lines_of(&r, 48).into_iter().map(|l| l.text).collect();
        assert!(!t.iter().any(|l| l.contains("GST")), "NONE prints no GST row: {t:?}");
        // no discount: no discount row
        let mut r = sample(DocKind::Sale, TaxMode::Inclusive);
        r.discount = 0;
        let t: Vec<String> = lines_of(&r, 48).into_iter().map(|l| l.text).collect();
        assert!(!t.iter().any(|l| l.starts_with("Discount")));
    }

    #[test]
    fn a_free_bill_prints_0_00_and_no_way_of_paying() {
        let mut r = sample(DocKind::Sale, TaxMode::Inclusive);
        (r.discount, r.total, r.tax, r.change) = (r.gross, 0, 0, 0);
        r.payments = vec![];
        for cols in [32, 48] {
            let t: Vec<String> = lines_of(&r, cols).into_iter().map(|l| l.text).collect();
            assert!(t.iter().any(|l| l.starts_with("TOTAL") && l.ends_with("Rs.0.00")), "{t:?}");
            for none in ["Pay:", "Paid:", "Still due", "Balance Due", "Cash received", "Change", "CGST"] {
                assert!(!t.iter().any(|l| l.contains(none)), "{none}: {t:?}");
            }
            assert!(t.iter().any(|l| l.trim() == "*** PAID ***"), "{t:?}");
        }
    }

    #[test]
    fn credit_bill_shows_paid_and_balance() {
        let mut r = sample(DocKind::Sale, TaxMode::Inclusive);
        r.customer = Some(SlipCustomer { name: "Ramesh K.".into(), ..Default::default() });
        r.payments = vec![(Method::Cash, 20_000), (Method::Credit, 52_000)];
        r.change = 0;
        let t: Vec<String> = lines_of(&r, 32).into_iter().map(|l| l.text).collect();
        assert!(t.iter().any(|l| l.trim() == "CREDIT BILL"));
        assert!(t.iter().any(|l| l.starts_with("Paid on this bill") && l.ends_with(" 200.00")));
        assert!(t.iter().any(|l| l.starts_with("Still due on this bill") && l.ends_with(" 520.00")));
        assert!(t.iter().any(|l| l.trim() == "Not a tax invoice."));
        assert!(t.iter().any(|l| l.contains("Pay: CASH + CREDIT")));
        assert!(t.iter().any(|l| l.trim() == "Balance Due: Rs.520.00"));
    }

    /// A bill on credit printed again. What it says is due is of the day of the sale: it may have been paid at
    /// the office since. Only the customer's balance, when the till has it fresh, can say more.
    #[test]
    fn a_reprint_says_due_only_what_can_still_be_due() {
        let due_rows = ["Still due on this bill", "Due at the time of sale", "Older bills still due", "YOU OWE NOW", "ADVANCE WITH US", "*** PAYMENT DUE ***", "Balance Due: Rs.520.00"];
        let mut r = sample(DocKind::Sale, TaxMode::Inclusive);
        (r.payments, r.change) = (vec![(Method::Cash, 20_000), (Method::Credit, 52_000)], 0);
        (r.shop.upi_id, r.shop.terms) = ("shop@upi".into(), "Payment due in 7 days. No returns.".into());
        let said = |r: &Receipt, cols: usize| -> Vec<String> { lines_of(r, cols).into_iter().map(|l| l.text.split_whitespace().collect::<Vec<_>>().join(" ")).collect() };
        for (again, owes, want, paid, terms) in [
            (false, None, vec!["Still due on this bill 520.00", "*** PAYMENT DUE ***", "Balance Due: Rs.520.00"], "Paid on this bill 200.00", false),
            (false, Some(0), vec!["Still due on this bill 520.00", "*** PAYMENT DUE ***", "Balance Due: Rs.520.00"], "Paid on this bill 200.00", false),
            (true, None, vec!["Due at the time of sale 520.00"], "Paid at the counter 200.00", true),
            // as much is owed as was left here: it can be another bill of theirs, and this one paid
            (true, Some(60_000), vec!["Due at the time of sale 520.00", "YOU OWE NOW 600.00"], "Paid at the counter 200.00", true),
            (true, Some(52_000), vec!["Due at the time of sale 520.00", "YOU OWE NOW 520.00"], "Paid at the counter 200.00", true),
            (true, Some(51_999), vec!["YOU OWE NOW 519.99"], "Paid at the counter 200.00", true),
            (true, Some(0), vec!["YOU OWE NOW 0.00"], "Paid at the counter 200.00", false),
            (true, Some(-5_000), vec!["ADVANCE WITH US 50.00"], "Paid at the counter 200.00", false),
        ] {
            r.again = again;
            r.customer = Some(SlipCustomer { name: "Ramesh K.".into(), owes, ..Default::default() });
            for cols in [32, 48] {
                let t = said(&r, cols);
                let got: Vec<&str> = t.iter().map(String::as_str).filter(|l| due_rows.iter().any(|d| l.starts_with(d))).collect();
                assert_eq!(got, want, "again {again}, owes {owes:?}");
                assert_eq!(t.iter().filter(|l| l.starts_with("Paid ")).collect::<Vec<_>>(), [paid], "again {again}, owes {owes:?}");
                assert!(!t.contains(&"*** PAID ***".into()));
                assert_eq!(t.iter().any(|l| l.contains("Payment due in 7 days")), terms, "again {again}, owes {owes:?}: {t:?}");
            }
        }
        // the shop shows no balance: it is not printed, and the bill does not say what is no longer so
        r.shop.off = vec!["show_party_balance".into()];
        r.customer.as_mut().unwrap().owes = Some(0);
        assert!(!said(&r, 48).iter().any(|l| due_rows.iter().any(|d| l.starts_with(d))));
        // paid at the counter: that stays so
        (r.shop.off, r.payments) = (vec![], vec![(Method::Cash, 72_000)]);
        for owes in [None, Some(0), Some(9_000)] {
            r.customer.as_mut().unwrap().owes = owes;
            let t = said(&r, 48);
            assert!(t.contains(&"Paid on this bill 720.00".into()) && t.contains(&"*** PAID ***".into()), "{t:?}");
            // nothing is open here, so all that is owed is of other bills
            assert_eq!(t.contains(&"Older bills still due 90.00".into()), owes == Some(9_000), "{t:?}");
        }
    }

    #[test]
    fn return_slip() {
        let mut r = sample(DocKind::Return { bill_number: "C1/26-27/3".into(), method: Method::Cash }, TaxMode::Inclusive);
        r.number = "C1/26-27/R1".into();
        r.total = 4_600;
        let t: Vec<String> = lines_of(&r, 48).into_iter().map(|l| l.text).collect();
        assert!(t.iter().any(|l| l.trim() == "RETURN"));
        assert!(t.iter().any(|l| l.starts_with("Against bill #C1/26-27/3")));
        assert!(t.iter().any(|l| l.starts_with("REFUND") && l.ends_with("Rs.46.00")));
        assert!(!t.iter().any(|l| l.starts_with("TOTAL")));
    }

    #[test]
    fn ascii_keeps_english_and_marks_indic() {
        assert_eq!(ascii("₹1,467.00"), "Rs.1,467.00");
        assert_eq!(ascii("\u{2212}₹20.00"), "-Rs.20.00");
        assert_eq!(ascii("വെളിച്ചെണ്ണ 1L"), "? 1L");
        assert_eq!(ascii("12 Dec 2026 \u{b7} 4:05 pm"), "12 Dec 2026 - 4:05 pm");
    }

    #[test]
    fn dates_like_the_web() {
        let w = Words::english();
        let at = Stamp::civil(2026, 12, 12, 0, 7, 330);
        assert_eq!(date_text(&at, &w), "12 Dec 2026");
        assert_eq!(time_text(&at, &w), "12:07 am");
        assert_eq!(time_text(&Stamp::civil(2026, 12, 12, 16, 5, 330), &w), "4:05 pm");
        assert_eq!(time_text(&Stamp::civil(2026, 12, 12, 12, 0, 330), &w), "12:00 pm");
    }

    #[test]
    fn wrap_never_exceeds() {
        assert_eq!(wrap("a bb ccc", 4), vec!["a bb", "ccc"]);
        assert_eq!(wrap("abcdefghij", 4), vec!["abcd", "efgh", "ij"]);
        assert_eq!(wrap("", 4), vec![""]);
    }

    fn shift(counted: Option<i64>, note: &str) -> ShiftSummary {
        ShiftSummary {
            shop: sample_shop(),
            counter: "Counter 1".into(),
            cashier: "Anil".into(),
            opened_at: Stamp::civil(2026, 12, 12, 9, 2, 330),
            printed_at: Stamp::civil(2026, 12, 12, 21, 14, 330),
            bills: 48,
            returns: 2,
            expected: [1_874_000, 986_000, 231_000, 148_000],
            opening_cash: 584_000,
            cash_sales: 1_350_000,
            cash_refunds: 60_000,
            counted,
            note: note.into(),
            sales: 2_715_000,
            refunds: 60_000,
            discounts: 41_000,
            waiting: 0,
            held: 1,
        }
    }

    fn shift_text(s: &ShiftSummary, cols: usize) -> Vec<String> {
        text_lines(&ascii_rows(&shift_rows(s, &Words::english(), &INR)), cols).into_iter().map(|l| l.text).collect()
    }

    #[test]
    fn shift_summary_prints_the_close_shift_figures() {
        for cols in [32, 48] {
            let t = shift_text(&shift(Some(1_869_000), "Gave 50 change twice"), cols);
            let find = |label: &str| t.iter().find(|l| l.starts_with(label)).unwrap_or_else(|| panic!("{label} in {t:?}")).clone();
            assert!(t.iter().any(|l| l.trim() == "SHIFT SUMMARY"), "{t:?}");
            assert!(find("Counter 1").ends_with("Cashier: Anil"));
            assert!(find("Opened:").contains("12 Dec 2026 - 9:02 am"));
            assert!(find("Printed:").contains("12 Dec 2026 - 9:14 pm"));
            assert!(find("CASH").ends_with("Rs.18,740.00"));
            assert!(find("UPI").ends_with("Rs.9,860.00"));
            assert!(find("CARD").ends_with("Rs.2,310.00"));
            assert!(find("CREDIT").ends_with("Rs.1,480.00"));
            assert!(find("Opening cash").ends_with("Rs.5,840.00"));
            assert!(find("Cash sales").ends_with("Rs.13,500.00"));
            assert!(find("Cash refunds").ends_with("-Rs.600.00"));
            assert!(find("Expected in drawer").ends_with("Rs.18,740.00"));
            assert!(find("Counted").ends_with("Rs.18,690.00"));
            assert!(find("Difference").ends_with("-Rs.50.00"));
            assert!(t.iter().any(|l| l.trim() == "Short by Rs.50.00"), "{t:?}");
            assert!(t.iter().any(|l| l.contains("Note: Gave 50 change twice")));
            assert!(find("Bills / Returns").ends_with("48 / 2"));
            assert!(find("Sales").ends_with("Rs.27,150.00"));
            assert!(find("Returns").ends_with("-Rs.600.00"));
            assert!(find("Discounts given").ends_with("Rs.410.00"));
            assert!(find("NET").ends_with("Rs.26,550.00"));
            assert!(find("Bills waiting to send").ends_with("0"));
            assert!(find("Held bills left").ends_with("1"));
            for l in &t {
                assert!(l.chars().count() <= cols, "{l:?}");
            }
        }
    }

    #[test]
    fn shift_summary_over_match_and_not_counted() {
        let over = shift_text(&shift(Some(1_875_000), ""), 48);
        assert!(over.iter().any(|l| l.starts_with("Difference") && l.ends_with("+Rs.10.00")), "{over:?}");
        assert!(over.iter().any(|l| l.trim() == "Over by Rs.10.00"));
        assert!(!over.iter().any(|l| l.contains("Note:")), "an empty note prints nothing");
        let same = shift_text(&shift(Some(1_874_000), ""), 48);
        assert!(same.iter().any(|l| l.trim() == "Counted cash matches."));
        let none = shift_text(&shift(None, ""), 48);
        assert!(none.iter().any(|l| l.starts_with("Counted") && l.ends_with("Not typed yet")), "{none:?}");
        assert!(!none.iter().any(|l| l.starts_with("Difference")), "no difference before a count");
        // nothing refunded: no refund rows
        let mut quiet = shift(None, "");
        quiet.cash_refunds = 0;
        quiet.refunds = 0;
        quiet.discounts = 0;
        let q = shift_text(&quiet, 48);
        assert!(!q.iter().any(|l| l.starts_with("Cash refunds") || l.starts_with("Returns ") || l.starts_with("Discounts")), "{q:?}");
    }
}
