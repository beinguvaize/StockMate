//! The printed receipt: what goes on it, and where.
//!
//! The model ([`Receipt`]) is filled ONLY from what the till stored when the bill (or
//! the return) was saved: the stored line amounts, the stored gross / discount / GST /
//! total, the stored payments and change. Nothing here works a bill figure out again.
//!
//! The layout follows the web's slip printed right after a POS sale (the counter's
//! Print receipt / Ctrl+P: `src/pages/sales/components/CashBillPrint.jsx` with
//! `src/pages/sales/lib/slipSnapshot.js`, "classic" design), section by section:
//!
//!   SHOP NAME / address / Tel: phone
//!   ---------------------------------
//!   CASH BILL  (or CREDIT BILL when part is owed)
//!   Bill #number                 date
//!   Cust: name or Walk-in    Pay: CASH
//!   ---------------------------------
//!   ITEM               QTY  RATE   AMT
//!   ---------------------------------
//!   name, then qty / rate / amount per line
//!   ---------------------------------
//!   Items / Qty, Subtotal, Discount, GST (+) or Incl. GST, TOTAL, Paid, Balance due
//!   ---------------------------------
//!   footer text / "This is a cash bill. Not a tax invoice." / UPI: id
//!
//! What the till adds, because its brief asks for it and the web slip has no place for
//! it (each is listed in the report): the time next to the date (the web's other
//! receipt, POSReceipt, prints it the same way), a "Counter · Cashier" line, one row
//! per method for a split payment, and "Cash received / Change returned" (POSReceipt's
//! wording). A return prints a slip in the same frame (the web prints none).
//!
//! Words come from the screens' translations (`ui/receipt.slint`, `@tr`); [`Words`]
//! holds them, with the English source text as the default.

use crate::bill::{format_qty, TaxMode};
use crate::clock::Stamp;
use crate::money::Currency;
use crate::method::Method;

/// The shop's details as the web's slip prints them (business profile).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Shop {
    pub name: String,
    pub address: String,
    pub phone: String,
    pub upi_id: String,
    /// The web's receipt footer text (print settings `docTexts.rcptFooter`); empty =
    /// the web's default ("Thank you! Visit again.").
    pub footer: String,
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
    pub customer: Option<String>,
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
    pub cust: String,
    pub walk_in: String,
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
    /// "{}" = the tax label (GST): an EXCLUSIVE bill's tax, added.
    pub tax_added: String,
    /// "Incl. {}": an INCLUSIVE bill's tax, shown for information.
    pub tax_incl: String,
    pub total: String,
    pub refund_total: String,
    pub paid: String,
    pub balance_due: String,
    pub cash_received: String,
    pub change_returned: String,
    pub footer_cash: String,
    pub footer_credit: String,
    pub tel: String,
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
            bill_no: s("Bill #{}"),
            return_no: s("Return #{}"),
            against: s("Against bill #{}"),
            cust: s("Cust: {}"),
            walk_in: s("Walk-in"),
            pay: s("Pay: {}"),
            refund_by: s("Refund: {}"),
            cashier: s("Cashier: {}"),
            item: s("Item"),
            qty: s("Qty"),
            rate: s("Rate"),
            amt: s("Amt"),
            items_qty: s("Items / Qty"),
            subtotal: s("Subtotal"),
            discount: s("Discount"),
            tax_added: s("{}"),
            tax_incl: s("Incl. {}"),
            total: s("TOTAL"),
            refund_total: s("REFUND"),
            paid: s("Paid"),
            balance_due: s("Balance due"),
            cash_received: s("Cash received"),
            change_returned: s("Change returned"),
            footer_cash: s("This is a cash bill. Not a tax invoice."),
            footer_credit: s("Not a tax invoice."),
            tel: s("Tel: {}"),
            upi: s("UPI: {}"),
            thanks: s("Thank you! Visit again."),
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

