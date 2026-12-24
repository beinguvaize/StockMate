//! Barcodes: EAN-13 and Code 128, as rows of bars and gaps.
//!
//! A label must scan as exactly what the product has stored. So a right EAN-13 is drawn as one, and
//! everything else as Code 128. (The web draws twelve digits as an EAN-13 and adds a check digit; the
//! scanner then gives thirteen, and the product with its twelve is not found.)

use std::collections::HashSet;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Ean13,
    Code128,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Barcode {
    pub kind: Kind,
    pub value: String,
    /// Widths of bar, gap, bar, gap, ... in modules, beginning and ending with a bar.
    pub widths: Vec<u8>,
}

impl Barcode {
    /// None: empty, or it has letters that Code 128 does not have (it has those of a plain English
    /// keyboard only).
    pub fn new(value: &str) -> Option<Barcode> {
        if is_ean13(value) {
            return Some(Barcode { kind: Kind::Ean13, value: value.into(), widths: ean13(value.as_bytes()) });
        }
        let plain = !value.is_empty() && value.bytes().all(|b| (32..127).contains(&b));
        plain.then(|| Barcode { kind: Kind::Code128, value: value.into(), widths: code128(value.as_bytes()) })
    }

    /// Without the empty space beside it.
    pub fn modules(&self) -> u32 {
        self.widths.iter().map(|w| u32::from(*w)).sum()
    }

    /// Empty space a scanner needs to the left and right, in modules.
    pub fn quiet(&self) -> (u32, u32) {
        match self.kind {
            Kind::Ean13 => (11, 7),
            Kind::Code128 => (10, 10),
        }
    }
}

/// The last digit of an EAN-13, for its first twelve.
pub fn check_digit(first12: &[u8]) -> u8 {
    let sum: u32 = first12.iter().enumerate().map(|(i, b)| u32::from(b - b'0') * if i % 2 == 0 { 1 } else { 3 }).sum();
    b'0' + ((10 - sum % 10) % 10) as u8
}

pub fn is_ean13(value: &str) -> bool {
    let b = value.as_bytes();
    b.len() == 13 && b.iter().all(u8::is_ascii_digit) && check_digit(&b[..12]) == b[12]
}

/// Codes for products without one: EAN-13 in the range for use inside a shop (20 to 29).
///
/// `scales` are the two digits that the shop's weighing scale begins with: a label with the same two
/// would be read as a weight or a price. `random` gives any numbers. None: no beginning is left.
pub fn new_codes(count: usize, taken: &HashSet<String>, scales: &[&str], mut random: impl FnMut() -> u64) -> Option<Vec<String>> {
    // 21 last: labels made on the web begin with it
    let begin = ["29", "28", "27", "26", "25", "24", "23", "20", "22", "21"].into_iter().find(|p| !scales.contains(p))?;
    let mut out: Vec<String> = Vec::new();
    let mut new = HashSet::new();
    while out.len() < count {
        let mut code = format!("{begin}{:010}", random() % 10_000_000_000);
        code.push(check_digit(code.as_bytes()) as char);
        if !taken.contains(&code) && new.insert(code.clone()) {
            out.push(code);
        }
    }
    Some(out)
}

/// Left-hand digits with an odd number of dark modules: gap, bar, gap, bar.
const EAN: [[u8; 4]; 10] = [[3, 2, 1, 1], [2, 2, 2, 1], [2, 1, 2, 2], [1, 4, 1, 1], [1, 1, 3, 2], [1, 2, 3, 1], [1, 1, 1, 4], [1, 3, 1, 2], [1, 2, 1, 3], [3, 1, 1, 2]];
/// Which of digits 2 to 7 are drawn the other way round (bit 5 = digit 2): this is the first digit.
const EAN_FIRST: [u8; 10] = [0b000000, 0b001011, 0b001101, 0b001110, 0b010011, 0b011001, 0b011100, 0b010101, 0b010110, 0b011010];

fn ean13(v: &[u8]) -> Vec<u8> {
    let first = EAN_FIRST[usize::from(v[0] - b'0')];
    let mut w = vec![1, 1, 1];
    for (i, d) in v[1..7].iter().enumerate() {
        let mut p = EAN[usize::from(d - b'0')];
        if first >> (5 - i) & 1 == 1 {
            p.reverse();
        }
        w.extend(p);
    }
    w.extend([1, 1, 1, 1, 1]);
    for d in &v[7..] {
        w.extend(EAN[usize::from(d - b'0')]);
    }
    w.extend([1, 1, 1]);
    w
}

