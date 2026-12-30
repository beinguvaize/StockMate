//! "100g*onion": a weight typed as the scale shows it is the same bill as its decimal, in every place where a
//! quantity is typed, and is refused where it means nothing.
use super::gst_tests::{press, Shop};
use super::*;
use crate::drive::{sample_clock, start, Driver};
use crate::store::{MemoryStore, SqlStore};
use slint::platform::Key as SK;
use slint::{ComponentHandle, Model};

/// Items with units that the sample shop has not: (code, name, unit, loose).
const MORE: [(&str, &str, &str, bool); 5] = [
    ("OIL", "Coconut oil loose", "Ltr", true),
    ("SPICE", "Saffron", "GM", true),
    ("CLOTH", "Curtain cloth", "MTR", true),
    ("OLD", "Jaggery old row", "", true),
    ("BIG", "Tiles", "SQFT", false),
];

fn shop() -> SqlStore {
    let s = MemoryStore::sample();
    for (code, name, unit, loose) in MORE {
        s.conn().execute("INSERT INTO products (name, code, rate, tax_bp, stock_milli, cost, loose, unit) VALUES (?1, ?2, 22000, 500, 900000, 100, ?3, ?4)", (name, code, loose, unit)).unwrap();
    }
    s
}

fn billing_on(s: SqlStore) -> Driver {
    let d = start(Box::new(s), sample_clock());
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Return);
    assert_eq!(d.h.till.borrow().screen, Screen::Billing);
    d
}

fn billing() -> Driver {
    billing_on(shop())
}

fn lines(d: &Driver) -> Vec<(String, i64)> {
    d.h.till.borrow().bill.lines.iter().map(|l| (l.code.clone(), l.qty)).collect()
}

/// What `typed` puts on an empty bill.
fn one(d: &Driver, typed: &str) -> Option<i64> {
    d.add(typed);
    let got = lines(d);
    d.key(SK::Escape);
    if !got.is_empty() {
        d.key(SK::Delete);
    }
    assert!(lines(d).is_empty() && d.h.till.borrow().search.is_empty(), "{typed}");
    got.first().map(|l| l.1)
}

fn words(d: &Driver, m: Msg, arg: &str) -> String {
    d.ui.global::<crate::Words>().invoke_msg(m as i32, arg.into()).into()
}

#[test]
fn a_typed_weight_is_its_decimal() {
    let d = billing();
    for (typed, qty) in [
        // as before
        ("0.1*onion loose", 100),
        ("3*sugar 1", 3_000),
        ("0.5*curtain", 500),
        ("0.5*jaggery old", 500),
        ("onion loose", 1_000),
        ("100g*onion loose", 100),
        ("100 g*onion loose", 100),
        (" 100 G * onion loose", 100),
        ("250gm*onion loose", 250),
        ("250 GM*onion loose", 250),
        ("1.5kg*onion loose", 1_500),
        ("1.5 Kg*onion loose", 1_500),
        ("2kg*onion loose", 2_000),
        ("1g*onion loose", 1),
        ("200ml*coconut oil loose", 200),
        ("1.5L*coconut oil loose", 1_500),
        // sold by the gram
        ("100g*saffron", 100_000),
        ("0.5kg*saffron", 500_000),
    ] {
        assert_eq!(one(&d, typed), Some(qty), "{typed}");
    }
}

#[test]
fn a_weight_that_means_nothing_is_refused_in_words() {
    let d = billing();
    for (typed, want) in [
        ("500g*sugar 1", "Sugar 1 kg is sold in whole units."),
        ("1000g*sugar 1", "Sugar 1 kg is sold in whole units."),
        ("2kg*sugar 1", "Sugar 1 kg is sold in whole units."),
        ("100g*tiles", "Tiles is sold in whole units."),
        ("100g*coconut oil loose", "Coconut oil loose is sold by litre. Type ml or l."),
        ("1kg*coconut oil loose", "Coconut oil loose is sold by litre. Type ml or l."),
        ("100ml*onion loose", "Onion loose (kg) is sold by kilo. Type g or kg."),
        ("0.5g*onion loose", "The smallest weight is 1 g."),
        ("0g*onion loose", "The smallest weight is 1 g."),
        ("0kg*onion loose", "The smallest weight is 1 g."),
        ("100.5g*onion loose", "The smallest weight is 1 g."),
        ("0.5ml*coconut oil loose", "The smallest amount is 1 ml."),
        ("0l*coconut oil loose", "The smallest amount is 1 ml."),
        // the till has no weight for these; a plain number works (above)
        ("100g*curtain", "The till has no weight unit for Curtain cloth. Type a number, like 0.5."),
        ("100g*jaggery old", "The till has no weight unit for Jaggery old row. Type a number, like 0.5."),
    ] {
        d.h.till.borrow_mut().toast = None;
        d.typ(typed);
        d.key(SK::Return);
        let said = match &d.h.till.borrow().toast {
            Some(Toast::Msg(m, a)) => words(&d, *m, a),
            x => panic!("{typed}: {x:?}"),
        };
        assert_eq!((said.as_str(), lines(&d).len()), (want, 0), "{typed}");
        d.key(SK::Escape);
    }
    // not a weight: it is looked for, as before
    for typed in ["100gg*onion loose", "g*onion loose", "1.2345kg*onion loose", "1234567g*onion loose", "10-g*onion loose"] {
        assert_eq!(one(&d, typed), None, "{typed}");
    }
}

