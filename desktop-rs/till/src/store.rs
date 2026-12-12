//! The till's data interface. The screens talk only to [`TillStore`]; this slice ships
//! [`MemoryStore`], an in-memory store with sample data. Real storage (local database,
//! outbox, sync, sign-in) is NOT designed yet and plugs in later behind the same trait.

use crate::bill::{Bill, Totals};
use crate::clock::Stamp;
use crate::sample;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Product {
    pub id: u32,
    pub name: String,
    pub code: String,
    pub barcode: String,
    /// Price per unit, tax included, minor units.
    pub rate: i64,
    pub tax_bp: u32,
    pub stock: i64,
    pub cost: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Cashier,
    Owner,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cashier {
    pub id: u32,
    pub name: String,
    pub role: Role,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Customer {
    pub id: u32,
    pub name: String,
    /// Last 4 digits only: the till never shows a full phone number.
    pub phone_last4: String,
    pub gstin: String,
    /// What the customer owes the shop, minor units.
    pub owes: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    Cash = 0,
    Upi = 1,
    Card = 2,
    Credit = 3,
}

impl Method {
    pub fn from_index(i: i32) -> Method {
        match i {
            1 => Method::Upi,
            2 => Method::Card,
            3 => Method::Credit,
            _ => Method::Cash,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HeldBill {
    pub id: u64,
    pub held_at: Stamp,
    pub bill: Bill,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SavedBill {
    pub number: String,
    pub at: Stamp,
    pub bill: Bill,
    pub totals: Totals,
    /// Amount taken per method (cash is what was kept, not what was tendered).
    pub payments: Vec<(Method, i64)>,
    pub change: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Shift {
    pub cashier_id: u32,
    pub opened_at: Stamp,
    pub opening_cash: i64,
    /// true if the cashier skipped the note count (goes in the shift log).
    pub count_skipped: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StoreError {
    NoShift,
    Empty,
}

/// Everything the till screens need from storage. Kept small on purpose.
pub trait TillStore {
    fn shop_name(&self) -> String;
    fn till_name(&self) -> String;
    /// Short code of this till, used in bill numbers ("C1").
    fn till_code(&self) -> String;

    fn cashiers(&self) -> Vec<Cashier>;
    /// Checked on this PC so the till opens without internet (sample PINs only here).
    fn check_pin(&self, cashier_id: u32, pin: &str) -> bool;

    fn product_count(&self) -> usize;
    fn product(&self, id: u32) -> Option<Product>;
    /// Name or code contains `q` (case-insensitive; names starting with `q` first).
    /// Returns up to `limit` products and the total number that match.
    fn search_products(&self, q: &str, limit: usize) -> (Vec<Product>, usize);
    fn find_barcode(&self, barcode: &str) -> Option<Product>;

    fn customers(&self, q: &str) -> Vec<Customer>;
    fn customer(&self, id: u32) -> Option<Customer>;
    fn add_customer(&mut self, name: &str, phone: &str, gstin: &str) -> Customer;

    /// Cash left in the drawer at the last close, if known.
    fn last_close_cash(&self) -> Option<i64>;
    fn open_shift(&mut self, shift: Shift);
    fn shift(&self) -> Option<Shift>;
    /// Bills saved since the shift opened, oldest first.
    fn shift_bills(&self) -> Vec<SavedBill>;
    fn close_shift(&mut self, counted_cash: i64, note: &str);

    /// The number the next saved bill will get (shown before the first item).
    fn peek_bill_number(&self, at: &Stamp) -> String;
    fn save_bill(&mut self, at: Stamp, bill: Bill, payments: Vec<(Method, i64)>, change: i64) -> Result<SavedBill, StoreError>;

    fn hold(&mut self, at: Stamp, bill: Bill) -> u64;
    fn held(&self) -> Vec<HeldBill>;
    fn take_held(&mut self, id: u64) -> Option<HeldBill>;
    fn delete_held(&mut self, id: u64) -> bool;
}

/// In-memory store with sample data. Forgets everything when the till closes.
pub struct MemoryStore {
    products: Vec<Product>,
    customers: Vec<Customer>,
    cashiers: Vec<(Cashier, String)>,
    shift: Option<Shift>,
    bills: Vec<SavedBill>,
    held: Vec<HeldBill>,
    next_seq: u32,
    next_held: u64,
    last_close: Option<i64>,
}

impl MemoryStore {
    pub fn sample() -> Self {
        MemoryStore {
            products: sample::products(),
            customers: sample::customers(),
            cashiers: sample::cashiers(),
            shift: None,
            bills: Vec::new(),
            held: Vec::new(),
            next_seq: 1,
            next_held: 1,
            last_close: Some(584_000),
        }
    }
}

fn fy(at: &Stamp) -> String {
    // Indian financial year, April to March: Dec 2026 -> "26-27".
    let start = if at.month >= 4 { at.year } else { at.year - 1 };
    format!("{:02}-{:02}", start % 100, (start + 1) % 100)
}

impl TillStore for MemoryStore {
    fn shop_name(&self) -> String {
        "Demo Kirana Store".into()
    }
    fn till_name(&self) -> String {
        "Counter 1".into()
    }
    fn till_code(&self) -> String {
        "C1".into()
    }
    fn cashiers(&self) -> Vec<Cashier> {
        self.cashiers.iter().map(|c| c.0.clone()).collect()
    }
    fn check_pin(&self, cashier_id: u32, pin: &str) -> bool {
        self.cashiers.iter().any(|(c, p)| c.id == cashier_id && p == pin)
    }
    fn product_count(&self) -> usize {
        self.products.len()
    }
    fn product(&self, id: u32) -> Option<Product> {
        self.products.iter().find(|p| p.id == id).cloned()
    }
    fn search_products(&self, q: &str, limit: usize) -> (Vec<Product>, usize) {
        let q = q.trim().to_lowercase();
        if q.is_empty() {
            return (vec![], 0);
        }
        let mut starts = Vec::new();
        let mut contains = Vec::new();
        for p in &self.products {
            let name = p.name.to_lowercase();
            if name.starts_with(&q) {
                starts.push(p);
            } else if name.contains(&q) || p.code.to_lowercase().contains(&q) || p.barcode.starts_with(&q) {
                contains.push(p);
            }
        }
        let total = starts.len() + contains.len();
        (starts.into_iter().chain(contains).take(limit).cloned().collect(), total)
    }
    fn find_barcode(&self, barcode: &str) -> Option<Product> {
        self.products.iter().find(|p| p.barcode == barcode).cloned()
    }
    fn customers(&self, q: &str) -> Vec<Customer> {
        let q = q.trim().to_lowercase();
        self.customers
            .iter()
            .filter(|c| q.is_empty() || c.name.to_lowercase().contains(&q) || c.phone_last4.contains(&q) || c.gstin.to_lowercase().contains(&q))
            .cloned()
            .collect()
    }
    fn customer(&self, id: u32) -> Option<Customer> {
        self.customers.iter().find(|c| c.id == id).cloned()
    }
    fn add_customer(&mut self, name: &str, phone: &str, gstin: &str) -> Customer {
        let id = self.customers.iter().map(|c| c.id).max().unwrap_or(0) + 1;
        let digits: String = phone.chars().filter(|c| c.is_ascii_digit()).collect();
        let last4 = digits[digits.len().saturating_sub(4)..].to_string();
        let c = Customer { id, name: name.trim().into(), phone_last4: last4, gstin: gstin.trim().to_uppercase(), owes: 0 };
        self.customers.push(c.clone());
        c
    }
    fn last_close_cash(&self) -> Option<i64> {
        self.last_close
    }
    fn open_shift(&mut self, shift: Shift) {
        self.bills.clear();
        self.shift = Some(shift);
    }
    fn shift(&self) -> Option<Shift> {
        self.shift.clone()
    }
    fn shift_bills(&self) -> Vec<SavedBill> {
        self.bills.clone()
    }
    fn close_shift(&mut self, counted_cash: i64, _note: &str) {
        self.last_close = Some(counted_cash);
        self.shift = None;
    }
    fn peek_bill_number(&self, at: &Stamp) -> String {
        format!("{}/{}/{}", self.till_code(), fy(at), self.next_seq)
    }
    fn save_bill(&mut self, at: Stamp, bill: Bill, payments: Vec<(Method, i64)>, change: i64) -> Result<SavedBill, StoreError> {
        if self.shift.is_none() {
            return Err(StoreError::NoShift);
        }
        if bill.is_empty() {
            return Err(StoreError::Empty);
        }
        let number = self.peek_bill_number(&at);
        self.next_seq += 1;
        let totals = bill.totals();
        let saved = SavedBill { number, at, bill, totals, payments, change };
        self.bills.push(saved.clone());
        Ok(saved)
    }
    fn hold(&mut self, at: Stamp, bill: Bill) -> u64 {
        let id = self.next_held;
        self.next_held += 1;
        self.held.push(HeldBill { id, held_at: at, bill });
        id
    }
    fn held(&self) -> Vec<HeldBill> {
        self.held.clone()
    }
    fn take_held(&mut self, id: u64) -> Option<HeldBill> {
        let i = self.held.iter().position(|h| h.id == id)?;
        Some(self.held.remove(i))
    }
    fn delete_held(&mut self, id: u64) -> bool {
        self.take_held(id).is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at() -> Stamp {
        Stamp { year: 2026, month: 12, day: 12, hour: 9, minute: 2, weekday: 6 }
    }

    #[test]
    fn sample_has_enough_products_and_indic_names() {
        let s = MemoryStore::sample();
        assert!(s.product_count() >= 200, "{}", s.product_count());
        assert!(s.search_products("വെളിച്ചെണ്ണ", 8).1 >= 1);
        assert!(s.search_products("बासमती", 8).1 >= 1);
        let (rows, total) = s.search_products("sun", 8);
        assert!(total >= 4);
        assert!(rows[0].name.to_lowercase().starts_with("sun"));
    }

    #[test]
    fn barcodes_are_unique() {
        let s = MemoryStore::sample();
        let mut b: Vec<_> = s.products.iter().map(|p| p.barcode.clone()).collect();
        b.sort();
        b.dedup();
        assert_eq!(b.len(), s.product_count());
    }

    #[test]
    fn bill_numbers_follow_the_financial_year() {
        let mut s = MemoryStore::sample();
        assert_eq!(s.peek_bill_number(&at()), "C1/26-27/1");
        let mar = Stamp { month: 3, year: 2027, ..at() };
        assert_eq!(s.peek_bill_number(&mar), "C1/26-27/1");
        assert_eq!(s.save_bill(at(), Bill::default(), vec![], 0), Err(StoreError::NoShift));
        s.open_shift(Shift { cashier_id: 1, opened_at: at(), opening_cash: 0, count_skipped: false });
        assert_eq!(s.save_bill(at(), Bill::default(), vec![], 0), Err(StoreError::Empty));
    }

    #[test]
    fn pins() {
        let s = MemoryStore::sample();
        assert!(s.check_pin(1, "1111"));
        assert!(!s.check_pin(1, "2222"));
    }

    #[test]
    fn held_bills_round_trip() {
        let mut s = MemoryStore::sample();
        let id = s.hold(at(), Bill::default());
        assert_eq!(s.held().len(), 1);
        assert!(s.take_held(id).is_some());
        assert!(s.held().is_empty());
        assert!(!s.delete_held(id));
    }
}
