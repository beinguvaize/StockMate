//! Exact money arithmetic.
//!
//! STORED values are integers: paise (i64), quantities in milli-units (i64),
//! tax rates in basis points (1800 = 18%). Intermediate figures are exact
//! rationals (i128 / i128), rounded ONCE at the grain the web/server rounds at,
//! half away from zero like Postgres ROUND(numeric, 2).

use std::cmp::Ordering;
use std::ops::{Add, Div, Mul, Neg, Sub};

#[derive(Clone, Copy, Debug)]
pub struct Q {
    n: i128,
    d: i128,
}

fn gcd(mut a: i128, mut b: i128) -> i128 {
    a = a.abs();
    b = b.abs();
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    a.max(1)
}

impl Q {
    pub fn new(n: i128, d: i128) -> Q {
        assert!(d != 0, "zero denominator");
        let s = if d < 0 { -1 } else { 1 };
        let g = gcd(n, d);
        Q { n: s * n / g, d: s * d / g }
    }
    pub fn int(n: i128) -> Q {
        Q { n, d: 1 }
    }
    pub fn zero() -> Q {
        Q::int(0)
    }
    pub fn paise(p: i64) -> Q {
        Q::new(p as i128, 100)
    }
    /// Parse a decimal as typed ("12.5", "-0.333", "", "1e3" not accepted). Empty -> 0 (JS Number('') is 0).
    pub fn parse(s: &str) -> Option<Q> {
        let s = s.trim();
        if s.is_empty() {
            return Some(Q::zero());
        }
        let (neg, body) = match s.strip_prefix('-') {
            Some(b) => (true, b),
            None => (false, s),
        };
        let (ip, fp) = body.split_once('.').unwrap_or((body, ""));
        if !ip.chars().all(|c| c.is_ascii_digit()) || !fp.chars().all(|c| c.is_ascii_digit()) {
            return None;
        }
        let mut n: i128 = 0;
        for c in ip.chars().chain(fp.chars()) {
            n = n * 10 + (c as i128 - '0' as i128);
        }
        let d = 10i128.pow(fp.len() as u32);
        Some(Q::new(if neg { -n } else { n }, d))
    }
    pub fn is_zero(&self) -> bool {
        self.n == 0
    }
    pub fn max(self, o: Q) -> Q {
        if self >= o { self } else { o }
    }
    pub fn min(self, o: Q) -> Q {
        if self <= o { self } else { o }
    }
    /// Round half away from zero to a multiple of 1/scale; returns the integer count of 1/scale units.
    pub fn round_to(&self, scale: i128) -> i128 {
        let num = self.n * scale;
        let q = num / self.d;
        let r = num % self.d;
        if 2 * r.abs() >= self.d { q + num.signum() } else { q }
    }
    /// Round half away from zero to the paisa.
    pub fn paise_r(&self) -> i64 {
        self.round_to(100) as i64
    }
    /// JS Math.round on the exact value: half toward +infinity, to whole rupees.
    pub fn js_round_rupees(&self) -> i128 {
        let fl = self.n.div_euclid(self.d);
        let r = Q::new(self.n.rem_euclid(self.d), self.d);
        if r >= Q::new(1, 2) { fl + 1 } else { fl }
    }
    pub fn to_f64(&self) -> f64 {
        self.n as f64 / self.d as f64
    }
}

impl PartialEq for Q {
    fn eq(&self, o: &Q) -> bool {
        self.n * o.d == o.n * self.d
    }
}
impl PartialOrd for Q {
    fn partial_cmp(&self, o: &Q) -> Option<Ordering> {
        (self.n * o.d).partial_cmp(&(o.n * self.d))
    }
}
impl Add for Q {
    type Output = Q;
    fn add(self, o: Q) -> Q {
        let g = gcd(self.d, o.d);
        Q::new(self.n * (o.d / g) + o.n * (self.d / g), self.d / g * o.d)
    }
}
impl Sub for Q {
    type Output = Q;
    fn sub(self, o: Q) -> Q {
        self + (-o)
    }
}
impl Neg for Q {
    type Output = Q;
    fn neg(self) -> Q {
        Q { n: -self.n, d: self.d }
    }
}
impl Mul for Q {
    type Output = Q;
    fn mul(self, o: Q) -> Q {
        let g1 = gcd(self.n, o.d);
        let g2 = gcd(o.n, self.d);
        Q::new((self.n / g1) * (o.n / g2), (self.d / g2) * (o.d / g1))
    }
}
impl Div for Q {
    type Output = Q;
    fn div(self, o: Q) -> Q {
        assert!(o.n != 0, "divide by zero");
        self * Q::new(o.d, o.n)
    }
}

#[cfg(test)]
mod t {
    use super::*;
    #[test]
    fn rounding() {
        assert_eq!(Q::parse("12.345").unwrap().paise_r(), 1235);
        assert_eq!(Q::parse("1.005").unwrap().paise_r(), 101);
        assert_eq!(Q::parse("-1.005").unwrap().paise_r(), -101);
        assert_eq!(Q::parse("0.125").unwrap().paise_r(), 13);
        assert_eq!(Q::parse("2.5").unwrap().js_round_rupees(), 3);
        assert_eq!(Q::parse("-2.5").unwrap().js_round_rupees(), -2);
        assert!(Q::parse("0.1").unwrap() + Q::parse("0.2").unwrap() == Q::parse("0.3").unwrap());
    }
}
