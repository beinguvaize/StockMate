//! The books for the accountant's Tally, as the XML that Tally imports.
//!
//! The file is the web's (`src/lib/tallyExport.js`), and is held against it (`tests/tally.rs`).
//! Rules that count:
//! * The entries of a voucher add up to exactly zero. Tally stops at one that does not, in the middle
//!   of the import, and leaves half a year in the accountant's company.
//! * In Tally's XML a DEBIT is a negative amount, a CREDIT a positive one. The wrong way round, the
//!   file imports without a word and the profit is reversed.
//! * The figures are those of the bill. If its parts do not add up to its total, nothing is
//!   written: the file has to agree with the paper the customer has.
//!
//! Different from the web, on purpose:
//! * Suppliers go under Sundry Creditors. (The web means to, but puts them under Sundry Debtors.)
//! * Every ledger that a voucher names is in the file, also one for a name that was only typed on a
//!   bill. Tally refuses a voucher whose ledger it does not have.
//! * Returns can be exported too, as credit and debit notes.
//! * A name of nothing but signs that no XML may have gets a ledger with a name of its own.

use crate::{decimal, Day};
use std::collections::{BTreeMap, HashMap};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Sale,
    Purchase,
    /// A return from a customer: a sale the other way round.
    SaleReturn,
    /// A return to a supplier.
    PurchaseReturn,
}

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Kind::Sale => "Sales",
            Kind::Purchase => "Purchase",
            Kind::SaleReturn => "Credit Note",
            Kind::PurchaseReturn => "Debit Note",
        }
    }
    fn selling(self) -> bool {
        matches!(self, Kind::Sale | Kind::SaleReturn)
    }
    /// Is the party's side the debit?
    fn party_owes(self) -> bool {
        matches!(self, Kind::Sale | Kind::PurchaseReturn)
    }
}

/// A bill or a return, with settled figures in paise, all of them as on the paper (a return's too:
/// not negative). Only `round_off` may be below zero.
#[derive(Clone, Debug)]
pub struct Doc {
    pub kind: Kind,
    pub number: String,
    pub day: Day,
    /// "" = nobody: cash.
    pub party: String,
    pub note: String,
    pub taxable: i64,
    pub cgst: i64,
    pub sgst: i64,
    pub igst: i64,
    pub cess: i64,
    pub round_off: i64,
    pub total: i64,
}

#[derive(Clone, Debug, Default)]
pub struct Party {
    pub name: String,
    pub gstin: String,
    pub state: String,
    pub address: String,
    pub supplier: bool,
}

#[derive(Clone, Debug)]
pub struct File {
    pub xml: String,
    /// What the shop or the accountant should know. The file is right all the same.
    pub notes: Vec<String>,
}

const CASH: &str = "Cash";
const ROUND_OFF: &str = "Round Off";

/// Ledger, and paise as Tally has them: below zero = debit.
type Entry = (&'static str, i64);

/// The entries besides the party's. Err: why not.
fn entries(d: &Doc) -> Result<Vec<Entry>, String> {
    let parts = [d.taxable, d.cgst, d.sgst, d.igst, d.cess];
    if parts.iter().any(|p| *p < 0) || d.total < 0 {
        return Err("has a figure below zero".into());
    }
    let sum = parts.iter().chain([&d.round_off]).try_fold(0i64, |a, b| a.checked_add(*b)).ok_or("has figures that cannot be")?;
    if sum != d.total {
        return Err(format!("adds up to {}, but its total is {}", decimal(sum, 2), decimal(d.total, 2)));
    }
    let [main, cgst, sgst, igst, cess] = if d.kind.selling() { ["Sales", "CGST", "SGST", "IGST", "Cess"] } else { ["Purchase", "Input CGST", "Input SGST", "Input IGST", "Input Cess"] };
    let sign = if d.kind.party_owes() { 1 } else { -1 };
    let mut out = vec![(main, sign * d.taxable)];
    out.extend([(cgst, d.cgst), (sgst, d.sgst), (igst, d.igst), (cess, d.cess), (ROUND_OFF, d.round_off)].into_iter().filter(|e| e.1 != 0).map(|e| (e.0, sign * e.1)));
    Ok(out)
}

/// Where Tally keeps the ledgers that are not a party's.
fn group(ledger: &str) -> &'static str {
    match ledger {
        "Sales" => "Sales Accounts",
        "Purchase" => "Purchase Accounts",
        ROUND_OFF => "Indirect Expenses",
        CASH => "Cash-in-Hand",
        _ => "Duties & Taxes",
    }
}

