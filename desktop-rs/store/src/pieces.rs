//! Words begun and run together: "paroil" for "Parachute Oil". Only for what no other search finds.

/// What is typed, ready to be compared. None: it is not looked for in this way.
pub(crate) struct Pieces(Vec<char>);

/// A piece of words has 2 letters or more, of a number 1 digit or more.
const LEAST: usize = 2;
/// Nobody types more than this; the question to the index grows with it.
const MOST: usize = 40;

fn low(s: &str) -> impl Iterator<Item = char> + '_ {
    s.chars().flat_map(char::to_lowercase)
}

/// Spaces and signs stand between words. A vowel sign or a joiner of an Indian script is part of its word.
fn between_words(c: char) -> bool {
    c.is_whitespace() || (c.is_ascii() && !c.is_ascii_alphanumeric()) || ('\u{2010}'..='\u{2027}').contains(&c)
}

impl Pieces {
    pub(crate) fn of(typed: &str) -> Option<Pieces> {
        let t: Vec<char> = low(typed.trim()).collect();
        let barcode = t.len() >= 8 && t.iter().all(char::is_ascii_digit);
        ((LEAST + 1..=MOST).contains(&t.len()) && !barcode && !t.iter().any(|c| between_words(*c))).then_some(Pieces(t))
    }

    /// For the index of the names: a word that begins with the first piece, and one that begins as the rest
    /// does, for every place where the first piece can end. `fit` then looks at what this finds. None: it
    /// cannot be cut in two.
    pub(crate) fn query(&self) -> Option<String> {
        let t = &self.0;
        let text = |from: usize, to: usize| t[from..to].iter().collect::<String>();
        let cuts = (1..t.len()).filter_map(|n| {
            let next = n + if t[n].is_ascii_digit() { 1 } else { LEAST };
            ((n >= LEAST || t[0].is_ascii_digit()) && next <= t.len()).then(|| format!("(\"{}\"* AND \"{}\"*)", text(0, n), text(n, next)))
        });
        let cuts: Vec<_> = cuts.collect();
        (!cuts.is_empty()).then(|| format!("name : ({})", cuts.join(" OR ")))
    }

    /// Some if all that is typed is made of two or more pieces, each the start of a word of `name`, in the
    /// order of the name. Words may be left out. Some(true): and no number in it is only begun, as the 100
    /// of 1000 is.
    pub(crate) fn fit(&self, name: &str) -> Option<bool> {
        let t = &self.0;
        // the places in `t` where the next piece may begin, after the words so far, and the best way there
        let mut reached = vec![None; t.len() + 1];
        reached[0] = Some(true);
        let name: Vec<char> = low(name).collect();
        for word in name.split(|c| between_words(*c)) {
            // from the end, so that a word is one piece only
            for from in (0..t.len()).rev() {
                let Some(so_far) = reached[from] else { continue };
                let same = t[from..].iter().zip(word).take_while(|(a, b)| a == b).count();
                for len in 1..=same {
                    let all_typed = len == t.len();
                    if (len >= LEAST || t[from].is_ascii_digit()) && !all_typed {
                        let begun = word[len - 1].is_ascii_digit() && word.get(len).is_some_and(char::is_ascii_digit);
                        reached[from + len] = reached[from + len].max(Some(so_far && !begun));
                    }
                }
            }
        }
        reached[t.len()]
    }
}