/// The bill, and every byte that is sent of it, but for the ids that are new each time.
#[test]
fn a_typed_weight_sends_what_its_decimal_sends() {
    let sent = |typed: &[&str]| {
        let d = billing();
        for t in typed {
            d.add(t);
        }
        let bill = d.h.till.borrow().bill.clone();
        d.key(SK::F10);
        d.key(SK::Return);
        let t = d.h.till.borrow();
        assert!(t.bill.is_empty(), "{:?}", t.msg);
        let b = t.store.recent_bills(1).remove(0);
        let text: String = t.store.file().unwrap().conn().query_row("SELECT payload FROM outbox WHERE kind = 'sale'", [], |r| r.get(0)).unwrap();
        assert!(text.contains(&b.id));
        // an id is 36 long, of hex digits and four "-"
        let mut out = String::new();
        let mut rest = text.as_str();
        while let Some(c) = rest.chars().next() {
            let id = rest.get(..36).is_some_and(|x| x.matches('-').count() == 4 && x.chars().all(|c| c == '-' || c.is_ascii_hexdigit()));
            out.push_str(if id { "ID" } else { &rest[..c.len_utf8()] });
            rest = &rest[if id { 36 } else { c.len_utf8() }..];
        }
        (bill, out)
    };
    let decimal = sent(&["0.1*onion loose", "1.5*potato", "0.2*coconut oil loose"]);
    assert_eq!(decimal, sent(&["0.1*onion loose", "1.5*potato", "0.2*coconut oil loose"]), "the comparison itself");
    assert_ne!(decimal.1, sent(&["0.1*onion loose", "1.5*potato", "0.201*coconut oil loose"]).1, "the comparison itself");
    assert_eq!(sent(&["100g*onion loose", "1.5 kg*potato", "200ml*coconut oil loose"]), decimal);
}

#[test]
fn a_weight_in_the_quantity_box_and_in_f4() {
    for f4 in [false, true] {
        let d = billing();
        let type_in = |q: &str| {
            d.key(if f4 { SK::F4 } else { SK::Tab });
            d.typ(q);
            d.key(SK::Return);
        };
        let open = || d.h.till.borrow().qty_edit.is_some() || d.h.till.borrow().dialog == Dialog::Qty;
        let why = || {
            let t = d.h.till.borrow();
            match &t.toast {
                Some(Toast::Msg(m, a)) if !f4 => words(&d, *m, a),
                _ => words(&d, t.msg.0, &t.msg.1),
            }
        };
        d.add("onion loose");
        for (q, qty) in [("0.75", 750), ("100g", 100), ("250 GM", 250), ("1.5kg", 1_500), ("750g", 750)] {
            type_in(q);
            assert_eq!((lines(&d)[0].1, open()), (qty, false), "{q} f4={f4}");
        }
        for (q, want) in [("100ml", "Onion loose (kg) is sold by kilo. Type g or kg."), ("0.5g", "The smallest weight is 1 g.")] {
            type_in(q);
            assert_eq!((lines(&d)[0].1, open(), why()), (750, true, want.to_string()), "{q} f4={f4}");
            d.key(SK::Escape);
        }
        // half a word is no quantity, and a letter that starts none is not typed
        type_in("100k");
        assert_eq!((lines(&d)[0].1, open()), (750, true));
        d.key(SK::Escape);
        type_in("2x");
        assert_eq!((lines(&d)[0].1, open()), (2_000, false));
        d.key(SK::Delete);
        d.add("sugar 1");
        type_in("500g");
        assert_eq!((lines(&d)[0].1, open(), why()), (1_000, true, "Sugar 1 kg is sold in whole units.".to_string()), "f4={f4}");
    }
}

#[test]
fn what_is_weighed_comes_first_when_a_weight_is_typed() {
    let d = billing();
    let codes = || d.h.till.borrow().drop.iter().map(|p| p.code.clone()).collect::<Vec<_>>();
    d.typ("sugar");
    let before = codes();
    assert_eq!(before[0], "SUG-1");
    d.key(SK::Escape);
    d.typ("0.5*sugar");
    assert_eq!(codes(), before, "a plain number changes nothing");
    d.key(SK::Escape);
    d.typ("100g*sugar");
    assert_eq!((codes()[0].as_str(), codes().len()), ("SUG-LOOSE", before.len()));
    d.key(SK::Return);
    assert_eq!(lines(&d), [("SUG-LOOSE".to_string(), 100)]);
}

