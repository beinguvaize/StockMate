//! What a unit that the shop typed means at the till. Shops write them in many ways ("KG", "kg", "Ltr", "Ps").

/// A unit of which a part can be sold.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unit {
    Kg,
    Gram,
    Litre,
    Ml,
    Metre,
}

impl Unit {
    /// None: pieces, or a unit that this till does not know.
    pub fn of(typed: &str) -> Option<Unit> {
        Some(match typed.trim().to_ascii_lowercase().as_str() {
            "kg" | "kgs" => Unit::Kg,
            "g" | "gm" | "gms" | "gram" | "grams" => Unit::Gram,
            "l" | "ltr" | "litre" | "liter" => Unit::Litre,
            "ml" => Unit::Ml,
            "m" | "mtr" | "meter" | "metre" => Unit::Metre,
            _ => return None,
        })
    }

    /// One of the words that `of` knows.
    pub fn word(self) -> &'static str {
        match self {
            Unit::Kg => "kg",
            Unit::Gram => "g",
            Unit::Litre => "l",
            Unit::Ml => "ml",
            Unit::Metre => "m",
        }
    }
}

/// Sold by weight, volume or length (fractional quantities allowed).
pub fn loose(typed: &str) -> bool {
    Unit::of(typed).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units_as_shops_write_them() {
        for (typed, unit) in [("KG", Some(Unit::Kg)), (" kg ", Some(Unit::Kg)), ("GM", Some(Unit::Gram)), ("LITRE", Some(Unit::Litre)), ("ltr", Some(Unit::Litre)), ("Ml", Some(Unit::Ml)), ("MTR", Some(Unit::Metre)), ("metre", Some(Unit::Metre))] {
            assert_eq!((Unit::of(typed), loose(typed)), (unit, true), "{typed}");
        }
        for unit in [Unit::Kg, Unit::Gram, Unit::Litre, Unit::Ml, Unit::Metre] {
            assert_eq!(Unit::of(unit.word()), Some(unit));
        }
        for typed in ["", "Ps", "PCS", "BOX", "SQFT", "MSTR", "k g"] {
            assert_eq!((Unit::of(typed), loose(typed)), (None, false), "{typed}");
        }
    }
}
