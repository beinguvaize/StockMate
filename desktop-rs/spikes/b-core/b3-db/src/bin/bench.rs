//! b3-bench <db_path> [key]
//! Loads 50,000 products (English + Malayalam + Hindi + Tamil names), then measures
//! FTS5 prefix search and barcode exact lookup, and checks FTS results against a
//! brute-force word-prefix scan. With a key (and built with --features sqlcipher)
//! the database is encrypted.

use rand::{rngs::StdRng, Rng, SeedableRng};
use std::time::{Duration, Instant};

const EN: &[&str] = &["Rice", "Sugar", "Salt", "Oil", "Soap", "Biscuit", "Tea", "Coffee", "Ghee", "Atta", "Dal", "Masala", "Shampoo", "Paste", "Noodles", "Milk", "Curd", "Bread", "Jam", "Pickle"];
const ML: &[&str] = &["വെള്ളം", "ക്ഷീരം", "എന്റെ", "പൂവൻപഴം", "കൺമഷി", "നൂൽ", "പയറുകൾ", "ശർക്കര", "അരി", "പഞ്ചസാര", "ഉപ്പ്", "വെളിച്ചെണ്ണ", "സോപ്പ്", "ചായ", "കാപ്പി", "നെയ്യ്", "മുളക്", "മല്ലി", "മഞ്ഞൾ", "പാൽ"];
const HI: &[&str] = &["क्षीर", "त्रिफला", "अर्क", "किशमिश", "श्री", "चावल", "चीनी", "नमक", "तेल", "साबुन", "चाय", "कॉफ़ी", "घी", "आटा", "दाल", "मसाला", "दूध", "दही", "अचार", "मिर्च"];
const TA: &[&str] = &["கொத்தமல்லி", "கைத்தறி", "ஸ்ரீ", "அரிசி", "சர்க்கரை", "உப்பு", "எண்ணெய்", "சோப்பு", "தேநீர்", "காபி", "நெய்", "பருப்பு", "மசாலா", "பால்", "தயிர்", "ஊறுகாய்", "மிளகாய்", "மஞ்சள்", "கடுகு", "சீரகம்"];
const BRAND: &[&str] = &["Milma", "Tata", "Aashirvaad", "Brahmins", "Eastern", "Nirapara", "Double Horse", "Saktthi", "Aachi", "Patanjali", "Amul", "Nestle"];

