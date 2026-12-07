// The shop's text style for name-like fields (product, client, supplier,
// staff, vehicle, account, category, location, address parts...).
//
// One pure rule, ported 1:1 to the phone (mobile_app/lib/core/text_case.dart).
// Every case lives in shared/fixtures/text_case.json and both suites run it,
// so a rule changed here and not there fails one of them.
//
// Styles: 'proper' (the default, also for unknown/missing values), 'upper',
// 'as_typed'. Only ever applied to APPLY fields: never to email, phone, GSTIN,
// codes, numbers, notes or search boxes.

export const TEXT_STYLES = [
  { key: 'proper', label: 'Proper Case' },
  { key: 'upper', label: 'UPPER CASE' },
  { key: 'as_typed', label: 'As typed' },
];

/** Anything that is not a known style reads as Proper Case. */
export const normalizeTextStyle = (s) => (s === 'upper' || s === 'as_typed' ? s : 'proper');

// The only words kept upper case even when the whole field was typed upper
// case. Kept small on purpose: a long list starts damaging real names.
export const KEEP_UPPER = ['GST', 'LLP', 'UPI', 'LED', 'USB', 'TV', 'AC', 'PVC'];
// Written the conventional way even when typed as an acronym ("PVT LTD").
const ALWAYS_PROPER = ['pvt', 'ltd'];
// Units that stay lower case after a number: "500 ml", "500ml", "1 kg".
const UNITS = ['ml', 'l', 'ltr', 'kg', 'kgs', 'g', 'gm', 'gms', 'mg', 'pcs', 'pc', 'mm', 'cm', 'm', 'ft'];

const NUM = '\\d+(?:[.,]\\d+)?';
const UNIT_ALT = UNITS.join('|');
const JOINED_UNIT_RE = new RegExp(`^(${NUM})(${UNIT_ALT})$`, 'i');
const UNIT_RE = new RegExp(`^(${UNIT_ALT})$`, 'i');
const NUMBER_RE = new RegExp(`^${NUM}$`);
const ORDINAL_RE = /^(\d+)(st|nd|rd|th)$/i;
// A letter from any script other than Latin: Devanagari, Tamil, Arabic...
const NON_LATIN_RE = /(?=\p{L})\P{Script=Latin}/u;
const LETTER_RE = /\p{L}/u;
const APOS = new Set(["'", '’']);

const isLetter = (c) => LETTER_RE.test(c);
const isDigit = (c) => c >= '0' && c <= '9';
const isUpper = (c) => c !== c.toLowerCase() && c === c.toUpperCase();
const isLower = (c) => c !== c.toUpperCase() && c === c.toLowerCase();

/** Leading and trailing punctuation off a word: "(LED)," -> ["(", "LED", "),"]. */
const splitCore = (w) => {
  const m = /^([^\p{L}\p{N}]*)(.*?)([^\p{L}\p{N}]*)$/u.exec(w);
  return [m[1], m[2], m[3]];
};

/** First letter of each letter run upper, the rest lower. A run starts at the
 *  start of the word or after a separator (hyphen, dot, slash, &, bracket);
 *  never after a digit ("2nd") and, after an apostrophe, only for a one-letter
 *  prefix followed by two or more letters ("O'Brien", "D'Souza", but "Ravi's",
 *  "Don't"). */
const properWord = (w) => {
  const cs = Array.from(w);
  let out = '';
  for (let i = 0; i < cs.length; i += 1) {
    const c = cs[i];
    if (!isLetter(c)) { out += c; continue; }
    const prev = i > 0 ? cs[i - 1] : '';
    let start;
    if (prev === '') start = true;
    else if (isLetter(prev) || isDigit(prev)) start = false;
    else if (APOS.has(prev)) {
      const before = i > 1 ? cs[i - 2] : '';
      const beforeThat = i > 2 ? cs[i - 3] : '';
      const next = i + 1 < cs.length ? cs[i + 1] : '';
      start = isLetter(before)
        && !(isLetter(beforeThat) || isDigit(beforeThat))
        && isLetter(next);
    } else start = true;
    out += start ? c.toUpperCase() : c.toLowerCase();
  }
  return out;
};

const hasDeliberateInnerCap = (letters) => {
  for (let i = 1; i < letters.length; i += 1) {
    if (isUpper(letters[i]) && letters.slice(i + 1).some(isLower)) return true;
  }
  return false;
};

const properCase = (text) => {
  const words = text.split(' ');
  const letters = Array.from(text).filter(isLetter);
  const hasUpper = letters.some(isUpper);
  const hasLower = letters.some(isLower);
  const mixed = hasUpper && hasLower;

  return words.map((word, idx) => {
    const [lead, core, trail] = splitCore(word);
    if (!core) return word;
    const lowerCore = core.toLowerCase();

    // Measurements: "500ml", "1.5 kg" (a unit right after a number).
    // A one-letter unit joined to its number keeps the case it was typed in:
    // "5G" / "4G" are networks far more often than grams ("250g" stays too).
    const joined = JOINED_UNIT_RE.exec(core);
    if (joined) return joined[2].length === 1 ? word : lead + lowerCore + trail;
    if (UNIT_RE.test(core) && idx > 0) {
      const prevCore = splitCore(words[idx - 1])[1];
      if (NUMBER_RE.test(prevCore)) return lead + lowerCore + trail;
    }
    // "2nd", "21ST" -> lower; any other token that starts with a digit is left
    // as typed ("5G", "4K", "32GB").
    if (ORDINAL_RE.test(core)) return lead + lowerCore + trail;
    if (isDigit(core[0])) return word;

    const allLetters = Array.from(core).every(isLetter);
    if (allLetters && KEEP_UPPER.includes(core.toUpperCase())) return lead + core.toUpperCase() + trail;
    if (allLetters && ALWAYS_PROPER.includes(lowerCore)) return lead + properWord(core) + trail;

    if (mixed) {
      const cl = Array.from(core).filter(isLetter);
      // An acronym typed on purpose among normal words: "LED", "A.K.".
      if (cl.length >= 2 && cl.every(isUpper)) return word;
      // Inner capitals typed on purpose: "iPhone", "McDowell", "O'Brien": an
      // upper-case letter after the first that has a lower-case one after it.
      // "rAVI" (caps lock left on) has none and is proper-cased.
      if (hasDeliberateInnerCap(cl)) return word;
    }
    return lead + properWord(core) + trail;
  }).join(' ');
};

/**
 * The text in the shop's style. Non-strings come back as they are; Proper and
 * UPPER trim and collapse runs of spaces; text in a non-Latin script (Hindi,
 * Tamil...) comes back untouched; 'as_typed' changes nothing. Idempotent.
 */
export const applyTextStyle = (text, style = 'proper') => {
  if (typeof text !== 'string') return text;
  const s = normalizeTextStyle(style);
  if (s === 'as_typed') return text;
  if (NON_LATIN_RE.test(text)) return text;
  const tidy = text.replace(/\s+/g, ' ').trim();
  if (!tidy) return tidy;
  if (s === 'upper') return tidy.toUpperCase();
  return properCase(tidy);
};

/** A copy of `obj` with the listed keys put in the style; absent keys and
 *  non-string values are left alone, so a partial update stays partial. */
export const caseFields = (obj, keys, style) => {
  if (!obj || typeof obj !== 'object') return obj;
  let out = obj;
  for (const k of keys) {
    if (typeof obj[k] === 'string') {
      const v = applyTextStyle(obj[k], style);
      if (v !== obj[k]) {
        if (out === obj) out = { ...obj };
        out[k] = v;
      }
    }
  }
  return out;
};
