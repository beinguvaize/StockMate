//! A customer's and a supplier's statement: every bill, payment, return and refund in date
//! order, each with the balance after it. For the browser binding, as a second opinion.
//!
//! No server function returns these rows, so this follows the web's `buildClientStatement`
//! (`lib/clientStatement.js`) and `buildSupplierLedger` (`lib/bills.js`), exactly. What must
//! not be counted twice:
//!
//! - a bill with an invoice is the invoice's row only;
//! - money a receipt put on a bill is the receipt's row, so the bill's own credit leaves it
//!   out; a CREDIT bill has no credit of its own, its money always comes as receipts;
//! - a supplier bill's own credit is what was paid on it less the payments linked to it, and
//!   one payment spread over several bills is one row.
//!
//! One thing is the server's (`_client_balance`), which has the last word on what is owed: a
//! voided bill is not on the statement, nor is its invoice.

/// Paise. `paid_back` is a refund: it moves the balance as a debit does.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Row {
    /// yyyymmdd
    pub day: i64,
    pub debit: i64,
    pub credit: i64,
    pub paid_back: i64,
    pub balance: i64,
}

/// A day (yyyymmdd) and paise.
pub type Dated = (i64, i64);

#[derive(Clone, Debug, Default)]
pub struct Sale {
    pub day: i64,
    pub total: i64,
    pub paid: i64,
    /// The part of `paid` that receipts put there.
    pub on_receipts: i64,
    /// Sold on credit.
    pub credit: bool,
    /// Not voided, not deleted.
    pub live: bool,
    /// The cash book's rows for this bill, when they are known: they date its payments.
    pub taken: Vec<Dated>,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Invoice {
    pub day: i64,
    pub total: i64,
    pub paid: i64,
    /// Marked paid with nothing recorded on it: settled at the counter.
    pub settled: bool,
    pub live: bool,
    /// Its bill, when that is known.
    pub sale: Option<usize>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Window {
    pub opening: i64,
    pub closing: i64,
    pub debit: i64,
    pub credit: i64,
    pub paid_back: i64,
}

fn debit((day, debit): Dated) -> Row {
    Row { day, debit, ..Row::default() }
}

fn credit((day, credit): Dated) -> Row {
    Row { day, credit, ..Row::default() }
}

/// Oldest first; within a day in the order given, refunds last.
fn balanced(given: Vec<Row>) -> Vec<Row> {
    // Put in place one by one: the library's sort would add 4 KB to every download.
    let key = |r: &Row| (r.day, r.paid_back != 0);
    let mut rows: Vec<Row> = Vec::with_capacity(given.len());
    for r in given {
        rows.insert(rows.partition_point(|o| key(o) <= key(&r)), r);
    }
    let mut balance = 0i64;
    for r in &mut rows {
        balance = balance.saturating_add(r.debit + r.paid_back - r.credit);
        r.balance = balance;
    }
    rows
}

/// What was handed over for a bill without a receipt: on the days the cash book has, or in
/// one sum on the bill's day.
fn taken(rows: &mut Vec<Row>, sale: &Sale, own: i64, day: i64) {
    if own <= 0 || sale.credit {
        return;
    }
    if sale.taken.is_empty() {
        rows.push(credit((day, own)));
    } else {
        rows.extend(sale.taken.iter().filter(|t| t.1 != 0).map(|t| credit(*t)));
    }
}

pub fn customer(sales: &[Sale], invoices: &[Invoice], returns: &[Dated], receipts: &[Dated], refunds: &[Dated]) -> Vec<Row> {
    let own = |s: &Sale| (s.paid - s.on_receipts).max(0);
    let sale_of = |i: &Invoice| i.sale.and_then(|n| sales.get(n));
    let invoices: Vec<&Invoice> = invoices.iter().filter(|i| i.live && sale_of(i).is_none_or(|s| s.live)).collect();
    let alone = |on_credit: bool| {
        let covered = |n: usize| invoices.iter().any(|i| i.sale == Some(n));
        sales.iter().enumerate().filter(move |(n, s)| s.live && s.credit == on_credit && !covered(*n)).map(|(_, s)| s)
    };
    let mut rows: Vec<Row> = alone(true).map(|s| debit((s.day, s.total))).collect();
    for i in &invoices {
        rows.push(debit((i.day, i.total)));
        match sale_of(i) {
            Some(s) => {
                let on_invoice = if i.paid == 0 { 0 } else { (i.paid - s.on_receipts).max(0) };
                taken(&mut rows, s, if on_invoice == 0 { own(s) } else { on_invoice }, i.day);
            }
            None if i.settled => rows.push(credit((i.day, i.total))),
            None => {}
        }
    }
    for s in alone(false) {
        rows.push(debit((s.day, s.total)));
        taken(&mut rows, s, own(s), s.day);
    }
    rows.extend(returns.iter().chain(receipts).map(|d| credit(*d)));
    rows.extend(refunds.iter().filter(|r| r.1 > 0).map(|r| Row { day: r.0, paid_back: r.1, ..Row::default() }));
    balanced(rows)
}

/// One supplier bill: total and paid of each of its lines.
#[derive(Clone, Debug, Default)]
pub struct SupplierBill {
    pub day: i64,
    pub lines: Vec<(i64, i64)>,
}

/// A payment on a bill. Payments with one `handover` number were one payment.
#[derive(Clone, Copy, Debug, Default)]
pub struct Linked {
    pub day: i64,
    pub amount: i64,
    pub bill: usize,
    pub handover: i64,
}

pub fn supplier(bills: &[SupplierBill], linked: &[Linked], returns: &[Dated], on_account: &[Dated]) -> Vec<Row> {
    let mut rows = Vec::new();
    let mut handovers: Vec<(i64, Row)> = Vec::new();
    for (n, b) in bills.iter().enumerate() {
        let (total, mut at_bill) = b.lines.iter().fold((0, 0), |t, l| (t.0 + l.0, t.1 + l.1));
        for p in linked.iter().filter(|p| p.bill == n) {
            at_bill -= p.amount;
            match handovers.iter_mut().find(|h| h.0 == p.handover) {
                Some((_, row)) => {
                    row.credit += p.amount;
                    row.day = row.day.min(p.day);
                }
                None => handovers.push((p.handover, credit((p.day, p.amount)))),
            }
        }
        rows.push(Row { credit: at_bill.max(0), ..debit((b.day, total)) });
    }
    rows.extend(handovers.into_iter().map(|h| h.1));
    rows.extend(returns.iter().chain(on_account).map(|d| credit(*d)));
    balanced(rows)
}

/// The rows from a day on: what was brought forward, and what they add up to. The closing
/// balance is over everything, whatever the day.
pub fn window(rows: &[Row], from: i64) -> Window {
    let mut w = Window { closing: rows.last().map_or(0, |r| r.balance), ..Window::default() };
    for r in rows {
        if r.day < from {
            w.opening = r.balance;
        } else {
            w.debit += r.debit;
            w.credit += r.credit;
            w.paid_back += r.paid_back;
        }
    }
    w
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sale(day: i64, total: i64, paid: i64) -> Sale {
        Sale { day, total, paid, live: true, ..Sale::default() }
    }
    fn balances(rows: &[Row]) -> Vec<i64> {
        rows.iter().map(|r| r.balance).collect()
    }

    #[test]
    fn money_a_receipt_put_on_a_bill_is_counted_once() {
        let s = Sale { on_receipts: 300, ..sale(20261101, 1000, 500) };
        let rows = customer(&[s], &[], &[], &[(20261105, 300)], &[]);
        assert_eq!(balances(&rows), [1000, 800, 500]);
    }

    #[test]
    fn an_invoice_stands_for_its_bill() {
        let inv = Invoice { day: 20261102, total: 1000, paid: 400, live: true, sale: Some(0), ..Invoice::default() };
        assert_eq!(balances(&customer(&[sale(20261101, 1000, 400)], &[inv], &[], &[], &[])), [1000, 600]);
        let on_credit = Sale { credit: true, ..sale(20261101, 1000, 400) };
        assert_eq!(balances(&customer(&[on_credit], &[inv], &[], &[], &[])), [1000]);
        // Its bill is not known: nothing is credited, unless it was settled at the counter.
        let lone = Invoice { sale: None, ..inv };
        assert_eq!(balances(&customer(&[], &[lone], &[], &[], &[])), [1000]);
        assert_eq!(balances(&customer(&[], &[Invoice { paid: 0, settled: true, ..lone }], &[], &[], &[])), [1000, 0]);
    }

    #[test]
    fn the_cash_book_dates_the_payments() {
        let s = Sale { taken: vec![(20261101, 100), (20261120, 200), (20261121, 0)], ..sale(20261101, 1000, 300) };
        let days: Vec<_> = customer(&[s], &[], &[], &[], &[]).iter().map(|r| (r.day, r.credit)).collect();
        assert_eq!(days, [(20261101, 0), (20261101, 100), (20261120, 200)]);
    }

    #[test]
    fn a_voided_bill_and_its_invoice_are_left_out() {
        let voided = Sale { live: false, ..sale(20261101, 1000, 0) };
        let inv = Invoice { day: 20261101, total: 1000, live: true, sale: Some(0), ..Invoice::default() };
        assert!(customer(&[voided], &[inv], &[], &[], &[]).is_empty());
    }

    #[test]
    fn a_refund_comes_after_the_return_of_its_day() {
        let rows = customer(&[sale(20261101, 500, 500)], &[], &[(20261103, 200)], &[], &[(20261103, 200)]);
        assert_eq!(balances(&rows), [500, 0, -200, 0]);
    }

    #[test]
    fn a_supplier_payment_over_two_bills_is_one_row_on_its_first_day() {
        let bills = [SupplierBill { day: 20261101, lines: vec![(600, 100), (400, 400)] }, SupplierBill { day: 20261102, lines: vec![(1000, 250)] }];
        let p = |day, amount, bill| Linked { day, amount, bill, handover: 7 };
        let rows = supplier(&bills, &[p(20261110, 499, 0), p(20261109, 250, 1)], &[(20261104, 50)], &[(20261103, 20)]);
        let got: Vec<_> = rows.iter().map(|r| (r.day, r.debit, r.credit, r.balance)).collect();
        // One paisa was handed over at the first bill.
        assert_eq!(got, [(20261101, 1000, 1, 999), (20261102, 1000, 0, 1999), (20261103, 0, 20, 1979), (20261104, 0, 50, 1929), (20261109, 0, 749, 1180)]);
        assert_eq!(window(&rows, 20261103), Window { opening: 1999, closing: 1180, debit: 0, credit: 819, paid_back: 0 });
        assert_eq!(window(&[], 0), Window::default());
    }
}
