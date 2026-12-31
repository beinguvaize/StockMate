/// Where a typed text starts a new line, whichever way it was typed.
final lineBreak = RegExp('\r\n?|[\n\v\f\u0085\u2028\u2029]');

/// Signs shops put before a line: dots, squares, arrows, stars, ticks. The
/// last four are bullets pasted from Word.
const bulletSigns = '\u2022\u00B7\u25CF\u25CB\u25E6\u25C9\u25CE\u26AB\u26AA\u25A0\u25A1\u25AA\u25AB\u25FC\u25FB\u25FE\u25FD\u2610'
    '\u25C6\u25C7\u2756\u2726\u2727\u2023\u25B6\u25B7\u25B8\u25B9\u25BA\u27A4\u27A2\u27A3\u2192\u21D2\u279C\u2794\u27A1'
    '\u2605\u2606\u2B50\u2713\u2714\u2705\u2611\u221A\u{1F449}\u{1F539}\u{1F538}\u{1F537}\u{1F536}'
    '\uF0A7\uF0B7\uF0D8\uF0FC';

const _stars = '\u2605\u2606\u2B50', _arrows = '\u2192\u21D2\u279C\u2794\u27A1';

/// Where something was left out: one space, or none at an end.
const _gap = '\u0000';

/// A plain spelling for a sign a font may not have.
const _spelling = {
  '\u2018\u2019\u201A\u201B\u2032\u2035\u02BC\u02B9': "'",
  '\u201C\u201D\u201E\u201F\u2033\u2036': '"',
  '\u2010\u2011\u2012\u2013\u2014\u2015\u2212\u2043\u2796': '-',
  '\u2026': '...',
  '\u20B9\u20A8': 'Rs.',
  '\u20AC': 'EUR ',
  '\u2122': 'TM',
  '\u2120': 'SM',
  '\u2116': 'No. ',
  '\u2105': 'c/o',
  '\u2264': '<=',
  '\u2265': '>=',
  '\u2260': '!=',
  '\u2248': '~',
  '\u2044\u2215': '/',
  '\u2030': ' per 1000',
  '\u2103': '\u00B0C',
  '\u2795': '+',
  '\u203C': '!!',
  '\u0964': '.',
  // A cross, a stop or a "no" sign: leaving it out would turn the line round.
  '\u2717\u2718\u2715\u2716\u274C\u274E\u{1F6AB}\u26D4\u2612\u2613\u2573\u2A2F\u{1F5D9}\u2297\u2298\u{1F6D1}\u{1F44E}\u{1F645}'
      '\u{1F6AD}\u{1F6AF}\u{1F6B1}\u{1F6B3}\u{1F6B7}\u{1F4F5}\u{1F18A}\u{1F51E}\u{1F232}': 'x ',
  // Words, so that "Price ↑ 5%" keeps which way.
  '\u2191\u2B06\u{1F53C}': '${_gap}up$_gap',
  '\u2193\u2B07\u{1F53D}': '${_gap}down$_gap',
  '\u2190\u2B05': '<-',
  '\u2194': '<->',
  '\u{1F18E}': 'AB',
  '\u{1F191}': 'CL',
  '\u{1F192}': 'COOL',
  '\u{1F193}': '${_gap}FREE$_gap',
  '\u{1F194}': 'ID',
  '\u{1F195}': '${_gap}NEW$_gap',
  '\u{1F196}': 'NG',
  '\u{1F197}': 'OK',
  '\u{1F198}': 'SOS',
  '\u{1F199}': 'UP',
  '\u{1F19A}': 'VS',
  // A gap here too: "5" before it must not read 5100.
  '\u{1F4AF}': '${_gap}100$_gap',
  '\u{1F51F}': '${_gap}10$_gap',
  '\uFB00': 'ff',
  '\uFB01': 'fi',
  '\uFB02': 'fl',
  '\uFB03': 'ffi',
  '\uFB04': 'ffl',
};
final Map<int, String> _plain = {
  for (final e in _spelling.entries)
    for (final r in e.key.runes) r: e.value,
};