const START_B: u8 = 104;
const START_C: u8 = 105;
const TO_B: u8 = 100;
const TO_C: u8 = 99;

/// ISO/IEC 15417: letters in set B, longer runs of digits two by two in set C.
fn code128(v: &[u8]) -> Vec<u8> {
    let digits = |at: usize| v[at..].iter().take_while(|b| b.is_ascii_digit()).count();
    let mut codes: Vec<u8> = Vec::new();
    let mut in_c = false;
    let mut i = 0;
    while i < v.len() {
        let run = digits(i);
        // worth the change: 4 at either end, 6 in the middle; or the whole value is two digits
        let at_an_end = i == 0 || i + run == v.len();
        let worth = run >= if at_an_end { 4 } else { 6 } || (i == 0 && run == 2 && v.len() == 2);
        // of an odd run at the start the last digit is left for set B, of a later one the first
        if !in_c && worth && (codes.is_empty() || run % 2 == 0) {
            codes.push(if codes.is_empty() { START_C } else { TO_C });
            in_c = true;
        }
        if in_c && run >= 2 {
            codes.push((v[i] - b'0') * 10 + v[i + 1] - b'0');
            i += 2;
            continue;
        }
        if in_c || codes.is_empty() {
            codes.push(if codes.is_empty() { START_B } else { TO_B });
            in_c = false;
        }
        codes.push(v[i] - 32);
        i += 1;
    }
    let sum: u32 = codes.iter().enumerate().map(|(i, c)| u32::from(*c) * i.max(1) as u32).sum();
    codes.push((sum % 103) as u8);
    let mut w: Vec<u8> = codes.iter().flat_map(|c| CODE128[usize::from(*c)].bytes().map(|b| b - b'0')).collect();
    w.extend([2, 3, 3, 1, 1, 1, 2]);
    w
}

#[rustfmt::skip]
const CODE128: [&str; 106] = [
    "212222", "222122", "222221", "121223", "121322", "131222", "122213", "122312", "132212", "221213",
    "221312", "231212", "112232", "122132", "122231", "113222", "123122", "123221", "223211", "221132",
    "221231", "213212", "223112", "312131", "311222", "321122", "321221", "312212", "322112", "322211",
    "212123", "212321", "232121", "111323", "131123", "131321", "112313", "132113", "132311", "211313",
    "231113", "231311", "112133", "112331", "132131", "113123", "113321", "133121", "313121", "211331",
    "231131", "213113", "213311", "213131", "311123", "311321", "331121", "312113", "312311", "332111",
    "314111", "221411", "431111", "111224", "111422", "121124", "121421", "141122", "141221", "112214",
    "112412", "122114", "122411", "142112", "142211", "241211", "221114", "413111", "241112", "134111",
    "111242", "121142", "121241", "114212", "124112", "124211", "411212", "421112", "421211", "212141",
    "214121", "412121", "111143", "111341", "131141", "114113", "114311", "411113", "411311", "113141",
    "114131", "311141", "411131", "211412", "211214", "211232",
];

#[cfg(test)]
mod tests {
    use super::*;

    /// Reads Code 128 back by the rules of the reader, not of `code128`.
    fn read128(w: &[u8]) -> Option<String> {
        let (body, stop) = w.split_at(w.len() - 7);
        assert_eq!(stop, [2, 3, 3, 1, 1, 1, 2]);
        let codes: Vec<u8> = body.chunks(6).map(|c| CODE128.iter().position(|p| p.bytes().map(|b| b - b'0').eq(c.iter().copied())).map(|p| p as u8)).collect::<Option<_>>()?;
        let (check, codes) = codes.split_last()?;
        let sum: u32 = u32::from(codes[0]) + codes.iter().enumerate().skip(1).map(|(i, c)| i as u32 * u32::from(*c)).sum::<u32>();
        assert_eq!(sum % 103, u32::from(*check));
        let mut c_set = match codes[0] { START_B => false, START_C => true, _ => return None };
        let mut out = String::new();
        for c in &codes[1..] {
            match (c_set, *c) {
                (true, TO_B) => c_set = false,
                (true, n) if n < 100 => out += &format!("{n:02}"),
                (false, TO_C) => c_set = true,
                (false, n) if n < 95 => out.push((n + 32) as char),
                _ => return None,
            }
        }
        Some(out)
    }

