//! What a unit that the shop typed means at the till. Shops write them in many ways ("KG", "kg", "Ltr", "Ps").

/// A unit that is weighed or poured.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unit {
    Kg,
    Gram,
    Litre,
    Ml,
}

impl Unit {
    /// None: pieces, metres, or a unit that this till does not know.
    pub fn of(typed: &str) -> Option<Unit> {
        Some(match typed.trim().to_ascii_lowercase().as_str() {
            "kg" | "kgs" => Unit::Kg,
            "g" | "gm" | "gms" | "gram" | "grams" => Unit::Gram,
            "l" | "ltr" | "litre" | "liter" => Unit::Litre,
            "ml" => Unit::Ml,
            _ => return None,
        })
    }
}

/// Sold by weight, volume or length (fractional quantities allowed).
pub fn loose(typed: &str) -> bool {
    Unit::of(typed).is_some() || matches!(typed.trim().to_ascii_lowercase().as_str(), "m" | "mtr" | "meter" | "metre")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units_as_shops_write_them() {
        for (typed, unit) in [("KG", Some(Unit::Kg)), (" kg ", Some(Unit::Kg)), ("GM", Some(Unit::Gram)), ("LITRE", Some(Unit::Litre)), ("ltr", Some(Unit::Litre)), ("Ml", Some(Unit::Ml))] {
            assert_eq!((Unit::of(typed), loose(typed)), (unit, true), "{typed}");
        }
        for typed in ["MTR", "metre"] {
            assert_eq!((Unit::of(typed), loose(typed)), (None, true), "{typed}");
        }
        for typed in ["", "Ps", "PCS", "BOX", "SQFT", "MSTR", "k g"] {
            assert_eq!((Unit::of(typed), loose(typed)), (None, false), "{typed}");
        }
    }
}