/// The number in a circle or in brackets, or null.
int? _ringed(int r) => switch (r) {
      >= 0x2460 && <= 0x2473 => r - 0x245F,
      >= 0x2474 && <= 0x2487 => r - 0x2473,
      >= 0x2488 && <= 0x249B => r - 0x2487,
      >= 0x2776 && <= 0x277F => r - 0x2775,
      >= 0x2780 && <= 0x2789 => r - 0x277F,
      >= 0x278A && <= 0x2793 => r - 0x2789,
      _ => null,
    };

/// Letters and digits typed in another style (wide, bold, italic, in a circle
/// or a box).
int _unstyled(int r) => switch (r) {
      >= 0x24B6 && <= 0x24CF => r - 0x24B6 + 0x41,
      >= 0x24D0 && <= 0x24E9 => r - 0x24D0 + 0x61,
      >= 0x1F130 && <= 0x1F149 => r - 0x1F130 + 0x41,
      >= 0x1F150 && <= 0x1F169 => r - 0x1F150 + 0x41,
      >= 0x1F170 && <= 0x1F189 => r - 0x1F170 + 0x41,
      >= 0xFF01 && <= 0xFF5E => r - 0xFEE0,
      >= 0x1D400 && <= 0x1D6A3 => (r - 0x1D400) % 52 + ((r - 0x1D400) % 52 < 26 ? 0x41 : 0x47),
      >= 0x1D7CE && <= 0x1D7FF => (r - 0x1D7CE) % 10 + 0x30,
      _ => r,
    };

/// Scripts the pdf package neither joins, reorders nor turns round: Hebrew,
/// Arabic, the Indian scripts, and those of South-East Asia.
bool _unshaped(int r) =>
    (r >= 0x0590 && r <= 0x109F) || (r >= 0x1780 && r <= 0x17FF) || (r >= 0xFB1D && r <= 0xFDFF) || (r >= 0xFE70 && r <= 0xFEFC);

final _invisible = RegExp('[\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u206F\uFE00-\uFE0F\uFEFF]');
final _oddSpace = RegExp('[\t\u1680\u2000-\u200A\u202F\u205F\u3000]');
final _keycap = RegExp('([0-9#*])\u20E3');

/// A line that begins with a number on keys and then a capital: a list number.
final _keycapMark = RegExp('^(\\s*(?:\u{1F51F}|[1-9]\u20E3(?:[0-9]\u20E3)?))\\s*(?=\\p{Lu})', unicode: true);

/// Text struck through ("=" with a stroke is typed the same way), and signs
/// that say "not" and have no plain spelling. The line must not print as valid.
final _struck = RegExp('[\u0334-\u0338\u20D2\u20D3\u20E0\u20E5\u20EA\u20EB]');
const _nots = '\u226E\u226F\u2270\u2271\u2262\u2209';
final _word = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// What cannot be left out without changing what the line says.
final _needed = RegExp(r'[\p{L}\p{N}\p{M}\p{Sc}]', unicode: true);

