//! A weight typed as the scale shows it: "100g", "1.5 kg", "200ml". It is turned into the quantity in the
//! item's own unit (0.1 of a kilo), and from there on it is the same as if that had been typed.
use crate::app::Msg;
use crate::bill::{accepts_qty_typing, format_qty, parse_qty, MILLI};
use crate::store::Product;
use crate::units::Unit;

/// The words that may stand after the number: (word, by volume, a thousandth of the big unit).
const WORDS: [(&str, bool, bool); 5] = [("g", false, true), ("gm", false, true), ("kg", false, false), ("ml", true, true), ("l", true, false)];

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
        let (n, word) = parts(s);
        let (_, volume, small) = *WORDS.iter().find(|(w, ..)| w.eq_ignore_ascii_case(word))?;
        if !accepts_qty_typing(n, true) || !n.contains(|c: char| c.is_ascii_digit()) {
            return None;
        }
        Some(Weight { n: parse_qty(n, true).unwrap_or(0), volume, small })
    }

    /// The quantity of `p` in thousandths, or why there is none.
    pub fn of(self, p: &Product) -> Result<i64, Msg> {
        if !p.loose {
            return Err(Msg::WholeOnly);
        }
        let (volume, small) = match p.unit {
            Some(Unit::Kg) => (false, false),
            Some(Unit::Gram) => (false, true),
            Some(Unit::Litre) => (true, false),
            Some(Unit::Ml) => (true, true),
            None => return Err(Msg::NoWeightUnit),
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
        let word = WORDS.iter().find(|w| (w.1, w.2) == (self.volume, self.small)).map_or("", |w| w.0);
        format!("{} {word}", format_qty(self.n))
    }
}

/// True if `typed` can still grow into a quantity or a weight (to refuse a key press).
pub fn accepts_typing(typed: &str, loose: bool) -> bool {
    let (n, word) = parts(typed);
    accepts_qty_typing(n, loose) && (n.len() == typed.len() || (!n.is_empty() && WORDS.iter().any(|(w, ..)| w.starts_with(&word.to_ascii_lowercase()))))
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
