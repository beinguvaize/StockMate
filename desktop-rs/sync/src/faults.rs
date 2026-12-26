//! What the network part writes into the till's log file: where it failed, the HTTP status and the
//! server's code when it is a known one. Never the server's own words: they can name a customer or an amount. The screens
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
    match &why[end + 2..] {
        "" => why[..end].into(),
        words => format!("{} ({})", &why[..end], code(words)),
    }
}

/// The codes that are written down. One that is not here is "other": a word that only looks like a code
/// can be a name (`KUMAR_STORES`).
const KNOWN: [&str; 51] = [
    // the till's own functions on the server (migrations 20270184 and later, the key's function)
    "ACCESS_DENIED", "BILL_NO_INVALID", "BILL_NO_TAKEN", "BILL_NO_UNKNOWN_SERIES", "BILL_NO_WRONG_YEAR",
    "DEVICE_INVALID", "DEVICE_LIMIT", "DUPLICATE_DIFFERS", "REFUND_CUT", "REFUND_OVER_CREDIT", "SERVER_REFUSED",
    "TILL_BILL_INVALID", "TILL_BILL_SERIES_MISMATCH", "TILL_CUSTOMER_UNKNOWN", "TILL_DEVICE_UNKNOWN",
    "TILL_EXCEPTION_UNKNOWN", "TILL_LOCATION_UNKNOWN", "TILL_PRODUCT_UNKNOWN", "TILL_RETURN_NOT_ON_BILL",
    "TILL_RETURN_ON_VOID", "TILL_RETURN_TOO_MANY", "TILL_SALE_ID_TAKEN", "TILL_SALE_UNKNOWN", "TILL_SHIFT_UNKNOWN",
    "TILL_UNPAID_NEEDS_CUSTOMER", "TOTAL_DIFFERS", "TILL_KEY_BAD_KEY", "TILL_KEY_BAD_REQUEST",
    "TILL_KEY_DEVICE_UNKNOWN", "TILL_KEY_SERVER_ERROR", "TILL_KEY_WRAP_KEY_MISSING",
    // the rules of the shop's plan and of the bills
    "CREDIT_LIMIT_EXCEEDED", "NEGATIVE_STOCK_BLOCKED", "PLAN_BILL_LIMIT", "PLAN_USER_LIMIT",
    // the sign-in server
    "bad_jwt", "email_not_confirmed", "email_provider_disabled", "invalid_credentials", "invalid_grant",
    "no_authorization", "over_request_rate_limit", "refresh_token_already_used", "refresh_token_not_found",
    "request_timeout", "session_expired", "session_not_found", "unexpected_failure", "user_banned",
    "user_not_found", "validation_failed",
];

fn known(code: &str) -> &'static str {
    KNOWN.into_iter().find(|k| *k == code).unwrap_or("other")
}

/// `TILL_BILL_INVALID: ...` or `... (invalid_credentials)`.
fn code(words: &str) -> &'static str {
    match known(words.split([':', ' ']).next().unwrap_or_default()) {
        "other" => words.strip_suffix(')').and_then(|w| w.rsplit_once(" (")).map_or("other", |(_, c)| known(c)),
        c => c,
    }
}

/// The lines for what is new among the faults that the screens show.
pub fn new_ones<const N: usize>(before: &[String; N], now: &[String; N]) -> Vec<String> {
    let mut lines: Vec<String> = Vec::new();
    for (b, n) in before.iter().zip(now) {
        let line = for_the_log(n);
        // the end of a sign-in stands in two places
        if !n.is_empty() && n != b && !lines.contains(&line) {
            lines.push(line);
        }
    }
    lines
}

/// A part of the shop's data (a table) that failed, said where it failed. `why` is what
/// `pull::PullError::Other` holds: `pull::answer` begins it with the status when the server refused.
pub fn part(name: &str, why: &str) -> String {
    if why.starts_with("HTTP ") {
        format!("{name}: {}", for_the_log(why))
    } else {
        format!("{name}: an answer that does not fit, or the data file on this PC")
    }
}

/// `parts` are [`part`]s. One line, so that the same ones at the next read are counted, not repeated.
pub fn not_read(parts: &[String]) -> Option<String> {
    (!parts.is_empty()).then(|| format!("not read: {}", parts.join("; ")))
}

/// `kind` is the waiting list's own word: sale, void, return ...
pub fn refused(kind: &str, code: &str) -> String {
    format!("the server refused a {kind} ({})", known(code))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_status_and_a_known_code_stay_the_servers_words_go() {
        for (why, said) in [
            ("till_register: HTTP 400: DEVICE_LIMIT: 3 of 3 for A Shop", "till_register: HTTP 400 (DEVICE_LIMIT)"),
            ("sign-in refused: HTTP 422: words of A Name (user_banned)", "sign-in refused: HTTP 422 (user_banned)"),
            ("HTTP 409: A Name owes 1,250.00", "HTTP 409 (other)"),
            ("HTTP 500: ", "HTTP 500"),
            ("the server answered no without a refusal: A Name owes 1,250.00", "the server answered no without a refusal (other)"),
            ("reading the shop's data: HTTP 503: an HTML page (proxy or gateway)", "reading the shop's data: HTTP 503 (other)"),
            // looks like a code, and may be a name
            ("HTTP 400: gone (ramesh_k)", "HTTP 400 (other)"),
            ("HTTP 400: KUMAR_STORES: owes", "HTTP 400 (other)"),
            ("HTTP 400: TILL_BILL_INVALID_RAMESH: x", "HTTP 400 (other)"),
            ("HTTP 400: \u{d30}\u{d2e}\u{d47}\u{d36}\u{d4d}", "HTTP 400 (other)"),
        ] {
            assert_eq!(for_the_log(why), said);
        }
    }

    #[test]
    fn a_refused_entry_gives_its_kind_and_a_known_code() {
        assert_eq!(refused("sale", "TILL_PRODUCT_UNKNOWN"), "the server refused a sale (TILL_PRODUCT_UNKNOWN)");
        assert_eq!(refused("return", "KUMAR_STORES"), "the server refused a return (other)");
    }

    #[test]
    fn what_was_not_read_is_one_line_with_every_part() {
        let parts = [part("clients", "HTTP 403: A Name"), part("bills", "bills: UNIQUE constraint failed at Kumar"), part("products", "no HTTP 400: Kumar")];
        assert_eq!(
            not_read(&parts).as_deref(),
            Some("not read: clients: HTTP 403 (other); bills: an answer that does not fit, or the data file on this PC; products: an answer that does not fit, or the data file on this PC")
        );
        assert_eq!(not_read(&[]), None);
    }

    #[test]
    fn only_what_is_new_and_once() {
        let s = |a: &str, b: &str, c: &str| [a, b, c].map(String::from);
        assert_eq!(new_ones(&s("", "old", ""), &s("HTTP 400: A Name", "old", "HTTP 400: A Name")), ["HTTP 400 (other)"]);
        assert_eq!(new_ones(&s("a", "", "b"), &s("", "", "c")), ["c"]);
    }

    #[test]
    fn the_tills_own_words_stay_whole() {
        for w in ["could not connect: connection refused", "HTTP 200 with an unreadable answer", "HTTP 200, answer cut off: end of file", "HTTP ", "HTTP \u{d30}\u{d2e}", "not linked to a shop"] {
            assert_eq!(for_the_log(w), w);
        }
    }
}
