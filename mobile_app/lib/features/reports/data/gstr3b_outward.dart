import 'package:mobile_app/core/utils/money.dart';

/// The outward side of GSTR-3B as get_gstr3b_outward returns it: what each
/// bill charged, returns netted, unknowns counted. The phone never works
/// outward GST out itself; this only reads the server's answer (the web reads
/// the same function).
class Gstr3bOutward {
  final double taxable;
  final double cgst;
  final double sgst;
  final double igst;
  final double interStateTaxable;
  final double interStateIgst;
  final int interStateBills;

  /// One plain line: bills worked out from line rates, and what is left out.
  final String note;

  const Gstr3bOutward({
    required this.taxable,
    required this.cgst,
    required this.sgst,
    required this.igst,
    required this.interStateTaxable,
    required this.interStateIgst,
    required this.interStateBills,
    required this.note,
  });

  double get totalTax => cgst + sgst + igst;

  static double _d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
  static int _i(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
  static Map<String, dynamic> _m(Object? v) =>
      v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};
  static String _bills(int n) => '$n bill${n == 1 ? '' : 's'}';

  /// Throws [FormatException] on an answer without 3.1, so a bad reply shows
  /// as a failed read, never as zero tax.
  factory Gstr3bOutward.fromJson(Object? raw) {
    final j = _m(raw);
    if (j['section3_1'] is! Map) {
      throw const FormatException('GSTR-3B figures came back empty');
    }
    final a = _m(_m(j['section3_1'])['a']);
    double isTaxable = 0, isIgst = 0;
    int isBills = 0;
    for (final r in (j['section3_2'] as List? ?? const [])) {
      final m = _m(r);
      isTaxable += _d(m['taxable']);
      isIgst += _d(m['igst']);
      isBills += _i(m['bills']);
    }

    final counts = _m(j['counts']);
    final unknown = _m(j['unknown']);
    final noGst = _m(j['no_gst_shop']);
    final notRecorded = _i(_m(unknown['rate_not_recorded'])['bills']) +
        _i(_m(unknown['no_lines_no_tax'])['bills']);
    final notRecordedValue = _d(_m(unknown['rate_not_recorded'])['value']) +
        _d(_m(unknown['no_lines_no_tax'])['value']);
    final above = _m(unknown['gst_above_bill']);
    final parts = <String>[
      if (_i(noGst['bills']) > 0)
        'This shop is set to charge no GST: ${_bills(_i(noGst['bills']))} '
            '(${Money.inr(_d(noGst['value']))}) are not in 3.1.',
      if (_i(counts['bills_derived']) > 0)
        "GST on ${_bills(_i(counts['bills_derived']))} is worked out from each line's saved rate; the bill saved no GST amount.",
      if (notRecorded > 0)
        'GST rate not recorded on ${_bills(notRecorded)} (${Money.inr(notRecordedValue)}): not in 3.1, no tax assumed.',
      if (_i(above['bills']) > 0)
        '${_bills(_i(above['bills']))} (${Money.inr(_d(above['value']))}) left out: the GST on their lines is more than the bill.',
      if (_i(counts['cess_not_counted']) > 0)
        'Cess is not counted on ${_bills(_i(counts['cess_not_counted']))} with a cess rate.',
    ];

    return Gstr3bOutward(
      taxable: _d(a['taxable']),
      cgst: _d(a['cgst']),
      sgst: _d(a['sgst']),
      igst: _d(a['igst']),
      interStateTaxable: isTaxable,
      interStateIgst: isIgst,
      interStateBills: isBills,
      note: parts.join(' '),
    );
  }
}