/// [line] with the letters a font [has], or null when it cannot be printed.
///
/// A sign the font lacks gets its plain spelling: "-" for a bullet, Rs. for
/// the rupee sign, "1." for a 1 in a circle. A sign with none, such as an
/// emoji, is left out and its line stays. The line goes only when it holds a
/// letter or a figure that cannot be drawn, when any of it is struck through,
/// or when signs were all it had.
String? drawableLine(String line, bool Function(int rune) has) {
  bool draws(int r) => !_unshaped(r) && has(r);
  final typed = line.replaceAll(_invisible, '').replaceAll(_oddSpace, ' ')
      // Digits on keys read as one number: "10 days".
      .replaceAllMapped(_keycapMark, (m) => '${m[1]}. ')
      .replaceAllMapped(_keycap, (m) => m[1]!);
  if (_struck.hasMatch(typed)) return null;
  if (typed.runes.every(draws)) return typed;

  final out = StringBuffer();
  var first = true; // nothing but spaces so far
  var spaced = false; // the spelling just written brings its own space
  for (final rune in typed.runes) {
    final r = draws(rune) ? rune : _unstyled(rune), c = String.fromCharCode(r);
    final ring = _ringed(r);
    if (spaced && c == ' ') continue;
    spaced = false;
    if (draws(r)) {
      out.write(c);
    } else if (ring != null) {
      out.write(first ? '$ring. ' : '$ring');
      spaced = first;
    } else if (bulletSigns.contains(c)) {
      out.write(_stars.contains(c)
          ? '*'
          : r == 0x2022
              ? '\u00B7'
              : !first && _arrows.contains(c)
                  ? '->'
                  : first
                      ? '- '
                      : '-');
      spaced = first && !_stars.contains(c) && r != 0x2022;
    } else if (_plain[r] case final spelled?) {
      out.write(spelled);
      spaced = spelled.endsWith(' ') || spelled == 'Rs.';
    } else if (r >= 0x0300 && r <= 0x036F) {
      // An accent typed on its own: the letter stays.
    } else if (_needed.hasMatch(c) || _nots.contains(c)) {
      return null;
    } else {
      out.write(_gap);
      continue; // still at the start
    }
    if (c.trim().isNotEmpty) first = false;
  }
  final plain = out
      .toString()
      .replaceAll(RegExp('(?:^|(?<=[(]))[ $_gap]*$_gap[ $_gap]*|[ $_gap]*$_gap[ $_gap]*(?=[.,;:!?)%]|\$)'), '')
      .replaceAll(RegExp('[ $_gap]*$_gap[ $_gap]*'), ' ');
  return _word.hasMatch(plain) ? plain.trimRight() : null;
}

/// [v] as the slip can print it, or null when it cannot.
///
/// The slip is drawn with the PDF's built-in font, which has Latin letters
/// only; anything else prints as crossed boxes. A bundled Malayalam or Hindi
/// font would not cure it: the pdf package places letters one by one and does
/// not join or reorder them, so the words would come out wrong. The caller
/// prints its English default instead.
String? printableText(dynamic v) {
  if (v is! String || v.trim().isEmpty) return null;
  final lines = <String>[];
  for (final l in v.split(lineBreak)) {
    final plain = l.trim().isEmpty ? '' : drawableLine(l, inBuiltInFont);
    // A line of signs only goes; one with letters it cannot draw takes the
    // whole text with it.
    if (plain != null) {
      lines.add(plain);
    } else if (_word.hasMatch(l)) {
      return null;
    }
  }
  final text = lines.join('\n');
  return text.trim().isEmpty ? null : text;
}

/// The letters of the PDF's built-in font.
bool inBuiltInFont(int r) => (r >= 0x20 && r <= 0x7E) || (r >= 0xA0 && r <= 0xFF);

/// The shop's receipt settings (business_profile.bill_settings, web Settings >
/// Printing), with the web receipt's defaults: every switch on, 80 mm paper.
/// Dart twin of the web's resolveBillSettings (src/lib/billSettings.js). Its
/// texts are as the slip can print them: use [raw] for what the shop typed.
class BillSettings {
  final Map<String, dynamic> raw;
  const BillSettings([this.raw = const {}]);

  factory BillSettings.fromJson(dynamic json) =>
      BillSettings(json is Map ? Map<String, dynamic>.from(json) : const {});

  /// A show_* switch. Never saved means on.
  bool on(String key) => raw[key] is bool ? raw[key] as bool : true;

  /// 58 mm roll; anything else is 80 mm.
  bool get narrow => raw['paper_width']?.toString() == '58';

  /// The title the shop typed, or null when it never set one.
  String? get billTitle => printableText(raw['bill_title']);

  String get footerMessage =>
      printableText(raw['footer_message']) ?? 'Thank You for Your Business!';

  /// A line prefix the shop may rename ('Bill To:', 'GSTIN:'...).
  String label(String key, String fallback) {
    final labels = raw['labels'];
    return (labels is Map ? printableText(labels[key]) : null) ?? fallback;
  }
}
