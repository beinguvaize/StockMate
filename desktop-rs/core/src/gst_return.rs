//! The figures of a GST return period, added up and set off. For the browser binding, as a
//! second opinion on the GSTR-3B and GSTR-1 screens (`utils/gstReporting.js`,
//! `reports/gstr3bScreen.js`, `reports/GSTR1Report.jsx`).
//!
//! The set-off copies the server's `gst_setoff` (migration 20270169: Sec 49(5) with Rule 88A);
//! the rest is the web's own adding up. Which bills belong in the period, and the GST on each,
//! are given. Only agreement is checked here: whether the return is right in law is for the
//! shop's accountant. All money is in paise, already rounded, so nothing is rounded again.

/// IGST, CGST, SGST/UTGST, cess.
pub type Heads = [i64; 4];
const I: usize = 0;
const C: usize = 1;
const S: usize = 2;
const X: usize = 3;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SetOff {
    /// The tax to pay: more credit reversed than claimed is added to it, tax below zero is none.
    pub owed: Heads,
    /// Paid with credit, by the tax it paid.
    pub paid: Heads,
    /// Paid with credit, by the credit it came out of.
    pub used: Heads,
    pub cash: Heads,
    /// Credit carried to the next period.
    pub left: Heads,
}

/// Pays the period's tax with its credit. IGST credit goes first: to IGST, then to what the
/// CGST and SGST credits cannot cover, then to the rest of both. CGST and SGST credit pay
/// their own tax and then IGST, never each other. Cess pays cess.
pub fn set_off(tax: Heads, credit: Heads) -> SetOff {
    let mut r = SetOff::default();
    for h in [I, C, S, X] {
        r.owed[h] = tax[h].max(0) + (-credit[h]).max(0);
        r.left[h] = credit[h].max(0);
    }
    r.cash = r.owed;
    let gap = |h: usize| (r.owed[h] - r.left[h]).max(0);
    let all = i64::MAX;
    for (from, to, most) in [
        (I, I, all), (I, C, gap(C)), (I, S, gap(S)), (I, C, all), (I, S, all),
        (C, C, all), (C, I, all), (S, S, all), (S, I, all), (X, X, all),
    ] {
        let pays = r.left[from].min(r.cash[to]).min(most);
        r.left[from] -= pays;
        r.cash[to] -= pays;
        r.used[from] += pays;
        r.paid[to] += pays;
    }
    r
}

fn sum(row: &[i64]) -> i64 {
    row.iter().sum()
}

/// Rows added up, column by column.
fn total(rows: &[Vec<i64>], columns: usize) -> Vec<i64> {
    (0..columns).map(|n| rows.iter().map(|r| r[n]).sum()).collect()
}

fn less(a: &[i64], b: &[i64]) -> Vec<i64> {
    a.iter().zip(b).map(|(a, b)| a - b).collect()
}

fn heads(row: &[i64]) -> Heads {
    [row[I], row[C], row[S], row[X]]
}

/// GSTR-3B. `outward`: 3.1 (a) to (e), each `[taxable, IGST, CGST, SGST, cess]`; `inter`: 3.2,
/// `[taxable, IGST]`; `credit`: before returns, after them, and not claimable, by head;
/// `gstr1`: GSTR-1's bills and the returns, each `[taxable, IGST, CGST, SGST]`.
///
/// Gives, in order: 3.1 added up; 3.2 added up; owed, paid with credit, credit used, cash, credit
/// left (by head); the sum of each of those five; credit reversed; the sum of the net credit and
/// of what is not claimable; then GSTR-1 beside 3.1 for taxable value, IGST, CGST, SGST and all
/// tax: `[GSTR-1, 3.1, difference, 1 when under a rupee apart]`.
pub fn gstr3b(outward: &[Vec<i64>], inter: &[Vec<i64>], credit: &[Vec<i64>], gstr1: &[Vec<i64>]) -> Vec<Vec<i64>> {
    let (taxed, before, net) = (&outward[0], &credit[0], &credit[1]);
    let s = set_off(heads(&taxed[1..]), heads(net));
    let steps = [s.owed, s.paid, s.used, s.cash, s.left];
    let mut out = vec![total(outward, 5), total(inter, 2)];
    out.extend(steps.map(|h| h.to_vec()));
    out.push(steps.map(|h| sum(&h)).to_vec());
    out.push(less(before, net));
    out.push(vec![sum(net), sum(&credit[2])]);
    // GSTR-1 has no table of returns yet, so they come off here; nil-rated sales are in it.
    let bills = less(&gstr1[0], &gstr1[1]);
    let books = [taxed[0] + outward[2][0], taxed[1], taxed[2], taxed[3]];
    let pairs = [0, 1, 2, 3].map(|n| (bills[n], books[n]));
    for (a, b) in pairs.into_iter().chain([(sum(&bills[1..]), sum(&books[1..]))]) {
        out.push(vec![a, b, a - b, ((a - b).abs() < 100) as i64]);
    }
    out
}

