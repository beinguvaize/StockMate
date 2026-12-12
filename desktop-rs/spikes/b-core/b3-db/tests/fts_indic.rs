//! Product search with Malayalam, Hindi and Tamil names: word-prefix search through the
//! Indic-safe FTS5 tokenizer, mid-word search through the trigram index / LIKE fallback,
//! and a negative control proving the old default tokenizer gets it wrong.

use b3_db::db::{open, open_with, search, SearchKind};
use b3_db::rusqlite::{params, Connection};

const PRODUCTS: &[(&str, &str)] = &[
    ("ml-coconut-oil", "വെളിച്ചെണ്ണ 1 ലി"),
    ("ml-chilli", "മുളകുപൊടി"),
    ("ml-turmeric", "മഞ്ഞൾപ്പൊടി"),
    ("ml-coriander", "മല്ലിപ്പൊടി"),
    ("ml-matta", "കുത്തരി മട്ട"),
    ("hi-basmati", "बासमती चावल"),
    ("hi-arhar", "अरहर दाल"),
    ("hi-moong", "मूंग दाल"),
    ("hi-chilli", "लाल मिर्च पाउडर"),
    ("hi-turmeric", "हल्दी पाउडर"),
    ("ta-ponni", "பொன்னி அரிசி"),
    ("ta-coconut-oil", "தேங்காய் எண்ணெய்"),
    ("ta-chilli", "மிளகாய் தூள்"),
    ("ta-turmeric", "மஞ்சள் தூள்"),
    ("ta-coriander", "கொத்தமல்லி"),
    ("en-basmati", "Basmati Rice 5 kg"),
];

fn shop(c: &Connection) {
    for (id, name) in PRODUCTS {
        c.execute("INSERT INTO products (id, name, price_paise) VALUES (?1, ?2, 100)", params![id, name]).unwrap();
    }
}

fn ids(kind: SearchKind, mut got: (SearchKind, Vec<String>), want: &[&str], q: &str) {
    got.1.sort();
    let mut w: Vec<String> = want.iter().map(|s| s.to_string()).collect();
    w.sort();
    assert_eq!(got.0, kind, "search kind for {q:?}");
    assert_eq!(got.1, w, "results for {q:?}");
}

#[test]
fn word_prefix_search_malayalam_hindi_tamil() {
    let c = open(":memory:", None).unwrap();
    shop(&c);
    let p = |q: &str, want: &[&str]| ids(SearchKind::Prefix, search(&c, q, 50).unwrap(), want, q);
    // Malayalam: a consonant + vowel sign prefix must not widen to every word starting with the consonant.
    p("മു", &["ml-chilli"]);
    p("മ", &["ml-chilli", "ml-turmeric", "ml-coriander", "ml-matta"]);
    p("മഞ്ഞ", &["ml-turmeric"]);
    p("വെളി", &["ml-coconut-oil"]);
    p("കുത്ത", &["ml-matta"]);
    // Hindi: prefix of the second word, anusvara, two-word query.
    p("दा", &["hi-arhar", "hi-moong"]);
    p("मूं", &["hi-moong"]);
    p("मूंग दा", &["hi-moong"]);
    p("पाउ", &["hi-chilli", "hi-turmeric"]);
    p("मि", &["hi-chilli"]);
    // Tamil: vowel-sign prefixes (மி vs ம), pulli (virama) inside the prefix.
    p("மி", &["ta-chilli"]);
    p("தூ", &["ta-chilli", "ta-turmeric"]);
    p("எண்ண", &["ta-coconut-oil"]);
    p("பொன்", &["ta-ponni"]);
    // English still works, case-insensitively.
    p("basm", &["en-basmati"]);
}

#[test]
fn mid_word_search_malayalam_hindi_tamil() {
    let c = open(":memory:", None).unwrap();
    shop(&c);
    let inf = |q: &str, want: &[&str]| ids(SearchKind::Infix, search(&c, q, 50).unwrap(), want, q);
    // Malayalam: "-പ്പൊടി" (powder, doubled) sits inside two names; "പൊടി" inside all three.
    inf("പ്പൊടി", &["ml-turmeric", "ml-coriander"]);
    inf("പൊടി", &["ml-chilli", "ml-turmeric", "ml-coriander"]);
    // Hindi: inside बासमती and मिर्च.
    inf("मती", &["hi-basmati"]);
    inf("र्च", &["hi-chilli"]);
    // Tamil: inside பொன்னி, எண்ணெய், கொத்தமல்லி (not the Malayalam മല്ലി: different script).
    inf("ன்னி", &["ta-ponni"]);
    inf("மல்லி", &["ta-coriander"]);
    inf("ண்ணெ", &["ta-coconut-oil"]);
}

#[test]
fn short_mid_word_falls_back_to_like() {
    let c = open(":memory:", None).unwrap();
    shop(&c);
    let like = |q: &str, want: &[&str]| ids(SearchKind::Like, search(&c, q, 50).unwrap(), want, q);
    // 2 code points: too short for trigrams.
    like("ൾപ", &["ml-turmeric"]);
    like("ल्", &["hi-turmeric"]);
    like("ளக", &["ta-chilli"]);
}

#[test]
fn hostile_input_does_not_break_the_query() {
    let c = open(":memory:", None).unwrap();
    shop(&c);
    for q in ["\"", "*", "(", "दा\"l", "NEAR(", "a OR b", "%", "_", "\\"] {
        search(&c, q, 50).unwrap_or_else(|e| panic!("query {q:?} failed: {e}"));
    }
    assert!(search(&c, "%", 50).unwrap().1.is_empty(), "% is literal, not a wildcard");
}

#[test]
fn prefix_results_equal_brute_force_for_every_prefix() {
    // Every word-prefix (in code points) of every product word: FTS result set must equal
    // a plain scan of "some whitespace-separated word starts with this prefix".
    let c = open(":memory:", None).unwrap();
    shop(&c);
    let mut checked = 0;
    for (_, name) in PRODUCTS {
        for word in name.split_whitespace() {
            let cps: Vec<char> = word.chars().collect();
            for n in 1..=cps.len() {
                let pre: String = cps[..n].iter().collect();
                let pre_l = pre.to_lowercase();
                let mut want: Vec<&str> = PRODUCTS.iter()
                    .filter(|(_, nm)| nm.split_whitespace().any(|w| w.to_lowercase().starts_with(&pre_l)))
                    .map(|(id, _)| *id).collect();
                want.sort();
                let (kind, mut got) = search(&c, &pre, 50).unwrap();
                got.sort();
                assert_eq!(kind, SearchKind::Prefix, "prefix {pre:?} fell through to {kind:?}");
                assert_eq!(got, want, "prefix {pre:?}");
                checked += 1;
            }
        }
    }
    assert!(checked > 150, "checked {checked} prefixes");
}

#[test]
fn negative_control_old_default_tokenizer_overmatches() {
    // The tokenizer the spike started with. Vowel signs / virama are separators, so "മു"
    // is really a search for words starting with "മ".
    let c = open_with(":memory:", None, "unicode61 remove_diacritics 2").unwrap();
    shop(&c);
    let (_, mut got) = search(&c, "മു", 50).unwrap();
    got.sort();
    assert_ne!(got, vec!["ml-chilli".to_string()], "old tokenizer unexpectedly correct");
    assert!(got.len() > 1, "old tokenizer over-matches: {got:?}");
    let (_, got) = search(&c, "மி", 50).unwrap();
    assert!(got.len() > 1, "old tokenizer over-matches Tamil: {got:?}");
}
