//! What one day put into and took out of the drawer, and what it opened and closed with. For the
//! browser binding, as a second opinion on the web's Day Book (`src/lib/dayBookView.js`,
//! `src/lib/dayBook.js`), whose rule this is: the server has none.
//!
//! Which rows there are, and which drawer (store) they belong to, are given. Money in paise,
//! already rounded, so nothing is rounded again. A day is a number: 20261103.

/// What a row of money is, `kind`. A sale's money is its cash-book rows, by the day received.
pub const KINDS: usize = 8;
const SALE: i64 = 0;
/// Taken back out of a sale's money: less sales, not a payment.
const CORRECTION: i64 = 1;
// 2: a later collection taken back off a bill.
const COLLECTION: i64 = 3;
const EXPENSE: i64 = 4;
// 5: a purchase.
const SUPPLIER: i64 = 6;
const REFUND: i64 = 7;

/// Where a row's money went: 0 the drawer, 1 a bank, or neither. `mode` is 0 cash, 1 a bank
/// (UPI, card, transfer, cheque), 2 nothing written, 3 any other word. Nothing written is cash,
/// but not on a client's payment. Another word is no cash: money paid out is then the bank's,
/// and money received, or a purchase (on credit), is in neither.
fn side(kind: i64, mode: i64) -> Option<usize> {
    match mode {
        0 => Some(0),
        1 => Some(1),
        2 => (kind != COLLECTION).then_some(0),
        _ => [EXPENSE, SUPPLIER, REFUND].contains(&kind).then_some(1),
    }
}

/// `books`, the drawer's saved days: `[day, closed, counted, cash counted, closing]`; `bills`,
/// the day's: `[total, paid, paid is known, marked paid, on credit, changed on a later day,
/// live]`; `money`: `[day, kind, mode, amount]`, of the day and of the days it is carried over.
///
/// The opening is the saved one. Without it, the last closed day's count (or its closing, when
/// nobody counted) and the cash of every day since; without that too, nothing.
///
/// Gives `[opening, closing, cash in, bank in, cash out, bank out, still owed on the day's
/// bills]`, then `[cash, bank]` of each kind.
pub fn day_book(day: i64, saved: Option<i64>, books: &[Vec<i64>], bills: &[Vec<i64>], money: &[Vec<i64>]) -> Vec<Vec<i64>> {
    let last = books.iter().filter(|b| b[1] != 0 && b[0] < day).max_by_key(|b| b[0]);
    let (after, mut opening) = match (saved, last) {
        (Some(opening), _) => (day, opening),
        (None, Some(b)) => (b[0], if b[2] != 0 { b[3] } else { b[4] }),
        (None, None) => (day, 0),
    };
    let mut sums = vec![vec![0; 2]; KINDS];
    let [mut cash, mut bank] = [[0; 2]; 2];
    for r in money {
        let Some(at) = side(r[1], r[2]) else { continue };
        let (out, amount) = match r[1] {
            SALE | COLLECTION => (0, r[3]),
            CORRECTION => (0, -r[3]),
            _ => (1, r[3]),
        };
        if r[0] == day {
            sums[r[1] as usize][at] += r[3];
            [&mut cash, &mut bank][at][out] += amount;
        } else if at == 0 && r[0] > after && r[0] < day {
            opening += if out == 0 { amount } else { -amount };
        }
    }
    let owed = bills.iter().filter(|b| b[6] != 0).map(|b| {
        // Money that came on a credit bill later belongs to the day it came.
        let paid = if b[4] != 0 && b[5] != 0 {
            0
        } else if b[3] != 0 || b[2] == 0 && b[4] == 0 {
            b[0]
        } else {
            b[1].min(b[0])
        };
        (b[0] - paid).max(0)
    });
    let day = vec![opening, opening + cash[0] - cash[1], cash[0], bank[0], cash[1], bank[1], owed.sum()];
    [vec![day], sums].concat()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_day() {
        let money: Vec<Vec<i64>> = (0..8).flat_map(|kind| (0..4).map(move |mode| vec![5, kind, mode, 10i64.pow(mode as u32)])).collect();
        let out = day_book(5, Some(7), &[], &[], &money);
        assert_eq!(out[1..], [[101, 10], [101, 10], [101, 10], [1, 10], [101, 1010], [101, 10], [101, 1010], [101, 1010]]);
        // A correction is less sales; the five kinds after it, but a collection, are money out.
        assert_eq!(out[0], [7, 7 + 1 - 505, 1, 10, 505, 3050, 0]);
    }

    #[test]
    fn the_opening() {
        let books = [vec![1, 1, 1, 500, 900], vec![2, 1, 0, 0, 300], vec![3, 0, 1, 9_999, 9_999], vec![5, 1, 1, 7, 7], vec![6, 1, 1, 8, 8]];
        let money = [[1, 0, 0, 1_000], [2, 0, 0, 2_000], [3, 0, 0, 40], [3, 4, 0, 5], [4, 1, 0, 1], [4, 0, 1, 70], [5, 3, 0, 600], [6, 0, 0, 4_000]].map(|r| r.to_vec());
        let opening = |saved, books: &[Vec<i64>]| day_book(5, saved, books, &[], &money)[0][..2].to_vec();
        assert_eq!(opening(None, &books), [334, 934]); // 300 closed on the 2nd, + 40 - 5 - 1
        assert_eq!(opening(None, &books[..1]), [2_534, 3_134]); // counted 500, not its closing 900
        assert_eq!(opening(None, &books[2..]), [0, 600]);
        assert_eq!(opening(Some(-20), &books), [-20, 580]);
    }

    #[test]
    fn owed_on_the_days_bills() {
        for (bill, owed) in [
            ([100, 40, 1, 0, 1, 0, 1], 60),
            ([100, 40, 1, 0, 1, 1, 1], 100), // the 40 came later
            ([100, 100, 1, 1, 1, 1, 1], 100),
            ([100, 0, 1, 1, 0, 0, 1], 0),
            ([100, 0, 0, 0, 0, 0, 1], 0), // an old cash bill, no figure
            ([100, 0, 0, 0, 1, 0, 1], 100),
            ([100, 130, 1, 0, 0, 0, 1], 0),
            ([100, 0, 1, 0, 0, 0, 0], 0), // voided
        ] {
            assert_eq!(day_book(1, None, &[], &[bill.to_vec()], &[])[0][6], owed, "{bill:?}");
        }
    }
}