const OWN: [&str; 12] = ["Sales", "Purchase", ROUND_OFF, CASH, "CGST", "SGST", "IGST", "Cess", "Input CGST", "Input SGST", "Input IGST", "Input Cess"];

/// Tally does not tell "Ram" from "RAM", or two spaces from one.
fn key(name: &str) -> String {
    name.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}

/// The name as it goes into the file. "" = nobody. Tally does not take a ledger without a name.
fn ledger_name(name: &str, supplier: bool) -> String {
    let clean: String = name.chars().filter(|c| allowed(*c)).map(|c| if c.is_control() { ' ' } else { c }).collect();
    let nothing = |s: &str| s.chars().all(|c| c.is_whitespace() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{2060}' | '\u{feff}'));
    if !nothing(&clean) {
        clean.trim().to_string()
    } else if name.trim().is_empty() {
        String::new()
    } else {
        nameless(supplier).to_string()
    }
}

fn nameless(supplier: bool) -> &'static str {
    if supplier { "Supplier without a name" } else { "Customer without a name" }
}

/// The whole file, or why there is none. `own_ledgers`: also Sales, CGST and so on; not needed if the
/// accountant's company has ledgers with these names.
pub fn xml(docs: &[Doc], parties: &[Party], own_ledgers: bool) -> Result<File, String> {
    let mut wrong = Vec::new();
    let mut vouchers = Vec::new();
    for d in docs {
        if !d.day.exists() {
            wrong.push(format!("{} has no right date", d.number));
        }
        match entries(d) {
            Ok(e) => vouchers.push((d, e)),
            Err(why) => wrong.push(format!("{} {why}", d.number)),
        }
    }
    if !wrong.is_empty() {
        let more = if wrong.len() > 5 { format!("; and {} more", wrong.len() - 5) } else { String::new() };
        return Err(format!("Nothing was written. {}{more}.", wrong.iter().take(5).cloned().collect::<Vec<_>>().join("; ")));
    }

    let mut notes = Vec::new();
    let parties: Vec<Party> = parties.iter().map(|p| Party { name: ledger_name(&p.name, p.supplier), ..p.clone() }).collect();
    let names: Vec<String> = docs.iter().map(|d| ledger_name(&d.party, !d.kind.selling())).collect();
    for supplier in [false, true] {
        let n = nameless(supplier);
        if parties.iter().map(|p| &p.name).chain(&names).any(|x| x == n) {
            notes.push(format!("{n}: a name has no letter that Tally can read. Its bills are booked there."));
        }
    }
    let mut known: HashMap<String, (String, bool)> = HashMap::new();
    let mut masters = String::new();
    let own: HashMap<String, &str> = OWN.iter().map(|o| (key(o), *o)).collect();
    let mut add = |p: &Party, masters: &mut String, notes: &mut Vec<String>| {
        let k = key(&p.name);
        if k.is_empty() {
            return;
        }
        if own.contains_key(&k) {
            notes.push(format!("{} is also the name of an account in Tally. Its bills are booked there.", p.name.trim()));
        } else if let Some((_, supplier)) = known.get(&k) {
            if *supplier != p.supplier {
                notes.push(format!("{} is a customer and a supplier. Tally gets one ledger for both.", p.name.trim()));
            } else {
                notes.push(format!("{} is there more than once. Tally gets one ledger for all.", p.name.trim()));
            }
        } else {
            known.insert(k, (p.name.trim().to_string(), p.supplier));
            message(masters, |x| party_master(x, p));
        }
    };
    parties.iter().for_each(|p| add(p, &mut masters, &mut notes));
    // names that are only on a bill
    let mut typed: BTreeMap<String, Party> = BTreeMap::new();
    let on_list: Vec<String> = parties.iter().map(|p| key(&p.name)).collect();
    let on_list: std::collections::HashSet<&String> = on_list.iter().collect();
    for (d, name) in docs.iter().zip(&names) {
        let k = key(name);
        if !k.is_empty() && !on_list.contains(&k) {
            typed.entry(k).or_insert_with(|| Party { name: name.clone(), supplier: !d.kind.selling(), ..Party::default() });
        }
    }
    typed.values().for_each(|p| add(p, &mut masters, &mut notes));

    let mut body = String::new();
    let mut used = Vec::new();
    // no document was left out above, so the names are in the same order
    for ((d, entries), name) in vouchers.iter().zip(&names) {
        let k = key(name);
        let party = if k.is_empty() { CASH } else { own.get(&k).copied().or_else(|| known.get(&k).map(|p| p.0.as_str())).unwrap_or(CASH) };
        used.extend(entries.iter().map(|e| e.0).chain(own.get(&key(party)).copied()));
        message(&mut body, |x| voucher(x, d, party, entries));
    }
    let mut ledgers = String::new();
    if own_ledgers {
        for l in OWN.iter().filter(|l| used.contains(l)) {
            message(&mut ledgers, |x| {
                x.push_str(&format!("  <LEDGER NAME=\"{0}\" ACTION=\"Create\">\n   <NAME>{0}</NAME>\n   <PARENT>{1}</PARENT>\n  </LEDGER>", esc(l), esc(group(l))));
            });
        }
    }
    let inner = ledgers + &masters + &body;
    let xml = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ENVELOPE>\n <HEADER>\n  <TALLYREQUEST>Import Data</TALLYREQUEST>\n </HEADER>\n <BODY>\n  <IMPORTDATA>\n   <REQUESTDESC>\n    <REPORTNAME>All Masters</REPORTNAME>\n   </REQUESTDESC>\n   <REQUESTDATA>\n{}\n   </REQUESTDATA>\n  </IMPORTDATA>\n </BODY>\n</ENVELOPE>\n",
        inner.trim_end_matches('\n')
    );
    Ok(File { xml, notes })
}

