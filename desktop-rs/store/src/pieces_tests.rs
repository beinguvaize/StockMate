//! "paroil" finds "Parachute Oil", and every search that found something before finds the same.
use crate::store::{MemoryStore, SqlStore, TillStore};
use std::collections::BTreeSet;

fn add(s: &SqlStore, names: &[&str]) {
    for n in names {
        s.conn().execute("INSERT INTO products (name, code, rate, tax_bp) VALUES (?1, 'X-' || ?1, 100, 0)", [n]).unwrap();
    }
}

fn names(s: &SqlStore, q: &str) -> Vec<String> {
    assert_eq!(s.search_products(q, 8), (vec![], 0), "{q}: found without it");
    s.search_near(q, 8, false).0.into_iter().map(|p| p.name).collect()
}

fn shop() -> SqlStore {
    let s = MemoryStore::sample();
    add(&s, &["Parachute Oil 500 ml bottle", "Parachute Oil 200 ml", "Parachute Oil", "Parle-G (biscuit) 200g", "ലൈഫ്ബോയ് സോപ്പ് 100g", "सनफ्लावर तेल 1 L"]);
    s
}

#[test]
fn words_begun_and_run_together_find_the_item() {
    let s = shop();
    for (typed, want) in [
        ("paroil", &["Parachute Oil", "Parachute Oil 200 ml", "Parachute Oil 500 ml bottle"][..]),
        ("PaROIL", &["Parachute Oil", "Parachute Oil 200 ml", "Parachute Oil 500 ml bottle"]),
        (" paroil ", &["Parachute Oil", "Parachute Oil 200 ml", "Parachute Oil 500 ml bottle"]),
        // a word may be left out, and a number may be short
        ("par200", &["Parachute Oil 200 ml", "Parle-G (biscuit) 200g"]),
        ("paroil5", &["Parachute Oil 500 ml bottle"]),
        ("parabot", &["Parachute Oil 500 ml bottle"]),
        ("parbis", &["Parle-G (biscuit) 200g"]),
        ("sunoil", &["Sunflower oil 1 L", "Sunflower oil 5 L"]),
        ("sunoil5", &["Sunflower oil 5 L"]),
        ("ലൈഫ്സോപ്പ്", &["ലൈഫ്ബോയ് സോപ്പ് 100g"]),
        ("ലൈസോ", &["ലൈഫ്ബോയ് സോപ്പ് 100g"]),
        ("सनतेल", &["सनफ्लावर तेल 1 L"]),
    ] {
        let got = names(&s, typed);
        assert_eq!(got.iter().filter(|n| !n.contains("premium")).collect::<Vec<_>>(), want.iter().collect::<Vec<_>>(), "{typed}");
        assert_eq!(s.search_near(typed, 1, false).0.len(), 1);
        assert_eq!(s.search_near(typed, 1, false).1, s.search_near(typed, 50, false).0.len(), "{typed}: the total is of all of them");
    }
}

/// 100 typed is 100 first and 1000 after it, also when the name with 1000 is the shorter one.
#[test]
fn a_number_typed_whole_comes_before_one_only_begun() {
    let s = MemoryStore::sample();
    add(&s, &["Parry Sugar 1000g", "Parry White Sugar 100 g", "Parry Brown Sugar 100g pack", "Parry Sugar 5 kg 1000 pcs", "Zed 10 Tablets 250", "Zed Tablets 1000"]);
    for (typed, want) in [
        ("parsug100", &["Parry White Sugar 100 g", "Parry Brown Sugar 100g pack", "Parry Sugar 1000g", "Parry Sugar 5 kg 1000 pcs"][..]),
        ("parsug1000", &["Parry Sugar 1000g", "Parry Sugar 5 kg 1000 pcs"]),
        // every number typed has to be whole
        ("parsug5100", &["Parry Sugar 5 kg 1000 pcs"]),
        ("zed10", &["Zed 10 Tablets 250", "Zed Tablets 1000"]),
        // no number typed: the shortest name first, as before
        ("parsug", &["Parry Sugar 1000g", "Parry White Sugar 100 g", "Parry Sugar 5 kg 1000 pcs", "Parry Brown Sugar 100g pack"]),
    ] {
        assert_eq!(names(&s, typed), want, "{typed}");
    }
    // what is sold loose stays first when a weight was typed
    s.conn().execute("UPDATE products SET loose = 1 WHERE name = 'Parry Sugar 1000g'", []).unwrap();
    assert_eq!(s.search_near("parsug100", 1, true).0[0].name, "Parry Sugar 1000g");
}