    fn random() -> impl FnMut() -> u64 {
        let mut x = 0x9E37_79B9_7F4A_7C15u64;
        move || {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x
        }
    }

    #[test]
    fn the_tables_are_sound() {
        for (i, p) in CODE128.iter().enumerate() {
            assert_eq!(p.bytes().map(|b| b - b'0').sum::<u8>(), 11, "{i}");
            assert_eq!(p.bytes().step_by(2).map(|b| b - b'0').sum::<u8>() % 2, 0, "{i}: dark modules");
            assert_eq!(CODE128.iter().filter(|q| *q == p).count(), 1, "{i}");
        }
        for (i, p) in EAN.iter().enumerate() {
            assert_eq!((p.iter().sum::<u8>(), (p[1] + p[3]) % 2), (7, 1), "{i}");
        }
    }

    #[test]
    fn what_is_drawn_is_what_is_stored() {
        let all: String = (32u8..127).map(char::from).collect();
        let mut r = random();
        let mut values: Vec<String> = ["1", "12", "123", "1234", "12345", "123456789012", "2100000000014", "A", "A1234", "A12345", "1234A", "12345A", "AB123456CD", "AB12345CD", "AB1234567CD", " x ", &all].map(String::from).into();
        for _ in 0..20_000 {
            let n = 1 + r() % 20;
            values.push((0..n).map(|_| if r() % 4 < 3 { (b'0' + (r() % 10) as u8) as char } else { (32 + (r() % 95) as u8) as char }).collect());
        }
        for v in values {
            let b = Barcode::new(&v).unwrap();
            if b.kind == Kind::Code128 {
                assert_eq!(read128(&b.widths).as_ref(), Some(&v));
            }
        }
        // digits two by two: 12 of them are 6 signs, with start, check and stop
        assert_eq!(Barcode::new("123456789012").unwrap().modules(), 11 * 8 + 13);
        assert_eq!(Barcode::new("12345").unwrap().modules(), 11 * 6 + 13);
        for none in ["", "കടല", "a\tb", "₹5", "a\u{a0}b"] {
            assert_eq!(Barcode::new(none), None, "{none:?}");
        }
    }

    #[test]
    fn an_ean13() {
        // 4006381333931, drawn out in the EAN article of Wikipedia among others
        let b = Barcode::new("4006381333931").unwrap();
        let bits: String = b.widths.iter().enumerate().map(|(i, w)| if i % 2 == 0 { "1" } else { "0" }.repeat(usize::from(*w))).collect();
        let want = ["101", "0001101", "0100111", "0101111", "0111101", "0001001", "0110011", "01010", "1000010", "1000010", "1000010", "1110100", "1000010", "1100110", "101"].concat();
        assert_eq!((b.kind, b.modules()), (Kind::Ean13, 95));
        assert_eq!(bits, want);
        for other in ["4006381333932", "400638133393", "0400638133393", "40063813339311", "400638133393A"] {
            assert_eq!(Barcode::new(other).unwrap().kind, Kind::Code128, "{other}");
        }
    }

    #[test]
    fn new_codes_are_new_and_not_a_scales() {
        let first = new_codes(500, &HashSet::new(), &[], random()).unwrap();
        assert!(first.iter().all(|c| is_ean13(c) && c.starts_with("29")));
        let taken: HashSet<String> = first.iter().cloned().collect();
        assert_eq!(taken.len(), 500);
        // the same "random" numbers again
        let second = new_codes(500, &taken, &["20", "21", "22"], random()).unwrap();
        assert!(second.iter().all(|c| !taken.contains(c)));
        assert!(new_codes(3, &taken, &["29", "28"], random()).unwrap().iter().all(|c| c.starts_with("27")));
        let all: Vec<String> = (20..30).map(|n| n.to_string()).collect();
        assert_eq!(new_codes(1, &taken, &all.iter().map(String::as_str).collect::<Vec<_>>(), random()), None);
    }
}