/// The receipt as rows, in the web slip's order. `tax_label` is "GST" (or "VAT").
pub fn rows(r: &Receipt, w: &Words, cur: &Currency, tax_label: &str) -> Vec<Row> {
    let mut out = Vec::new();
    let money = |m: i64| cur.format(m);
    // ---- shop
    if !r.shop.name.trim().is_empty() {
        out.push(Row::Center { text: r.shop.name.trim().to_uppercase(), bold: true, size: Size::Large });
    }
    if !r.shop.address.trim().is_empty() {
        for part in r.shop.address.lines().map(str::trim).filter(|l| !l.is_empty()) {
            out.push(Row::Center { text: part.to_string(), bold: false, size: Size::Normal });
        }
    }
    if !r.shop.phone.trim().is_empty() {
        out.push(Row::Center { text: fill(&w.tel, r.shop.phone.trim()), bold: false, size: Size::Normal });
    }
    out.push(Row::Rule);
    // ---- title and meta
    let title = match r.kind {
        DocKind::Sale if r.fully_paid() => &w.cash_bill,
        DocKind::Sale => &w.credit_bill,
        DocKind::Return { .. } => &w.return_slip,
    };
    out.push(Row::Center { text: title.to_uppercase(), bold: true, size: Size::Normal });
    if r.voided {
        out.push(Row::Center { text: w.voided.clone(), bold: true, size: Size::Normal });
    }
    let no = match r.kind {
        DocKind::Sale => fill(&w.bill_no, &r.number),
        DocKind::Return { .. } => fill(&w.return_no, &r.number),
    };
    out.push(pair(no, format!("{} \u{b7} {}", date_text(&r.at, w), time_text(&r.at, w))));
    out.push(pair(r.counter.clone(), fill(&w.cashier, &r.cashier)));
    if let DocKind::Return { bill_number, .. } = &r.kind {
        out.push(pair(fill(&w.against, bill_number), ""));
    }
    let cust = fill(&w.cust, r.customer.as_deref().unwrap_or(&w.walk_in));
    let pay = match &r.kind {
        DocKind::Sale => {
            let mut methods: Vec<Method> = Vec::new();
            for (m, _) in &r.payments {
                if !methods.contains(m) {
                    methods.push(*m);
                }
            }
            let names: Vec<&str> = methods.iter().map(|m| w.method(*m)).collect();
            // a free bill has no payment
            if names.is_empty() { String::new() } else { fill(&w.pay, &names.join(" + ")) }
        }
        DocKind::Return { method, .. } => fill(&w.refund_by, w.method(*method)),
    };
    out.push(pair(cust, pay));
    out.push(Row::Rule);
    // ---- items
    out.push(Row::Head { item: w.item.to_uppercase(), qty: w.qty.to_uppercase(), rate: w.rate.to_uppercase(), amt: w.amt.to_uppercase() });
    out.push(Row::Rule);
    let mut qty_sum = 0i64;
    for l in &r.lines {
        qty_sum += l.qty;
        out.push(Row::Item { name: l.name.clone(), qty: format_qty(l.qty), rate: cur.format_number(l.rate), amount: cur.format_number(l.amount) });
    }
    out.push(Row::Rule);
    // ---- totals (slipRows order: discount first, as GST is worked out after it)
    out.push(pair(w.items_qty.clone(), format!("{} / {}", r.lines.len(), format_qty(qty_sum))));
    match r.kind {
        DocKind::Sale => {
            out.push(pair(w.subtotal.clone(), money(r.gross)));
            if r.discount > 0 {
                out.push(pair(w.discount.clone(), format!("- {}", money(r.discount))));
            }
            if r.tax > 0 {
                match r.mode {
                    TaxMode::Exclusive => out.push(pair(fill(&w.tax_added, tax_label), format!("+ {}", money(r.tax)))),
                    TaxMode::Inclusive => out.push(pair(fill(&w.tax_incl, tax_label), money(r.tax))),
                    TaxMode::None => {}
                }
            }
            out.push(Row::Rule);
            out.push(Row::Pair { left: w.total.clone(), right: money(r.total), bold: true, size: Size::Tall });
            let paid = r.paid();
            if paid < r.total {
                out.push(pair(w.paid.clone(), money(paid)));
                out.push(Row::Pair { left: w.balance_due.clone(), right: money(r.total - paid), bold: true, size: Size::Normal });
            }
            // the till's additions: one row per method for a split, and the change
            if r.payments.len() > 1 {
                for (m, a) in &r.payments {
                    out.push(pair(w.method(*m).to_string(), money(*a)));
                }
            }
            if r.change > 0 {
                let cash: i64 = r.payments.iter().filter(|p| p.0 == Method::Cash).map(|p| p.1).sum();
                out.push(pair(w.cash_received.clone(), money(cash + r.change)));
                out.push(pair(w.change_returned.clone(), money(r.change)));
            }
        }
        DocKind::Return { .. } => {
            out.push(Row::Rule);
            out.push(Row::Pair { left: w.refund_total.clone(), right: money(r.total), bold: true, size: Size::Tall });
        }
    }
    // ---- footer
    out.push(Row::Rule);
    let thanks = if r.shop.footer.trim().is_empty() { w.thanks.clone() } else { r.shop.footer.trim().to_string() };
    out.push(Row::Center { text: thanks, bold: true, size: Size::Normal });
    let legal = match r.kind {
        DocKind::Sale if r.fully_paid() => &w.footer_cash,
        _ => &w.footer_credit,
    };
    out.push(Row::Center { text: legal.clone(), bold: false, size: Size::Normal });
    if !r.shop.upi_id.trim().is_empty() && matches!(r.kind, DocKind::Sale) {
        out.push(Row::Center { text: fill(&w.upi, r.shop.upi_id.trim()), bold: false, size: Size::Normal });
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

fn center(s: &str, w: usize) -> String {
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
                    push(center(&l, w), *bold, *size);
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
        footer: String::new(),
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
        DocLine { name: name.into(), qty, rate, amount }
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
            r.customer = Some("Radha Stores and General Merchants Kozhikode".into());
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
            assert!(find("Subtotal").ends_with("Rs.727.63"));
            assert!(find("Discount").ends_with("- Rs.7.63"));
            assert!(find("Incl. GST").ends_with("Rs.34.29"));
            assert!(find("Cash received").ends_with("Rs.750.00"));
            assert!(find("Change returned").ends_with("Rs.30.00"));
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
        assert!(t.iter().any(|l| l.starts_with("GST") && l.ends_with("+ Rs.34.29")), "{t:?}");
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
            for none in ["Pay:", "Paid", "Balance due", "Cash received", "Change returned", "Incl. GST"] {
                assert!(!t.iter().any(|l| l.contains(none)), "{none}: {t:?}");
            }
        }
    }

    #[test]
    fn credit_bill_shows_paid_and_balance() {
        let mut r = sample(DocKind::Sale, TaxMode::Inclusive);
        r.customer = Some("Ramesh K.".into());
        r.payments = vec![(Method::Cash, 20_000), (Method::Credit, 52_000)];
        r.change = 0;
        let t: Vec<String> = lines_of(&r, 32).into_iter().map(|l| l.text).collect();
        assert!(t.iter().any(|l| l.trim() == "CREDIT BILL"));
        assert!(t.iter().any(|l| l.starts_with("Paid") && l.ends_with("Rs.200.00")));
        assert!(t.iter().any(|l| l.starts_with("Balance due") && l.ends_with("Rs.520.00")));
        assert!(t.iter().any(|l| l.trim() == "Not a tax invoice."));
        assert!(t.iter().any(|l| l.contains("Pay: CASH + CREDIT")));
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