/// The one loose item behind 60 packets that fit the word as well, in each of the ways an item is looked for.
#[test]
fn the_weighed_one_is_found_behind_many_packets() {
    let s = shop();
    for i in 0..60 {
        s.conn().execute("INSERT INTO products (name, code, rate, tax_bp) VALUES (?1, ?2, 100, 0)", (format!("Zeqa packet {i}"), format!("T{i}"))).unwrap();
    }
    s.conn().execute("INSERT INTO products (name, code, rate, tax_bp, loose, unit) VALUES ('Zeqa dust from the big box in the back', 'TEA-L', 100, 0, 1, 'KG')", []).unwrap();
    let d = billing_on(s);
    for word in ["zeqa", "eqa", "qa"] {
        d.typ(&format!("100g*{word}"));
        assert_eq!((d.h.till.borrow().drop[0].code.as_str(), d.h.till.borrow().drop_total), ("TEA-L", 61), "{word}");
        d.key(SK::Escape);
    }
}

#[test]
fn the_screen_shows_the_weight_below_one() {
    let d = billing();
    for q in ["0.2*onion loose", "1.5*potato", "2*tomato loose", "0.2*coconut oil loose", "0.5*saffron", "0.5*curtain", "sugar 1"] {
        d.add(q);
    }
    let small: Vec<(String, String)> = d.s().get_lines().iter().map(|l| (l.qty.into(), l.small.into())).collect();
    let want = [("0.2", "200 g"), ("1.5", ""), ("2", ""), ("0.2", "200 ml"), ("0.5", ""), ("0.5", ""), ("1", "")];
    assert_eq!(small, want.map(|(a, b)| (a.to_string(), b.to_string())));
    // the hint under the list says what Enter adds
    for (typed, adds) in [("onion", ""), ("3*onion", ""), ("100g*onion", "100 g"), ("250 GM*onion", "250 g"), ("1.50kg*onion", "1.5 kg"), ("200ML*coconut", "200 ml"), ("1l*coconut", "1 l")] {
        d.typ(typed);
        assert_eq!(d.s().get_drop_adds(), adds, "{typed}");
        d.key(SK::Escape);
    }
}

/// "100g*cocoil": the weighed one is first of the near matches too, and none is added before it is picked.
#[test]
fn a_weight_before_words_run_together() {
    let d = billing();
    d.typ("100ml*cocoil");
    assert_eq!((d.h.till.borrow().drop[0].code.as_str(), d.s().get_drop_cur()), ("OIL", -1));
    assert!(d.h.till.borrow().drop_total > 1);
    d.key(SK::Return);
    assert_eq!((lines(&d).len(), d.h.till.borrow().search.as_str()), (0, "100ml*cocoil"));
    d.key(SK::DownArrow);
    d.key(SK::Return);
    assert_eq!(lines(&d), [("OIL".to_string(), 100)]);
}

/// The shop makes a packet a loose item while it is on a bill: the line stays a packet.
#[test]
fn a_line_that_was_added_whole_stays_whole() {
    let d = billing();
    d.add("sugar 1");
    d.h.till.borrow().store.file().unwrap().conn().execute("UPDATE products SET loose = 1, unit = 'KG' WHERE code = 'SUG-1'", []).unwrap();
    for f4 in [false, true] {
        d.key(if f4 { SK::F4 } else { SK::Tab });
        d.typ("500g");
        d.key(SK::Return);
        d.key(SK::Escape);
        assert_eq!(lines(&d), [("SUG-1".to_string(), 1_000)], "f4={f4}");
    }
}

/// A till that was linked before the unit was kept: it knows none until it has read the products once more, and
/// asks for a plain number until then.
#[test]
fn an_old_file_takes_grams_once_the_products_are_read_again() {
    let shop = Shop::with("grams-old-file", |s| s.add_product("p2", "Loose dal", "100.00", "0", None, "kg", "10"));
    shop.as_version_9();
    let mut t = shop.till();
    let add = |t: &mut Till, typed: &str| {
        t.toast = None;
        t.search_edited(typed);
        press(t, Key::Enter);
        t.search_edited("");
        (t.bill.lines.iter().map(|l| l.qty).sum::<i64>(), t.toast.clone())
    };
    assert_eq!(add(&mut t, "100g*loose dal"), (0, Some(Toast::Msg(Msg::NoWeightUnit, "Loose dal".into()))));
    assert_eq!(add(&mut t, "0.1*loose dal").0, 100);
    let _h = shop.online();
    let end = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while t.store.search_products("loose dal", 1).0[0].unit.is_none() {
        assert!(std::time::Instant::now() < end, "never read again");
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    assert_eq!(add(&mut t, "250g*loose dal").0, 350);
}
