//! The bill and its totals live in `bookledger-core` (`core/src/bill.rs`). Kept here:
//! the tests that check the core's rule against the mock server's independent reference
//! (`tests/mock/reference.rs`), which belongs to the till.

pub use bookledger_core::bill::*;

#[cfg(test)]
mod tests {
    use super::*;

    fn l(id: u32, qty: i64, rate: i64, bp: u32) -> Line {
        Line { product_id: id, name: format!("p{id}"), code: String::new(), qty: qty * MILLI, loose: false, rate, tax_bp: bp, cost: 0 }
    }

    fn rl(qty_milli: i64, price_e4: i64, line_discount: i64, gst_bp: u32) -> RuleLine {
        RuleLine { qty_milli, price_e4, line_discount, gst_bp }
    }

    /// The case this rule exists for: several loose lines on an INCLUSIVE bill. Rounding
    /// each line first gives 22.63 + 16.58 = 39.21; the server rounds the exact
    /// 22.625 + 16.575 = 39.200 once.
    #[test]
    fn inclusive_loose_lines_round_once() {
        let loose = |id: u32, qty: i64, rate: i64, bp: u32| Line { product_id: id, name: format!("p{id}"), code: String::new(), qty, loose: true, rate, tax_bp: bp, cost: 0 };
        let b = Bill { lines: vec![loose(1, 500, 4_525, 500), loose(2, 500, 3_315, 500)], discount: 0, customer_id: None, mode: TaxMode::Inclusive };
        assert_eq!(b.lines.iter().map(Line::amount).sum::<i64>(), 3_921, "per line, the old way");
        let t = b.totals();
        assert_eq!((t.gross, t.total), (3_920, 3_920));
        // GST 39.20 × 5/105 = 1.8666.. -> 1.87; taxable 37.333.. -> 37.33
        assert_eq!((t.tax, t.taxable), (187, 3_733));
        // three loose lines at mixed rates with a bill discount
        let b = Bill {
            lines: vec![loose(1, 1_250, 4_599, 500), loose(2, 333, 12_345, 1200), loose(3, 2_005, 2_999, 1800), l(4, 2, 6_200, 500)],
            discount: 1_111,
            customer_id: None,
            mode: TaxMode::Inclusive,
        };
        let r = b.rule();
        // values: 57.4875, 41.10885, 60.12995, 124.00 -> subtotal 282.7263 -> 282.73
        assert_eq!(r.subtotal, 28_273);
        assert_eq!(r.total, 27_162); // ROUND(282.7263 − 11.11, 2) = 271.6163 -> 271.62
        assert_eq!(r.shares.iter().sum::<i64>(), 1_111);
        let reference = crate::mock::reference::till_bill_totals(
            &serde_json::json!([
                {"qty":"1.25","unit_price":"45.99","gst_rate":5},
                {"qty":"0.333","unit_price":"123.45","gst_rate":12},
                {"qty":"2.005","unit_price":"29.99","gst_rate":18},
                {"qty":"2","unit_price":"62.00","gst_rate":5}
            ]),
            crate::mock::reference::decimal("11.11").as_ref(),
            "INCLUSIVE",
        )
        .unwrap();
        let p = |x: &num_rational::BigRational| crate::mock::reference::paise(x).unwrap();
        assert_eq!((p(&reference.total), p(&reference.gst), p(&reference.taxable)), (r.total, r.gst, r.taxable));
    }

    /// Optional, not run by default: compares the till's rule with answers a REAL Postgres
    /// gave for `till_bill_totals` (the migration's own SQL). Set TILL_PG_CARTS (one JSON
    /// cart per line: {"id","mode","disc","lines":[[qty_milli, price_e4, line_disc, bp]]})
    /// and TILL_PG_OUT (tab-separated: id, subtotal, discount, taxable, gst, total,
    /// "rate|value|share;..." as Postgres printed them), then
    /// `cargo test --release -p bookledger-till -- --ignored real_postgres`.
    #[test]
    #[ignore]
    fn real_postgres_agrees() {
        use crate::mock::reference::decimal;
        use num_rational::BigRational;
        let (Ok(carts), Ok(out)) = (std::env::var("TILL_PG_CARTS"), std::env::var("TILL_PG_OUT")) else { panic!("set TILL_PG_CARTS and TILL_PG_OUT") };
        let carts = std::fs::read_to_string(carts).unwrap();
        let out = std::fs::read_to_string(out).unwrap();
        let e7 = |x: i128| BigRational::new(x.into(), (PAISA * 100).into());
        let pz = |x: i64| BigRational::new(x.into(), 100.into());
        let (mut n, mut bad) = (0, 0);
        for (c, o) in carts.lines().zip(out.lines()) {
            let v: serde_json::Value = serde_json::from_str(c).unwrap();
            let f: Vec<&str> = o.split('\t').collect();
            assert_eq!(v["id"].as_i64().unwrap().to_string(), f[0]);
            let lines: Vec<RuleLine> = v["lines"].as_array().unwrap().iter().map(|l| rl(l[0].as_i64().unwrap(), l[1].as_i64().unwrap(), l[2].as_i64().unwrap(), l[3].as_u64().unwrap() as u32)).collect();
            let mode = TaxMode::parse(v["mode"].as_str().unwrap());
            let r = server_rule(&lines, v["disc"].as_i64().unwrap(), mode);
            let d = |s: &str| decimal(s).unwrap();
            let mut ok = d(f[1]) == pz(r.subtotal) && d(f[2]) == e7(r.discount_exact) && d(f[3]) == pz(r.taxable) && d(f[4]) == pz(r.gst) && d(f[5]) == pz(r.total);
            for (i, part) in f[6].split(';').enumerate() {
                let x: Vec<&str> = part.split('|').collect();
                ok &= d(x[0]) == BigRational::new(r.rate_e4[i].into(), 10_000.into()) && d(x[1]) == e7(r.value[i]) && d(x[2]) == pz(r.shares[i]);
            }
            n += 1;
            if !ok {
                bad += 1;
                if bad <= 3 {
                    eprintln!("MISMATCH {o}\n  till {r:?}");
                }
            }
        }
        println!("real postgres: {n} carts, {bad} mismatches");
        assert!(n > 0 && bad == 0);
    }

