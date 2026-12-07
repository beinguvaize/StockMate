import 'package:mobile_app/core/utils/money.dart';

/// GSTR-3B section 4 as get_gstr3b_inward returns it: the GST each purchase
/// bill saved, purchase returns reversed, and a bill with no GST saved
/// counted rather than taxed at a guessed rate. The web reads the same
/// function; the phone never works input tax out itself.
class Gstr3bInward {
  /// 4(A)/(C): credit from bills that give credit, less purchase returns.
  final double igst;
  final double cgst;
  final double sgst;

  /// 4(D): GST bills saved that gives no credit (no valid supplier GSTIN,
  /// or the shop not on regular GST).
  final double ineligible;

  final int notRecordedBills;
  final double notRecordedValue;

  /// Bills that saved GST but whose supplier has no valid GSTIN: that GST
  /// is not claimable.
  final int noGstinBills;
  final double noGstinTax;

  /// Bills claimed with no supplier bill number: GSTR-2B cannot match them.
  final int noBillNoBills;
  final double noBillNoTax;

  /// [note] without what the screen already shows as its own lines (no GST
  /// recorded, no GSTIN, no bill number), so nothing is said twice.
  final String otherNote;

  /// One plain line: what is not counted and why.
  final String note;

  const Gstr3bInward({
    required this.igst,
    required this.cgst,
    required this.sgst,
    required this.ineligible,
    required this.notRecordedBills,
    required this.notRecordedValue,
    this.noGstinBills = 0,
    this.noGstinTax = 0,
    this.noBillNoBills = 0,
    this.noBillNoTax = 0,
    this.otherNote = '',
    required this.note,
  });

  double get totalItc => igst + cgst + sgst;

  static double _d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
  static int _i(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
  static Map<String, dynamic> _m(Object? v) =>
      v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};
  static String _n(int n, String w) => '$n $w${n == 1 ? '' : 's'}';

  /// Throws [FormatException] on an answer without ITC, so a bad reply shows
  /// as a failed read, never as zero credit.
  factory Gstr3bInward.fromJson(Object? raw) {
    final j = _m(raw);
    if (j['itc'] is! Map) {
      throw const FormatException('GSTR-3B input tax came back empty');
    }
    final itc = _m(j['itc']);
    final inel = _m(j['ineligible']);
    final nr = _m(j['not_recorded']);
    final rt = _m(j['returns']);
    final noGstin = _m(j['no_gstin']);
    final noBill = _m(j['no_bill_no']);
    final retTax = _d(rt['igst']) + _d(rt['cgst']) + _d(rt['sgst']);
    final retParts = <String>[
      if (_i(rt['netted']) > 0)
        '${_n(_i(rt['netted']), 'purchase return')} take ${Money.inr(retTax)} off the ITC.',
      if (_i(rt['not_netted']) > 0)
        '${_n(_i(rt['not_netted']), 'purchase return')} (${Money.inr(_d(rt['not_netted_value']))}) returned bills with no GST saved; nothing is taken off for them.',
    ];
    final parts = <String>[
      if (_i(nr['bills']) > 0)
        '${_n(_i(nr['bills']), 'purchase bill')} (${Money.inr(_d(nr['value']))}) saved no GST: no ITC is taken for them, no rate is assumed.',
      if (_i(rt['netted']) > 0)
        '${_n(_i(rt['netted']), 'purchase return')} take ${Money.inr(retTax)} off the ITC.',
      if (_i(rt['not_netted']) > 0)
        '${_n(_i(rt['not_netted']), 'purchase return')} (${Money.inr(_d(rt['not_netted_value']))}) returned bills with no GST saved; nothing is taken off for them.',
      if (_i(noGstin['bills']) > 0)
        '${_n(_i(noGstin['bills']), 'purchase')} with GST saved but no valid supplier GSTIN: ${Money.inr(_d(noGstin['tax']))}, not claimable.',
      if (_i(noBill['bills']) > 0)
        '${_n(_i(noBill['bills']), 'purchase')} claimed with no supplier bill number (${Money.inr(_d(noBill['tax']))}): GSTR-2B cannot match them.',
    ];
    return Gstr3bInward(
      igst: _d(itc['igst']),
      cgst: _d(itc['cgst']),
      sgst: _d(itc['sgst']),
      ineligible: _d(inel['igst']) + _d(inel['cgst']) + _d(inel['sgst']),
      notRecordedBills: _i(nr['bills']),
      notRecordedValue: _d(nr['value']),
      noGstinBills: _i(noGstin['bills']),
      noGstinTax: _d(noGstin['tax']),
      noBillNoBills: _i(noBill['bills']),
      noBillNoTax: _d(noBill['tax']),
      otherNote: retParts.join(' '),
      note: parts.join(' '),
    );
  }
}
