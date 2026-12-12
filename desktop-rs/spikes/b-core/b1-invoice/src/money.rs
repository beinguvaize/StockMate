//! Paise helpers for the invoice spike (the exact engine lives in b3-db).

/// Round half away from zero of `num/den` (den > 0).
pub fn div_round(num: i128, den: i128) -> i128 {
    let q = num / den;
    let r = num % den;
    if 2 * r.abs() >= den { q + num.signum() } else { q }
}

/// 1234567.89 rupees -> "12,34,567.89" (Indian grouping, from paise).
pub fn inr(paise: i64) -> String {
    let neg = paise < 0;
    let p = paise.unsigned_abs();
    let rupees = (p / 100).to_string();
    let frac = p % 100;
    let grouped = if rupees.len() <= 3 {
        rupees
    } else {
        let (head, last3) = rupees.split_at(rupees.len() - 3);
        let mut parts: Vec<String> = Vec::new();
        let hb = head.as_bytes();
        let mut i = hb.len();
        while i > 0 {
            let s = i.saturating_sub(2);
            parts.push(head[s..i].to_string());
            i = s;
        }
        parts.reverse();
        format!("{},{}", parts.join(","), last3)
    };
    format!("{}{}.{:02}", if neg { "-" } else { "" }, grouped, frac)
}

const ONES: [&str; 20] = [
    "", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven",
    "Twelve", "Thirteen", "Fourteen", "Fifteen", "Sixteen", "Seventeen", "Eighteen", "Nineteen",
];
const TENS: [&str; 10] =
    ["", "", "Twenty", "Thirty", "Forty", "Fifty", "Sixty", "Seventy", "Eighty", "Ninety"];

fn two(n: u64) -> String {
    if n < 20 {
        ONES[n as usize].to_string()
    } else if n % 10 == 0 {
        TENS[(n / 10) as usize].to_string()
    } else {
        format!("{} {}", TENS[(n / 10) as usize], ONES[(n % 10) as usize])
    }
}

/// Same wording as the web's amountToWords (gstEngine.js), Indian system.
pub fn words(n: u64) -> String {
    let crore = n / 10_000_000;
    let lakh = (n / 100_000) % 100;
    let thousand = (n / 1000) % 100;
    let hundred = (n / 100) % 10;
    let rest = n % 100;
    let mut s = Vec::new();
    if crore > 0 { s.push(format!("{} Crore", two(crore))); }
    if lakh > 0 { s.push(format!("{} Lakh", two(lakh))); }
    if thousand > 0 { s.push(format!("{} Thousand", two(thousand))); }
    if hundred > 0 { s.push(format!("{} Hundred", ONES[hundred as usize])); }
    if rest > 0 {
        if !s.is_empty() { s.push("and".into()); }
        s.push(two(rest));
    }
    s.join(" ")
}

pub fn amount_in_words(paise: i64) -> String {
    let rupees = (paise / 100) as u64;
    let p = (paise % 100) as u64;
    if rupees == 0 && p == 0 {
        return "Rupees Zero Only".into();
    }
    let mut r = format!("Rupees {}", words(rupees));
    if p > 0 {
        r.push_str(&format!(" and {} Paise", words(p)));
    }
    r.push_str(" Only");
    r
}

#[cfg(test)]
mod t {
    use super::*;
    #[test]
    fn grouping() {
        assert_eq!(inr(0), "0.00");
        assert_eq!(inr(99999), "999.99");
        assert_eq!(inr(123456789), "12,34,567.89");
        assert_eq!(inr(1234567890123), "12,34,56,78,901.23");
    }
    #[test]
    fn w() {
        assert_eq!(amount_in_words(57500), "Rupees Five Hundred and Seventy Five Only");
        assert_eq!(amount_in_words(1_00_000_00), "Rupees One Lakh Only");
    }
}
