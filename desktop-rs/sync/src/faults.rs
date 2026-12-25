//! What the network part writes into the till's log file: where it failed, the HTTP status and the
//! server's code. Never the server's own words: they can name a customer or an amount. The screens
//! show them.

/// Behind these stand the server's words, in every text of this crate that holds them: `HTTP 400: `,
/// and what `api::classify` says of a "no" without a refusal.
const NO: &str = "without a refusal: ";

/// `why` without the server's words.
pub fn for_the_log(why: &str) -> String {
    let at = why.match_indices("HTTP ").find_map(|(i, _)| {
        let end = i + "HTTP ".len() + 3;
        let status = why.get(end - 3..end)?;
        (status.bytes().all(|b| b.is_ascii_digit()) && why[end..].starts_with(": ")).then_some(end)
    });
    let no = why.find(NO).map(|i| i + NO.len() - 2);
    let Some(end) = [at, no].into_iter().flatten().min() else { return why.into() };
    let words = &why[end + 2..];
    match code(words) {
        Some(c) => format!("{} ({c})", &why[..end]),
        None => why[..end].into(),
    }
}

/// `TILL_BILL_INVALID: ...` or `... (invalid_credentials)`.
fn code(words: &str) -> Option<&str> {
    let like = |s: &&str, letter: fn(&u8) -> bool| s.len() <= 64 && s.contains('_') && s.bytes().all(|b| b == b'_' || b.is_ascii_digit() || letter(&b));
    let first = words.split([':', ' ']).next().filter(|s| like(s, u8::is_ascii_uppercase));
    let last = || words.strip_suffix(')').and_then(|w| w.rsplit_once(" (")).map(|(_, c)| c).filter(|s| like(s, u8::is_ascii_lowercase));
    first.or_else(last)
}

/// Into the log, when it is not what was said before.
pub fn note(before: &str, now: &str) {
    if !now.is_empty() && now != before {
        log::warn!("network: {}", for_the_log(now));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_status_and_the_code_stay_the_servers_words_go() {
        for (why, said) in [
            ("till_register: HTTP 400: DEVICE_LIMIT: 3 of 3 for A Shop", "till_register: HTTP 400 (DEVICE_LIMIT)"),
            ("sign-in refused: HTTP 422: words of A Name (new_code)", "sign-in refused: HTTP 422 (new_code)"),
            ("HTTP 409: A Name owes 1,250.00", "HTTP 409"),
            ("HTTP 500: ", "HTTP 500"),
            ("the server answered no without a refusal: A Name owes 1,250.00", "the server answered no without a refusal"),
            ("reading the shop's data: HTTP 503: an HTML page (proxy or gateway)", "reading the shop's data: HTTP 503"),
            // a code is one word with an underscore, nothing that could be a name
            ("HTTP 400: RAMESH: owes", "HTTP 400"),
            ("HTTP 400: gone (Ramesh)", "HTTP 400"),
            ("HTTP 400: \u{d30}\u{d2e}\u{d47}\u{d36}\u{d4d}", "HTTP 400"),
        ] {
            assert_eq!(for_the_log(why), said);
        }
    }

    #[test]
    fn the_tills_own_words_stay_whole() {
        for w in ["could not connect: connection refused", "HTTP 200 with an unreadable answer", "HTTP 200, answer cut off: end of file", "HTTP ", "HTTP \u{d30}\u{d2e}", "not linked to a shop"] {
            assert_eq!(for_the_log(w), w);
        }
    }
}
