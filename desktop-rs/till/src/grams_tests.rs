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
        // half a word is no quantity, and neither is a letter that starts none
        type_in("100k");
        assert_eq!((lines(&d)[0].1, open()), (750, true));
        d.key(SK::Escape);
        type_in("2x");
        assert_eq!((lines(&d)[0].1, open()), (750, true));
        d.key(SK::Escape);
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
    for (typed, adds) in [("onion", ""), ("3*onion", ""), ("100g*onion", "100 g"), ("250 GM*onion", "250 g"), ("250gms*onion", "250 g"), ("2 LTRS*coconut", "2 l"), ("1.50kg*onion", "1.5 kg"), ("200ML*coconut", "200 ml"), ("1l*coconut", "1 l")] {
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

/// What the box shows and what it said, after `q` and Enter: (quantity on the line, box still open, words).
fn typed_in(d: &Driver, f4: bool, q: &str) -> (i64, bool, String) {
    d.h.till.borrow_mut().toast = None;
    d.key(if f4 { SK::F4 } else { SK::Tab });
    d.typ(q);
    d.key(SK::Return);
    let t = d.h.till.borrow();
    let said = match &t.toast {
        Some(Toast::Msg(m, a)) if !f4 => words(d, *m, a),
        _ if f4 && t.msg.0 != Msg::None => words(d, t.msg.0, &t.msg.1),
        // the red words on the line itself
        _ => match t.qty_edit.as_ref().map(|e| e.msg) {
            Some(QtyEditMsg::Bad) => NOT_ONE.into(),
            Some(QtyEditMsg::WholeOnly) => "Whole numbers only".into(),
            _ => String::new(),
        },
    };
    let got = (t.bill.lines[0].qty, t.qty_edit.is_some() || t.dialog == Dialog::Qty, said);
    drop(t);
    d.key(SK::Escape);
    got
}

/// What is no quantity stays in the box as it was typed and is refused: no key is left out of it in silence.
#[test]
fn a_quantity_box_reads_nothing_else_into_what_was_typed() {
    for f4 in [false, true] {
        let d = billing();
        d.add("onion loose");
        for q in ["1 000g", "1 000", "1kg500g", "1kg 500", "1,5kg", "1,5", "1234567", "1234567g", "0.1234", "1.2.3", "10-2", "1.5m"] {
            let (qty, open, _) = typed_in(&d, f4, q);
            assert_eq!((qty, open), (1_000, true), "{q} f4={f4}");
            d.key(if f4 { SK::F4 } else { SK::Tab });
            d.typ(q);
            let t = d.h.till.borrow();
            assert_eq!(t.qty_edit.as_ref().map_or(&t.q_qty, |e| &e.text), q, "shown as typed, f4={f4}");
            drop(t);
            d.key(SK::Escape);
        }
        for (q, qty) in [("123456", 123_456_000), ("1.234", 1_234), ("250gram", 250), ("5 kgs", 5_000), ("1", 1_000)] {
            assert_eq!(typed_in(&d, f4, q), (qty, false, String::new()), "{q} f4={f4}");
        }
        d.key(SK::Delete);
        d.add("sugar 1");
        assert_eq!((typed_in(&d, f4, "2.5").0, typed_in(&d, f4, "2.5").1), (1_000, true), "f4={f4}");
        assert_eq!(typed_in(&d, f4, "5 pcs"), (5_000, false, String::new()), "f4={f4}");
        d.key(SK::Delete);
        d.add("curtain");
        for (q, qty) in [("1.5m", 1_500), ("2 M", 2_000), ("2.5mtr", 2_500), ("3", 3_000)] {
            assert_eq!(typed_in(&d, f4, q), (qty, false, String::new()), "{q} f4={f4}");
        }
        assert_eq!(typed_in(&d, f4, "100g"), (3_000, true, "The till has no weight unit for Curtain cloth. Type a number, like 0.5.".into()), "f4={f4}");
    }
}

const NOT_ONE: &str = "Not a quantity";

/// (item, typed, the quantity in thousandths or why there is none). What stands after the number is a word that
/// the item can have, or the whole is refused: "50cm" was 50 metres, "2x5" was 25, "1O0" was 10.
const TYPED: [(&str, &[(&str, Result<i64, &str>)]); 4] = [
    (
        "curtain",
        &[
            ("50cm", Ok(500)),
            ("150 cm", Ok(1_500)),
            ("0.5 CM", Ok(5)),
            ("5mm", Ok(5)),
            ("2.5 mtrs", Ok(2_500)),
            ("3 metres", Ok(3_000)),
            ("1 meter", Ok(1_000)),
            ("1.5m", Ok(1_500)),
            ("0.05cm", Err(NOT_ONE)),
            ("0.5mm", Err(NOT_ONE)),
            ("50c", Err(NOT_ONE)),
            ("50 inch", Err(NOT_ONE)),
            ("5 pcs", Err(NOT_ONE)),
            ("5 nos", Err(NOT_ONE)),
            ("2x5", Err(NOT_ONE)),
        ],
    ),
    (
        "onion loose",
        &[
            ("5 kgs", Ok(5_000)),
            ("2 kilo", Ok(2_000)),
            ("2.5 KILOS", Ok(2_500)),
            ("250gms", Ok(250)),
            ("250 grams", Ok(250)),
            ("123456.789 kilos", Ok(123_456_789)),
            // there are no pieces of what is weighed
            ("5 pcs", Err(NOT_ONE)),
            ("5 nos", Err(NOT_ONE)),
            ("1pc.", Err(NOT_ONE)),
            ("4 no", Err(NOT_ONE)),
            ("50cm", Err(NOT_ONE)),
            ("1m", Err(NOT_ONE)),
            ("2x5", Err(NOT_ONE)),
            ("2*5", Err(NOT_ONE)),
            ("1O0", Err(NOT_ONE)),
            ("1 dozen", Err(NOT_ONE)),
            ("1l00", Err(NOT_ONE)),
            ("2.5 pcs", Err(NOT_ONE)),
            ("1 kgx", Err(NOT_ONE)),
            // the keys after the longest quantity are not taken: what is left of it is none either
            ("123456.789  kilosx", Err(NOT_ONE)),
            ("1                       5", Err(NOT_ONE)),
        ],
    ),
    ("coconut oil loose", &[("2 ltr", Ok(2_000)), ("2 ltrs", Ok(2_000)), ("1.5 litres", Ok(1_500)), ("1 LITRE", Ok(1_000)), ("200ml", Ok(200)), ("2 lx", Err(NOT_ONE)), ("5 pcs", Err(NOT_ONE)), ("5 nos", Err(NOT_ONE))]),
    (
        "sugar 1",
        &[
            ("5 pcs", Ok(5_000)),
            ("5 PCS.", Ok(5_000)),
            ("1pc", Ok(1_000)),
            ("1 pc.", Ok(1_000)),
            ("3 nos", Ok(3_000)),
            ("3 Nos.", Ok(3_000)),
            ("4 no.", Ok(4_000)),
            ("4no", Ok(4_000)),
            ("2x5", Err(NOT_ONE)),
            ("2*5", Err(NOT_ONE)),
            ("1 dozen", Err(NOT_ONE)),
            ("1O0", Err(NOT_ONE)),
            ("50cm", Err(NOT_ONE)),
            ("150 cm", Err(NOT_ONE)),
            ("2 pkt", Err(NOT_ONE)),
            ("5 pcs2", Err(NOT_ONE)),
            ("0 pcs", Err(NOT_ONE)),
            ("pcs", Err(NOT_ONE)),
            ("5 kgs", Err("Sugar 1 kg is sold in whole units.")),
        ],
    ),
];

#[test]
fn no_letter_is_left_out_of_a_quantity() {
    let d = billing();
    for (item, all) in TYPED {
        d.add(item);
        for f4 in [false, true] {
            for (q, want) in all {
                d.h.till.borrow_mut().bill.lines[0].qty = 7_000;
                let want = match want {
                    Ok(qty) => (*qty, false, String::new()),
                    Err(why) => (7_000, true, why.to_string()),
                };
                assert_eq!(typed_in(&d, f4, q), want, "{item} {q:?} f4={f4}");
            }
        }
        d.key(SK::Delete);
        assert!(lines(&d).is_empty());
    }
}

/// The same table in the returns box: what is refused pays nothing back.
#[test]
fn no_letter_is_left_out_of_a_returned_quantity() {
    let d = billing();
    for (item, all) in TYPED {
        d.add(&format!("200000*{item}"));
        d.key(SK::F10);
        d.key(SK::Return);
        assert!(lines(&d).is_empty(), "{item}");
        d.key(SK::F9);
        d.key(SK::Return);
        assert_eq!(d.h.till.borrow().dialog, Dialog::Return, "{item}");
        for (q, want) in all {
            d.typ(q);
            let value = d.h.till.borrow().r_values()[0];
            assert_eq!(value, want.unwrap_or(0), "{item} {q:?}");
            if let Err(why) = want {
                d.key(SK::Return);
                let t = d.h.till.borrow();
                assert_eq!((t.dialog, words(&d, t.msg.0, &t.msg.1).as_str(), t.r_total()), (Dialog::Return, *why, 0), "{item} {q:?}");
            }
            (0..30).for_each(|_| d.key(SK::Backspace));
        }
        d.key(SK::Escape);
        d.key(SK::Escape);
        d.h.till.borrow_mut().dialog = Dialog::None;
    }
}

const CHANGED: &str = "The shop changed the unit of Onion loose (kg). Take it off the bill (Del) and add it again.";

/// The shop sells an item by the gram from now on, while a kilo of it is on the bill.
#[test]
fn a_weight_is_refused_for_a_line_in_the_unit_of_before() {
    let d = billing();
    let unit = |u: &str| d.h.till.borrow().store.file().unwrap().conn().execute("UPDATE products SET unit = ?1 WHERE name LIKE 'Onion loose%'", [u]).unwrap();
    let search = |q: &str| {
        d.h.till.borrow_mut().toast = None;
        d.add(q);
        let said = match &d.h.till.borrow().toast {
            Some(Toast::Msg(m, a)) => words(&d, *m, a),
            _ => String::new(),
        };
        d.key(SK::Escape);
        said
    };
    d.add("onion loose");
    unit("GM");
    let refused = || {
        for f4 in [false, true] {
            assert_eq!(typed_in(&d, f4, "100g"), (1_000, true, CHANGED.into()), "f4={f4}");
        }
        assert_eq!((search("100g*onion loose").as_str(), lines(&d).len(), lines(&d)[0].1), (CHANGED, 1, 1_000));
    };
    refused();
    // held and taken back, and after a power cut
    d.key(SK::F8);
    assert!(lines(&d).is_empty());
    d.key(SK::F7);
    d.key(SK::Return);
    refused();
    assert_eq!(d.h.till.borrow_mut().store.load_cart().map(|b| b.lines.len()), Some(1));
    refused();
    // the same unit in other words is the same unit
    unit("Kgs");
    assert_eq!(typed_in(&d, false, "100g"), (100, false, String::new()));
    // off the bill and on it again: it is sold by the gram now
    unit("GM");
    d.key(SK::Delete);
    search("100g*onion loose");
    assert_eq!(lines(&d), [("VEG-ONION".to_string(), 100_000)]);
    assert_eq!(typed_in(&d, true, "0.5kg"), (500_000, false, String::new()));
    // a packet that is weighed from now on takes no part of a unit on its old line
    d.key(SK::Delete);
    d.add("sugar 1");
    d.h.till.borrow().store.file().unwrap().conn().execute("UPDATE products SET loose = 1, unit = 'KG' WHERE code = 'SUG-1'", []).unwrap();
    for q in ["500g*sugar 1", "0.5*sugar 1"] {
        assert_eq!((search(q), lines(&d)), (CHANGED.replace("Onion loose (kg)", "Sugar 1 kg"), vec![("SUG-1".to_string(), 1_000)]), "{q}");
    }
}

/// "1g" of 5 kg that came back was paid as 1 kg.
#[test]
fn a_weight_in_the_returns_box() {
    let d = billing();
    let file = |sql: &str| d.h.till.borrow().store.file().unwrap().conn().execute(sql, []).unwrap();
    for q in ["5*onion loose", "2*curtain", "3*sugar 1"] {
        d.add(q);
    }
    d.key(SK::F10);
    d.key(SK::Return);
    assert!(lines(&d).is_empty());
    // what the shop sells it by now is not what it was sold by
    file("UPDATE products SET unit = 'GM' WHERE name LIKE 'Onion loose%'");
    let open = || {
        d.key(SK::F9);
        d.key(SK::Return);
        assert_eq!(d.h.till.borrow().dialog, Dialog::Return);
    };
    let values = || d.h.till.borrow().r_values();
    let clear = || (0..20).for_each(|_| d.key(SK::Backspace));
    open();
    for (q, qty) in [("1g", 1), ("100g", 100), ("250 GM", 250), ("1.5kg", 1_500), ("0.5", 500), ("5", 5_000)] {
        d.typ(q);
        assert_eq!(values(), [qty, 0, 0], "{q}");
        clear();
    }
    let refused = |q: &str, want: &str| {
        d.typ(q);
        d.key(SK::Return);
        let t = d.h.till.borrow();
        assert_eq!((t.dialog, t.r_values()[t.r_cur], words(&d, t.msg.0, &t.msg.1).as_str()), (Dialog::Return, 0, want), "{q}");
        drop(t);
        clear();
    };
    const NONE: &str = "Type a quantity above zero (whole numbers for packed items).";
    for q in ["1 000g", "1kg500g", "1,5kg", "1234567g", "1k"] {
        refused(q, NOT_ONE);
    }
    refused("0", NONE);
    refused("100ml", "Onion loose (kg) is sold by kilo. Type g or kg.");
    refused("0.5g", "The smallest weight is 1 g.");
    d.key(SK::DownArrow);
    d.typ("1.5m");
    assert_eq!(values(), [0, 1_500, 0]);
    clear();
    refused("100g", "The till has no weight unit for Curtain cloth. Type a number, like 0.5.");
    d.key(SK::DownArrow);
    refused("500g", "Sugar 1 kg is sold in whole units.");
    refused("1.5", "Sugar 1 kg is sold in whole units.");
    // more than was sold is red, in grams too
    d.key(SK::UpArrow);
    d.key(SK::UpArrow);
    d.typ("6000g");
    assert_eq!((d.s().get_r_bad(), d.s().get_r_can_pay()), (0, false));
    clear();
    // one more, and paid: a kilo of onion costs what 100 g of it do ten times
    d.typ("1kg");
    let kilo = d.h.till.borrow().r_total();
    clear();
    d.typ("100g");
    assert_eq!(d.h.till.borrow().r_total() * 10, kilo);
    d.key(SK::Return);
    d.key(SK::Return);
    let back: i64 = d.h.till.borrow().store.file().unwrap().conn().query_row("SELECT qty_milli FROM return_lines", [], |r| r.get(0)).unwrap();
    assert_eq!(back, 100);
    // sold before the till kept the unit
    d.key(SK::Return);
    file("UPDATE bill_lines SET unit = ''");
    open();
    refused("100g", "The till has no weight unit for Onion loose (kg). Type a number, like 0.5.");
    d.typ("0.1");
    assert_eq!(values()[0], 100);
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

/// The first start on a file of data version 12, which kept no unit on a line: nothing of it is lost.
#[test]
fn a_file_of_before_keeps_its_open_its_held_and_its_saved_bill() {
    let shop = Shop::with("grams-version-12", |s| s.add_product("p2", "Loose dal", "100.00", "0", None, "kg", "10"));
    let add = |t: &mut Till, typed: &str| {
        t.search_edited(typed);
        press(t, Key::Enter);
    };
    let mut t = shop.till();
    add(&mut t, "3*loose dal");
    press(&mut t, Key::F(10));
    press(&mut t, Key::Enter);
    assert_eq!((t.bill.is_empty(), t.store.recent_bills(1).len()), (true, 1), "{:?}", t.msg);
    t.dialog = Dialog::None;
    add(&mut t, "2*loose dal");
    press(&mut t, Key::F(8));
    add(&mut t, "loose dal");
    let (open, held, saved) = (t.bill.clone(), t.store.held(), t.store.recent_bills(1));
    assert_eq!((open.lines.len(), held.len()), (1, 1));
    drop(t);
    shop.file().conn().execute_batch("ALTER TABLE held_lines DROP COLUMN unit; ALTER TABLE bill_lines DROP COLUMN unit; DROP INDEX outbox_sent_n; ALTER TABLE outbox DROP COLUMN sent_n; DELETE FROM schema_migrations WHERE version >= 13").unwrap();

    let mut t = shop.till();
    assert_eq!((&t.bill, t.store.held(), t.store.recent_bills(1)), (&open, held, saved));
    // a weight on the open and on the held bill, in the unit of the product
    let weigh = |t: &mut Till, q: &str| {
        press(t, Key::Tab);
        q.chars().for_each(|c| press(t, Key::Char(c.to_string())));
        press(t, Key::Enter);
        assert!(t.qty_edit.is_none(), "{:?}", t.toast);
        t.bill.lines[0].qty
    };
    assert_eq!(weigh(&mut t, "100g"), 100);
    press(&mut t, Key::F(7));
    press(&mut t, Key::Enter);
    assert_eq!(t.bill.lines[0].qty, 2_000);
    assert_eq!(weigh(&mut t, "250g"), 250);
    // the saved bill: nobody wrote down what it was sold in, so only a number
    press(&mut t, Key::F(9));
    press(&mut t, Key::Enter);
    assert_eq!(t.dialog, Dialog::Return);
    "100g".chars().for_each(|c| press(&mut t, Key::Char(c.to_string())));
    press(&mut t, Key::Enter);
    assert_eq!((t.dialog, t.msg.0, t.r_values()), (Dialog::Return, Msg::NoWeightUnit, vec![0]));
    (0..4).for_each(|_| press(&mut t, Key::Backspace));
    "0.1".chars().for_each(|c| press(&mut t, Key::Char(c.to_string())));
    assert_eq!(t.r_values(), [100]);
}