/// A bill to an unregistered customer in another state is listed on its own above this.
const LARGE: i64 = 25_000_000;

/// GSTR-1. `bills`: `[registered, other state, value, taxable, IGST, CGST, SGST]`; `rates`, a
/// bill's parts by GST rate: `[bill, place, rate, taxable, IGST, CGST, SGST]`, places and rates
/// as the caller numbers them; `hsn`: `[taxable, IGST, CGST, SGST]`.
///
/// Gives, in order: the bills added up; B2B and B2CL added up, `[bills, value, taxable, IGST,
/// CGST, SGST]`; B2CS and HSN added up, `[rows, taxable, IGST, CGST, SGST, all of it]`; each
/// bill's table (0 B2B, 1 B2CL, 2 B2CS); each HSN row's value with tax; then the B2CS rows,
/// first seen first: `[other state, place, rate, parts, taxable, IGST, CGST, SGST]`.
pub fn gstr1(bills: &[Vec<i64>], rates: &[Vec<i64>], hsn: &[Vec<i64>]) -> Vec<Vec<i64>> {
    let table: Vec<i64> = bills.iter().map(|b| if b[0] != 0 { 0 } else if b[1] != 0 && b[2] > LARGE { 1 } else { 2 }).collect();
    let mut sums = vec![vec![0; 6]; 3];
    for (b, t) in bills.iter().zip(&table) {
        for to in [0, 1 + *t as usize] {
            if let Some(to) = sums.get_mut(to) {
                to[0] += 1;
                to[1..].iter_mut().zip(&b[2..]).for_each(|(sum, v)| *sum += v);
            }
        }
    }
    let mut small: Vec<Vec<i64>> = Vec::new();
    for r in rates.iter().filter(|r| table[r[0] as usize] == 2) {
        // Within the state there is one place.
        let other = bills[r[0] as usize][1];
        let key = [other, if other != 0 { r[1] } else { 0 }, r[2]];
        let n = small.iter().position(|g| g[..3] == key).unwrap_or_else(|| {
            small.push([&key[..], &[0; 5]].concat());
            small.len() - 1
        });
        small[n][3] += 1;
        small[n][4..].iter_mut().zip(&r[3..]).for_each(|(sum, v)| *sum += v);
    }
    let parts: Vec<Vec<i64>> = small.iter().map(|g| g[4..].to_vec()).collect();
    for rows in [&parts[..], hsn] {
        let t = total(rows, 4);
        sums.push([&[rows.len() as i64], &t[..], &[sum(&t)]].concat());
    }
    sums.push(table);
    sums.push(hsn.iter().map(|h| sum(h)).collect());
    sums.extend(small);
    sums
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_servers_own_cases() {
        // The self-check in migration 20270169: tax, credit, cash, credit left.
        for (tax, credit, cash, left) in [
            ([0, 100, 100, 0], [150, 60, 60, 0], [0; 4], [0, 60, 10, 0]),
            ([0, 100, 100, 0], [100, 100, 0, 0], [0; 4], [0; 4]),
            ([0, 0, 100, 0], [0, 100, 0, 0], [0, 0, 100, 0], [0, 100, 0, 0]),
            ([100, 10, 10, 0], [0, 60, 70, 0], [0; 4], [0, 0, 10, 0]),
            ([0; 4], [0; 4], [0; 4], [0; 4]),
            ([10, 10, 10, 5], [100, 100, 100, 100], [0; 4], [70, 100, 100, 95]),
            ([0, 0, 0, 50], [100, 100, 100, 20], [0, 0, 0, 30], [100, 100, 100, 0]),
            ([0, 50, 50, 0], [0, -20, 10, 0], [0, 70, 40, 0], [0; 4]),
        ] {
            let s = set_off(tax, credit);
            assert_eq!((s.cash, s.left), (cash, left), "{tax:?} {credit:?}");
            for h in 0..4 {
                assert_eq!(s.owed[h], s.paid[h] + s.cash[h]);
                assert_eq!(credit[h].max(0), s.used[h] + s.left[h]);
            }
        }
        // Tax below zero owes nothing and is no credit.
        assert_eq!(set_off([-50, 30, 0, 0], [0; 4]).cash, [0, 30, 0, 0]);
    }

    #[test]
    fn a_monthly_return() {
        let none = vec![0; 5];
        let out = gstr3b(
            &[vec![100_000, 1_000, 8_000, 8_000, 0], none.clone(), vec![5_000, 0, 0, 0, 0], none.clone(), none],
            &[vec![5_000, 900], vec![600, 100]],
            &[vec![500, 3_000, 3_000, 0], vec![500, 2_800, 2_700, 0], vec![0, 40, 40, 0]],
            &[vec![106_000, 1_000, 8_200, 8_100], vec![1_000, 0, 100, 100]],
        );
        assert_eq!(out[..2], [vec![105_000, 1_000, 8_000, 8_000, 0], vec![5_600, 1_000]]);
        assert_eq!(out[2..7], [[1_000, 8_000, 8_000, 0], [500, 2_800, 2_700, 0], [500, 2_800, 2_700, 0], [500, 5_200, 5_300, 0], [0; 4]]);
        assert_eq!(out[7..10], [vec![17_000, 6_000, 6_000, 11_000, 0], vec![0, 200, 300, 0], vec![6_000, 80]]);
        assert_eq!(out[10..], [[105_000, 105_000, 0, 1], [1_000, 1_000, 0, 1], [8_100, 8_000, 100, 0], [8_000, 8_000, 0, 1], [17_100, 17_000, 100, 0]]);
    }

    #[test]
    fn a_bill_goes_to_one_table() {
        let bill = |reg, other, value| vec![reg, other, value, 100, 18, 0, 0];
        let part = |n, place, rate| vec![n, place, rate, 100, 18, 0, 0];
        let out = gstr1(
            &[bill(1, 1, 118), bill(0, 1, LARGE + 1), bill(0, 1, LARGE), bill(0, 0, LARGE + 1), bill(0, 0, 118)],
            &[part(0, 1, 1800), part(1, 1, 1800), part(2, 1, 1800), part(3, 7, -1), part(4, 0, -1), part(4, 0, 0)],
            &[vec![100, 0, 9, 9], vec![50, 0, 0, 0]],
        );
        assert_eq!(out[5], [0, 1, 2, 2, 2]);
        assert_eq!(out[1..3], [[1, 118, 100, 18, 0, 0], [1, LARGE + 1, 100, 18, 0, 0]]);
        assert_eq!(out[3..5], [[3, 400, 72, 0, 0, 472], [2, 150, 0, 9, 9, 168]]);
        assert_eq!(out[6..], [vec![118, 50], vec![1, 1, 1800, 1, 100, 18, 0, 0], vec![0, 0, -1, 2, 200, 36, 0, 0], vec![0, 0, 0, 1, 100, 18, 0, 0]]);
    }
}
