//! A weight typed as the scale shows it: "100g", "1.5 kg", "200ml". It is turned into the quantity in the
//! item's own unit (0.1 of a kilo), and from there on it is the same as if that had been typed.
use crate::app::Msg;
use crate::bill::{accepts_qty_typing, format_qty, parse_qty, MILLI};
use crate::units::Unit;

/// What a word after the number means.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Word {
    Weight { volume: bool, small: bool },
    /// So many thousandths of a metre.
    Metre(i64),
    /// "5 pcs" is 5 of what is sold whole. There are no pieces of a kilo item.
    Pieces,
}

/// The only words that may stand after the number, in any capitals. The first of a line is the one shown.
const WORDS: [(&[&str], Word); 8] = [
    (&["g", "gm", "gms", "gram", "grams"], Word::Weight { volume: false, small: true }),
    (&["kg", "kgs", "kilo", "kilos"], Word::Weight { volume: false, small: false }),
    (&["ml"], Word::Weight { volume: true, small: true }),
    (&["l", "ltr", "ltrs", "liter", "liters", "litre", "litres"], Word::Weight { volume: true, small: false }),
    (&["m", "mtr", "mtrs", "meter", "meters", "metre", "metres"], Word::Metre(1_000)),
    (&["cm"], Word::Metre(10)),
    (&["mm"], Word::Metre(1)),
    (&["pc", "pc.", "pcs", "pcs.", "no", "no.", "nos", "nos."], Word::Pieces),
];

fn word(typed: &str) -> Option<Word> {
    WORDS.iter().find(|(all, _)| all.iter().any(|w| w.eq_ignore_ascii_case(typed))).map(|(_, w)| *w)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Weight {
    /// The number as typed, in thousandths. Zero is one here.
    n: i64,
    volume: bool,
    small: bool,
}

/// The number, and what stands after it, without the spaces between them.
fn parts(s: &str) -> (&str, &str) {
    let s = s.trim();
    let (n, word) = s.split_at(s.find(|c: char| c != '.' && !c.is_ascii_digit()).unwrap_or(s.len()));
    (n, word.trim_start())
}

impl Weight {
    /// None: not a number with one of the words, in any capitals.
    pub fn parse(s: &str) -> Option<Weight> {
        let (n, w) = parts(s);
        let Some(Word::Weight { volume, small }) = word(w) else { return None };
        if !accepts_qty_typing(n, true) || !n.contains(|c: char| c.is_ascii_digit()) {
            return None;
        }
        Some(Weight { n: parse_qty(n, true).unwrap_or(0), volume, small })
    }

    /// The quantity in thousandths of what is sold in `unit`, or why there is none.
    pub fn of(self, loose: bool, unit: Option<Unit>) -> Result<i64, Msg> {
        if !loose {
            return Err(Msg::WholeOnly);
        }
        let (volume, small) = match unit {
            Some(Unit::Kg) => (false, false),
            Some(Unit::Gram) => (false, true),
            Some(Unit::Litre) => (true, false),
            Some(Unit::Ml) => (true, true),
            Some(Unit::Metre) | None => return Err(Msg::NoWeightUnit),
        };
        match (volume, self.volume) {
            (true, false) => return Err(Msg::ByLitre),
            (false, true) => return Err(Msg::ByKilo),
            _ => {}
        }
        // whole grams (or ml): a kilo has three decimals
        let grams = if self.small { self.n / MILLI } else { self.n };
        if grams == 0 || (self.small && self.n % MILLI != 0) {
            return Err(if self.volume { Msg::MinMl } else { Msg::MinGram });
        }
        // through the same door as a typed decimal, with its limits
        parse_qty(&format_qty(if small { grams * MILLI } else { grams }), true).ok_or(Msg::QtyMin)
    }

    /// "100 g", as the hint under the list says it.
    pub fn label(self) -> String {
        let is = Word::Weight { volume: self.volume, small: self.small };
        let word = WORDS.iter().find(|(_, w)| *w == is).map_or("", |(all, _)| all[0]);
        format!("{} {word}", format_qty(self.n))
    }
}

/// What stands in a quantity box: a number, or a number and a word that this item can have. No letter is passed
/// over: with any other word there is no quantity, and that is Err(None).
pub fn quantity(typed: &str, loose: bool, unit: Option<Unit>) -> Result<i64, Option<Msg>> {
    // a key more was not taken (`grown`), so what is left is not what was typed
    if typed.chars().count() > LONGEST {
        return Err(None);
    }
    let (n, w) = parts(typed);
    match word(w) {
        None if w.is_empty() => parse_qty(n, loose),
        Some(Word::Weight { .. }) => return Weight::parse(typed).ok_or(None)?.of(loose, unit).map_err(Some),
        Some(Word::Metre(by)) if unit == Some(Unit::Metre) => metres(n, by).and_then(|m| parse_qty(&format_qty(m), loose)),
        Some(Word::Pieces) if !loose && !n.contains('.') => parse_qty(n, loose),
        _ => None,
    }
    .ok_or(None)
}

/// `n` of a unit that is `by` thousandths of a metre, if that is whole millimetres.
fn metres(n: &str, by: i64) -> Option<i64> {
    let q = parse_qty(n, true)? * by;
    (q % MILLI == 0).then_some(q / MILLI)
}

/// True if a letter was typed: the unit of the item matters.
pub fn has_word(typed: &str) -> bool {
    typed.contains(|c: char| c.is_alphabetic())
}

/// True if the number has a point, which "5 pcs." has not.
pub fn has_point(typed: &str) -> bool {
    parts(typed).0.contains('.')
}

/// No quantity is longer: "123456.789 metres".
const LONGEST: usize = 17;

/// The text of a quantity box after one more key. What cannot become a quantity is put in too, to be seen and
/// refused: any key that is left out makes another quantity of the rest. None: the text is longer than a
/// quantity can be, and is refused as it stands (`quantity`).
pub fn grown(text: &str, key: &str) -> Option<String> {
    (text.chars().count() <= LONGEST).then(|| format!("{text}{key}"))
}

/// True if `typed` can still grow into a quantity of some item.
pub fn accepts_typing(typed: &str) -> bool {
    let (n, w) = parts(typed);
    let w = w.to_ascii_lowercase();
    typed.chars().count() <= LONGEST
        && accepts_qty_typing(n, true)
        && (n.len() == typed.len() || (!n.is_empty() && WORDS.iter().any(|(all, _)| all.iter().any(|x| x.starts_with(&w)))))
}

/// "100g*onion" -> (100 g, "onion").
pub fn weight_prefix(s: &str) -> Option<(Weight, &str)> {
    let (n, rest) = s.split_once('*')?;
    Some((Weight::parse(n)?, rest))
}

/// The weight that stands under a quantity below 1 on the bill: "200 g" under 0.2.
pub fn small_weight(qty: i64, unit: Option<Unit>) -> String {
    match unit {
        Some(Unit::Kg) if (1..MILLI).contains(&qty) => format!("{qty} g"),
        Some(Unit::Litre) if (1..MILLI).contains(&qty) => format!("{qty} ml"),
        _ => String::new(),
    }
}