    // ------------------------------------------------------------------ property test

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n.max(1)
        }
    }

    fn dec(v: i128, places: u32) -> String {
        let neg = v < 0;
        let a = v.unsigned_abs();
        let p = 10u128.pow(places);
        let s = if places == 0 { format!("{a}") } else { format!("{}.{:0w$}", a / p, a % p, w = places as usize) };
        if neg {
            format!("-{s}")
        } else {
            s
        }
    }

    /// Random carts through the till's rule and through the independent big-rational
    /// reference of the SQL (tests/mock/reference.rs): every figure must be equal.
    #[test]
    fn property_matches_the_independent_reference() {
        use crate::mock::reference::{paise, till_bill_totals, decimal};
        use num_rational::BigRational;
        const CASES: usize = 20_000;
        const RATES: [u32; 13] = [0, 10, 25, 100, 150, 300, 500, 600, 750, 1200, 1800, 2800, 4000];
        let mut g = Rng(0x00C0_FFEE_D00D_F00D);
        let (mut mismatches, mut loose_inclusive, mut capped, mut line_disc) = (0usize, 0usize, 0usize, 0usize);
        for case in 0..CASES {
            let mode = [TaxMode::Inclusive, TaxMode::Exclusive, TaxMode::None][case % 3];
            let n = 1 + g.below(12) as usize;
            let mut lines = Vec::new();
            let mut json = Vec::new();
            let mut loose_n = 0;
            for _ in 0..n {
                let loose = g.below(2) == 0;
                let qty = if loose { 1 + g.below(20_000) as i64 } else { 1000 * (1 + g.below(12) as i64) };
                loose_n += loose as usize;
                // whole paise mostly (the till's prices), sometimes 3-4 decimals (the SQL allows them)
                let price_e4 = match g.below(10) {
                    0 => g.below(10_000_000) as i64,
                    1 => 0,
                    _ => 100 * g.below(200_000) as i64,
                };
                let bp = RATES[g.below(RATES.len() as u64) as usize];
                // line discount: at most qty × price (in paise: 1000·L ≤ Q·P4/100)
                let max_ld = (qty as i128 * price_e4 as i128 / 100_000) as i64;
                let ld = if g.below(4) == 0 && max_ld > 0 { 1 + g.below(max_ld as u64) as i64 } else { 0 };
                line_disc += (ld > 0) as usize;
                lines.push(rl(qty, price_e4, ld, bp));
                let mut o = serde_json::json!({"qty": dec(qty as i128, 3), "unit_price": dec(price_e4 as i128, 4), "gst_rate": dec(bp as i128, 2)});
                if ld > 0 {
                    o["line_discount"] = serde_json::Value::String(dec(ld as i128, 2));
                }
                json.push(o);
            }
            let sub_paise: i128 = lines.iter().map(|l| l.qty_milli as i128 * l.price_e4 as i128).sum::<i128>() / PAISA;
            let disc = match g.below(5) {
                0 => 0,
                1 => (sub_paise + 1 + g.below(1000) as i128) as i64, // above the subtotal: capped
                _ => g.below(sub_paise.max(1) as u64 + 1) as i64,
            };
            capped += (disc as i128 > sub_paise) as usize;
            loose_inclusive += (mode == TaxMode::Inclusive && loose_n >= 2) as usize;
            let mine = server_rule(&lines, disc, mode);
            let want = till_bill_totals(&serde_json::Value::Array(json), decimal(&dec(disc as i128, 2)).as_ref(), mode.code()).expect("a valid cart");
            let e7 = |x: i128| BigRational::new(x.into(), (PAISA * 100).into());
            let ok = paise(&want.subtotal) == Some(mine.subtotal)
                && paise(&want.total) == Some(mine.total)
                && paise(&want.gst) == Some(mine.gst)
                && paise(&want.taxable) == Some(mine.taxable)
                && want.discount == e7(mine.discount_exact)
                && want.lines.iter().zip(0..).all(|(w, i)| {
                    w.rate == BigRational::new(mine.rate_e4[i].into(), 10_000.into()) && w.value == e7(mine.value[i]) && paise(&w.discount_share) == Some(mine.shares[i])
                });
            if !ok {
                mismatches += 1;
                if mismatches <= 3 {
                    eprintln!("MISMATCH case {case} mode {mode:?} disc {disc} lines {lines:?}\n  till {mine:?}\n  reference total {} gst {} taxable {}", want.total, want.gst, want.taxable);
                }
            }
        }
        println!("property: {CASES} carts, {mismatches} mismatches ({loose_inclusive} INCLUSIVE with 2+ loose lines, {capped} discount above the subtotal, {line_disc} line discounts)");
        assert_eq!(mismatches, 0);
        assert!(loose_inclusive > 2_000 && capped > 1_000 && line_disc > 10_000);
    }
}