fn message(out: &mut String, inner: impl FnOnce(&mut String)) {
    out.push_str("  <TALLYMESSAGE xmlns:UDF=\"TallyUDF\">\n");
    inner(out);
    out.push_str("\n  </TALLYMESSAGE>\n");
}

fn party_master(x: &mut String, p: &Party) {
    let name = esc(p.name.trim());
    x.push_str(&format!("  <LEDGER NAME=\"{name}\" ACTION=\"Create\">\n   <NAME>{name}</NAME>\n   <PARENT>{}</PARENT>\n", if p.supplier { "Sundry Creditors" } else { "Sundry Debtors" }));
    if !p.gstin.is_empty() {
        x.push_str(&format!("   <ISGSTAPPLICABLE>Yes</ISGSTAPPLICABLE>\n   <PARTYGSTIN>{}</PARTYGSTIN>\n", esc(&p.gstin)));
    }
    if !p.state.is_empty() {
        x.push_str(&format!("   <LEDSTATENAME>{}</LEDSTATENAME>\n", esc(&p.state)));
    }
    if !p.address.is_empty() {
        x.push_str(&format!("   <ADDRESS>{}</ADDRESS>\n", esc(&p.address)));
    }
    x.push_str("  </LEDGER>");
}

fn voucher(x: &mut String, d: &Doc, party: &str, entries: &[Entry]) {
    let (kind, day) = (d.kind.name(), d.day.text().replace('-', ""));
    x.push_str(&format!(
        "  <VOUCHER VCHTYPE=\"{kind}\" ACTION=\"Create\" OBJVIEW=\"Invoice Voucher View\">\n   <DATE>{day}</DATE>\n   <EFFECTIVEDATE>{day}</EFFECTIVEDATE>\n   <VOUCHERTYPENAME>{kind}</VOUCHERTYPENAME>\n   <VOUCHERNUMBER>{}</VOUCHERNUMBER>\n   <PARTYLEDGERNAME>{}</PARTYLEDGERNAME>\n   <NARRATION>{}</NARRATION>\n",
        esc(&d.number),
        esc(party),
        esc(&d.note)
    ));
    let sum: i64 = entries.iter().map(|e| e.1).sum();
    for (ledger, amount) in std::iter::once((party, -sum)).chain(entries.iter().copied()) {
        x.push_str(&format!(
            "   <ALLLEDGERENTRIES.LIST>\n    <LEDGERNAME>{}</LEDGERNAME>\n    <ISDEEMEDPOSITIVE>{}</ISDEEMEDPOSITIVE>\n    <AMOUNT>{}</AMOUNT>\n   </ALLLEDGERENTRIES.LIST>\n",
            esc(ledger),
            if amount < 0 { "Yes" } else { "No" },
            decimal(amount, 2)
        ));
    }
    x.push_str("  </VOUCHER>");
}

/// One sign that no XML may have makes the whole file unreadable.
fn allowed(c: char) -> bool {
    matches!(c, '\t' | '\n' | '\r') || !(c.is_control() || matches!(c, '\u{fffe}' | '\u{ffff}'))
}

/// Also leaves out signs that are not [`allowed`].
fn esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            c if allowed(c) => out.push(c),
            _ => {}
        }
    }
    out
}

/// As the web: "tally-demo-shop-2026-04-01-to-2027-03-31.xml"
pub fn file_name(shop: &str, from: Day, to: Day) -> String {
    format!("tally-{}-{}-to-{}.xml", crate::slug(shop), from.text(), to.text())
}