#[test]
fn what_is_not_words_begun_finds_nothing_as_before() {
    let s = shop();
    for typed in [
        "oilpar",       // not in the order of the name
        "pbottle",      // one letter of a word
        "paro",         // the last piece is one letter
        "parochute",    // a slip of the finger
        "chuteoil",     // the middle of a word
        "paroilx",      // more than the name has
        "parpar",       // one word twice
        "par oilx",     // with a space the words are what they were
        "12345678",     // a barcode
        "5002001234567",
        "zz", "zzq",
        &"paroil".repeat(2_000),
        "%%", "\"\"\"\"", "**ab", "--cd",
    ] {
        assert_eq!(names(&s, typed), [""; 0], "{typed}");
    }
    s.conn().execute("UPDATE products SET deleted = 1 WHERE name LIKE 'Parachute%'", []).unwrap();
    assert_eq!(names(&s, "paroil"), [""; 0]);
}

/// Every start and every middle of every word of the sample shop, its codes, and pairs of words: all found something
/// before. The hash was taken before the new step was there.
#[test]
fn a_search_that_found_something_gives_the_same_list_in_the_same_order() {
    use sha2::{Digest, Sha256};
    let s = MemoryStore::sample();
    let all: Vec<(String, String)> = s.conn().prepare("SELECT name, code FROM products ORDER BY id").unwrap().query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(Result::unwrap).collect();
    let mut typed = BTreeSet::new();
    for (name, code) in &all {
        typed.insert(code.clone());
        let words: Vec<Vec<char>> = name.split_whitespace().map(|w| w.chars().collect()).collect();
        for w in &words {
            for from in 0..w.len() {
                for to in from + 1..=w.len() {
                    typed.insert(w[from..to].iter().collect());
                }
            }
        }
        for p in words.windows(2) {
            typed.insert(p.iter().map(|w| w[..w.len().min(3)].iter().collect::<String>()).collect::<Vec<_>>().join(" "));
        }
    }
    let (mut h, mut none) = (Sha256::new(), 0);
    for q in &typed {
        let (rows, total) = s.search_products(q, 8);
        none += usize::from(total == 0);
        if total > 0 {
            h.update(format!("{q}|{total}|{:?}\n", rows.iter().map(|p| p.id).collect::<Vec<_>>()));
        }
    }
    let hash: String = h.finalize().iter().take(8).map(|b| format!("{b:02x}")).collect();
    assert_eq!((typed.len(), none, hash.as_str()), (1_817, 0, "6a77e493ecb53023"));
}

/// `cargo test -p bookledger-store --release -- --ignored --nocapture twenty_thousand`
#[test]
#[ignore = "a measurement"]
fn the_time_of_a_key_with_twenty_thousand_products() {
    let s = MemoryStore::sample();
    let words = ["Parachute", "Sunflower", "Britannia", "Pathanjali", "Coconut", "Basmati", "Surf", "Santoor", "Sandal", "Parle", "Pears", "Panteen"];
    let kinds = ["Oil", "Soap", "Rice", "Biscuit", "Shampoo", "Powder", "Atta", "Cream", "Masala"];
    s.conn().execute_batch("BEGIN").unwrap();
    for i in 0..20_000usize {
        s.conn().execute("INSERT INTO products (name, code, rate, tax_bp) VALUES (?1, ?2, 100, 0)", (format!("{} {} {} {} g", words[i % 12], kinds[i / 12 % 9], words[i / 108 % 12], i), format!("C{i}"))).unwrap();
    }
    s.conn().execute_batch("COMMIT").unwrap();
    for q in ["p", "pa", "par", "paro", "paroi", "paroil", "paroil19", "sunoil", "sunsoappar", "zzzzzz", "paxxxx", "par oil"] {
        let mut t: Vec<_> = (0..41).map(|_| { let t = std::time::Instant::now(); let (_, n) = std::hint::black_box(s.search_products(q, 8)); if n == 0 { std::hint::black_box(s.search_near(q, 8, false)); } t.elapsed() }).collect();
        t.sort();
        println!("{q:<12} {:>6} found, {:>4} near, median {:?}, longest {:?}", s.search_products(q, 8).1, s.search_near(q, 8, false).1, t[20], t[40]);
    }
}
