// The shop's text style for name-like fields (product, client, supplier,
// staff, vehicle, category, address...).
//
// A 1:1 port of the web rule (src/lib/textCase.js). Every case lives in
// shared/fixtures/text_case.json and both suites run it
// (test/text_case_contract_test.dart here), so a rule changed on one side and
// not the other fails a test.
//
// Styles: 'proper' (the default, also for unknown or missing values),
// 'upper', 'as_typed'. Only ever applied to name-like fields: never to email,
// phone, GSTIN, codes, numbers, notes or search boxes.

const textStyles = <String, String>{
  'proper': 'Proper Case',
  'upper': 'UPPER CASE',
  'as_typed': 'As typed',
};

/// Anything that is not a known style reads as Proper Case.
String normalizeTextStyle(Object? s) =>
    (s == 'upper' || s == 'as_typed') ? s as String : 'proper';

/// The only words kept upper case even when the whole field was typed in
/// upper case. Kept small on purpose.
const keepUpper = ['GST', 'LLP', 'UPI', 'LED', 'USB', 'TV', 'AC', 'PVC'];
const _alwaysProper = ['pvt', 'ltd'];
const _units = [
  'ml', 'l', 'ltr', 'kg', 'kgs', 'g', 'gm', 'gms', 'mg', 'pcs', 'pc', 'mm',
  'cm', 'm', 'ft',
];

const _num = r'\d+(?:[.,]\d+)?';
final _unitAlt = _units.join('|');
final _joinedUnitRe =
    RegExp('^($_num)($_unitAlt)\$', caseSensitive: false);
final _unitRe = RegExp('^($_unitAlt)\$', caseSensitive: false);
final _numberRe = RegExp('^$_num\$');
final _ordinalRe = RegExp(r'^(\d+)(st|nd|rd|th)$', caseSensitive: false);
// A letter from any script other than Latin: Devanagari, Tamil, Arabic...
final _nonLatinRe = RegExp(r'(?=\p{L})\P{Script=Latin}', unicode: true);
final _letterRe = RegExp(r'^\p{L}$', unicode: true);
final _coreRe =
    RegExp(r'^([^\p{L}\p{N}]*)(.*?)([^\p{L}\p{N}]*)$', unicode: true);
final _spaceRe = RegExp(r'\s+');
const _apos = {"'", '’'};

bool _isLetter(String c) => c.isNotEmpty && _letterRe.hasMatch(c);
bool _isDigit(String c) =>
    c.length == 1 && c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57;
bool _isUpper(String c) => c != c.toLowerCase() && c == c.toUpperCase();
bool _isLower(String c) => c != c.toUpperCase() && c == c.toLowerCase();

/// Characters (code points), so a letter outside the BMP is one unit.
List<String> _chars(String s) =>
    s.runes.map((r) => String.fromCharCode(r)).toList();

List<String> _splitCore(String w) {
  final m = _coreRe.firstMatch(w)!;
  return [m.group(1)!, m.group(2)!, m.group(3)!];
}

/// First letter of each letter run upper, the rest lower. A run starts at the
/// start of the word or after a separator (hyphen, dot, slash, &, bracket);
/// never after a digit ("2nd") and, after an apostrophe, only for a one-letter
/// prefix followed by two or more letters ("O'Brien", but "Ravi's").
String _properWord(String w) {
  final cs = _chars(w);
  final out = StringBuffer();
  for (var i = 0; i < cs.length; i++) {
    final c = cs[i];
    if (!_isLetter(c)) {
      out.write(c);
      continue;
    }
    final prev = i > 0 ? cs[i - 1] : '';
    bool start;
    if (prev.isEmpty) {
      start = true;
    } else if (_isLetter(prev) || _isDigit(prev)) {
      start = false;
    } else if (_apos.contains(prev)) {
      final before = i > 1 ? cs[i - 2] : '';
      final beforeThat = i > 2 ? cs[i - 3] : '';
      final next = i + 1 < cs.length ? cs[i + 1] : '';
      start = _isLetter(before) &&
          !(_isLetter(beforeThat) || _isDigit(beforeThat)) &&
          _isLetter(next);
    } else {
      start = true;
    }
    out.write(start ? c.toUpperCase() : c.toLowerCase());
  }
  return out.toString();
}

bool _hasDeliberateInnerCap(List<String> letters) {
  for (var i = 1; i < letters.length; i++) {
    if (_isUpper(letters[i]) && letters.skip(i + 1).any(_isLower)) return true;
  }
  return false;
}

String _properCase(String text) {
  final words = text.split(' ');
  final letters = _chars(text).where(_isLetter).toList();
  final mixed = letters.any(_isUpper) && letters.any(_isLower);

  final out = <String>[];
  for (var idx = 0; idx < words.length; idx++) {
    final word = words[idx];
    final parts = _splitCore(word);
    final lead = parts[0], core = parts[1], trail = parts[2];
    if (core.isEmpty) {
      out.add(word);
      continue;
    }
    final lowerCore = core.toLowerCase();

    // Measurements: "500ml", "1.5 kg". A one-letter unit joined to its number
    // keeps the case it was typed in ("5G", "4G", "250g").
    final joined = _joinedUnitRe.firstMatch(core);
    if (joined != null) {
      out.add(joined.group(2)!.length == 1 ? word : lead + lowerCore + trail);
      continue;
    }
    if (_unitRe.hasMatch(core) && idx > 0) {
      final prevCore = _splitCore(words[idx - 1])[1];
      if (_numberRe.hasMatch(prevCore)) {
        out.add(lead + lowerCore + trail);
        continue;
      }
    }
    if (_ordinalRe.hasMatch(core)) {
      out.add(lead + lowerCore + trail);
      continue;
    }
    if (_isDigit(_chars(core).first)) {
      out.add(word);
      continue;
    }

    final cs = _chars(core);
    final allLetters = cs.every(_isLetter);
    if (allLetters && keepUpper.contains(core.toUpperCase())) {
      out.add(lead + core.toUpperCase() + trail);
      continue;
    }
    if (allLetters && _alwaysProper.contains(lowerCore)) {
      out.add(lead + _properWord(core) + trail);
      continue;
    }
    if (mixed) {
      final cl = cs.where(_isLetter).toList();
      // An acronym typed on purpose among normal words: "LED", "A.K.".
      if (cl.length >= 2 && cl.every(_isUpper)) {
        out.add(word);
        continue;
      }
      // Inner capitals typed on purpose: "iPhone", "McDowell", "O'Brien".
      if (_hasDeliberateInnerCap(cl)) {
        out.add(word);
        continue;
      }
    }
    out.add(lead + _properWord(core) + trail);
  }
  return out.join(' ');
}

/// The text in the shop's style. Proper and UPPER trim and collapse runs of
/// spaces; text in a non-Latin script (Hindi, Tamil...) comes back untouched;
/// 'as_typed' changes nothing. Idempotent.
String applyTextStyle(String text, [String? style]) {
  final s = normalizeTextStyle(style);
  if (s == 'as_typed') return text;
  if (_nonLatinRe.hasMatch(text)) return text;
  final tidy = text.replaceAll(_spaceRe, ' ').trim();
  if (tidy.isEmpty) return tidy;
  if (s == 'upper') return tidy.toUpperCase();
  return _properCase(tidy);
}
