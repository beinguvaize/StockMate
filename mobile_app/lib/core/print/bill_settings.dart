/// Where a typed text starts a new line, whichever way it was typed.
final lineBreak = RegExp('\r\n?|\n');

/// [v] as the slip can print it, or null when it cannot.
///
/// The slip is drawn with the PDF's built-in font, which has Latin letters
/// only; anything else prints as crossed boxes. A bundled Malayalam or Hindi
/// font would not cure it: the pdf package places letters one by one and does
/// not join or reorder them, so the words would come out wrong. The caller
/// prints its English default instead. Typed quotes, dashes and the rupee
/// sign have a plain spelling, and a tab is a space, so they do not lose the
/// shop its text.
String? printableText(dynamic v) {
  if (v is! String || v.trim().isEmpty) return null;
  final plain = v
      .replaceAll(lineBreak, '\n')
      .replaceAll('\t', ' ')
      .replaceAll(RegExp('[\u2018\u2019]'), "'")
      .replaceAll(RegExp('[\u201C\u201D]'), '"')
      .replaceAll(RegExp('[\u2010-\u2015]'), '-')
      .replaceAll('\u2026', '...')
      .replaceAll('\u2022', '\u00B7')
      .replaceAll(RegExp('\u20B9\\s*'), 'Rs.')
      .replaceAll(RegExp('[\u200B-\u200D\uFE0F\uFEFF]'), '');
  return plain.runes.every((r) => r == 0x0A || (r >= 0x20 && r <= 0x7E) || (r >= 0xA0 && r <= 0xFF)) ? plain : null;
}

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
