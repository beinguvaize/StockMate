/// The shop's receipt settings (business_profile.bill_settings, web Settings >
/// Printing), with the web receipt's defaults: every switch on, 80 mm paper.
/// Dart twin of the web's resolveSettings (POSReceipt.jsx).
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
  String? get billTitle => _text(raw['bill_title']);

  String get footerMessage =>
      _text(raw['footer_message']) ?? 'Thank You for Your Business!';

  /// A line prefix the shop may rename ('Bill To:', 'GSTIN:'...).
  String label(String key, String fallback) {
    final labels = raw['labels'];
    return (labels is Map ? _text(labels[key]) : null) ?? fallback;
  }

  static String? _text(dynamic v) =>
      v is String && v.trim().isNotEmpty ? v : null;
}