fn pct(v: &mut Vec<Duration>, p: f64) -> Duration {
    v.sort();
    v[((v.len() as f64 - 1.0) * p) as usize]
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let path = args.get(1).cloned().unwrap_or_else(|| "/tmp/b3.db".into());
    let key = args.get(2).cloned();
    for ext in ["", "-wal", "-shm"] { let _ = std::fs::remove_file(format!("{path}{ext}")); }
    let mut rng = StdRng::seed_from_u64(42);
    let t0 = Instant::now();
    let mut c = b3_db::db::open(&path, key.as_deref()).unwrap();
    let cipher: String = c.query_row("PRAGMA cipher_version", [], |r| r.get(0)).unwrap_or_else(|_| "none".into());
    let sqlite: String = c.query_row("SELECT sqlite_version()", [], |r| r.get(0)).unwrap();
    let mut names = Vec::with_capacity(50_000);
    let mut barcodes = Vec::with_capacity(50_000);
    {
        let tx = c.transaction().unwrap();
        {
            let mut st = tx.prepare("INSERT INTO products (id, name, barcode, hsn, price_paise, tax_bp, stock_milli) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)").unwrap();
            for i in 0..50_000u32 {
                let script = [EN, ML, HI, TA][(i % 4) as usize];
                let name = format!("{} {} {} {}g #{}", BRAND[rng.random_range(0..BRAND.len())], script[rng.random_range(0..script.len())], script[rng.random_range(0..script.len())], [50, 100, 250, 500, 1000][rng.random_range(0..5)], i);
                let bc = format!("890{:010}", 1_000_000_000u64 + i as u64 * 7919 % 9_000_000_000);
                st.execute(rusqlite::params![format!("P{i:05}"), name, bc, "1006", rng.random_range(100..500_000i64), [0, 500, 1200, 1800, 2800][rng.random_range(0..5)], 10_000i64]).unwrap();
                names.push(name);
                barcodes.push(bc);
            }
        }
        tx.commit().unwrap();
    }
    let load = t0.elapsed();
    c.execute_batch("INSERT INTO products_fts(products_fts) VALUES('optimize'); PRAGMA wal_checkpoint(TRUNCATE);").unwrap();

    // Prefix queries: 1..4 leading characters of a real word, per script.
    let mut report = format!("sqlite {sqlite}, cipher={cipher}, key={}\n50,000 products loaded in {:?}\n", key.is_some(), load);
    let mut correctness_checked = 0;
    for (label, words) in [("english", EN), ("malayalam", ML), ("hindi", HI), ("tamil", TA)] {
        let mut lat = vec![];
        let mut hits_total = 0usize;
        let mut st = c.prepare_cached("SELECT p.id, p.name FROM products_fts f JOIN products p ON p.rowid = f.rowid WHERE products_fts MATCH ?1 ORDER BY rank LIMIT 20").unwrap();
        let mut stc = c.prepare_cached("SELECT COUNT(*) FROM products_fts WHERE products_fts MATCH ?1").unwrap();
        for qn in 0..500 {
            let w = words[rng.random_range(0..words.len())];
            let chars: Vec<char> = w.chars().collect();
            let k = rng.random_range(2..=chars.len().min(5).max(2)).min(chars.len());
            let prefix: String = chars[..k].iter().collect();
            let m = format!("\"{prefix}\"*");
            let t = Instant::now();
            let rows: Vec<(String, String)> = st.query_map([&m], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|r| r.unwrap()).collect();
            lat.push(t.elapsed());
            hits_total += rows.len();
            if qn < 25 {
                // brute force: products with a whitespace-separated word starting with the prefix (case-insensitive)
                let pl = prefix.to_lowercase();
                let brute = names.iter().filter(|n| n.split(|ch: char| ch.is_whitespace() || ch == '#').any(|wd| wd.to_lowercase().starts_with(&pl))).count() as i64;
                let fts: i64 = stc.query_row([&m], |r| r.get(0)).unwrap();
                assert_eq!(fts, brute, "FTS count != brute force for {label} prefix {prefix}");
                for (_, n) in &rows { assert!(n.to_lowercase().contains(&pl), "{n} lacks {prefix}"); }
                correctness_checked += 1;
            }
        }
        report.push_str(&format!("prefix search {label:<10} 500 queries: p50 {:?} p95 {:?} max {:?} (avg {} hits, top-20)\n", pct(&mut lat, 0.5), pct(&mut lat, 0.95), pct(&mut lat, 1.0), hits_total / 500));
    }
    let mut lat = vec![];
    {
    let mut st = c.prepare_cached("SELECT id, price_paise FROM products WHERE barcode = ?1").unwrap();
    for _ in 0..10_000 {
        let i = rng.random_range(0..barcodes.len());
        let t = Instant::now();
        let id: String = st.query_row([&barcodes[i]], |r| r.get(0)).unwrap();
        lat.push(t.elapsed());
        assert_eq!(id, format!("P{i:05}"));
    }
    }
    report.push_str(&format!("barcode exact lookup 10,000 queries: p50 {:?} p95 {:?} max {:?}\n", pct(&mut lat, 0.5), pct(&mut lat, 0.95), pct(&mut lat, 1.0)));
    // Bills: 2,000 bills of 5 lines through save_bill (exact engine + outbox row, one transaction each).
    let t = Instant::now();
    for b in 0..2000 {
        let lines: Vec<b3_db::db::CartLine> = (0..5).map(|j| {
            let i = rng.random_range(0..names.len());
            b3_db::db::CartLine { product_id: format!("P{i:05}"), name: names[i].clone(), qty_milli: rng.random_range(1..5) * 1000, rate_paise: rng.random_range(100..50_000), tax_bp: [0, 500, 1800][j % 3] }
        }).collect();
        b3_db::db::save_bill(&mut c, &format!("bill-{b}"), "dev-A", b, &lines, if b % 3 == 0 { 1050 } else { 0 }, "Kerala", "Kerala").unwrap();
    }
    report.push_str(&format!("2,000 bills x 5 lines saved (one txn each, WAL, synchronous=NORMAL): {:?} ({:?}/bill)\n", t.elapsed(), t.elapsed() / 2000));
    c.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);").unwrap();
    drop(c);
    let size = std::fs::metadata(&path).unwrap().len();
    report.push_str(&format!("FTS correctness: {correctness_checked} prefix queries matched a brute-force scan exactly\nDB file size: {:.1} MB\n", size as f64 / 1_048_576.0));
    // Encrypted file must not contain plaintext names.
    let raw = std::fs::read(&path).unwrap();
    let plain = raw.windows("Aashirvaad".len()).any(|w| w == b"Aashirvaad");
    report.push_str(&format!("plaintext product name visible in file: {plain}\n"));
    print!("{report}");
}
