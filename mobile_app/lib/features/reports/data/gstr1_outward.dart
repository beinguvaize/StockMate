import 'package:mobile_app/core/utils/money.dart';

/// One bill in GSTR-1, as get_gstr1_outward returns it.
class Gstr1Bill {
  final String invoiceNo;
  final String partyName;
  final String? gstin;
  final bool inter;
  final double value;
  final double taxable;
  final double cgst;
  final double sgst;
  final double igst;

  const Gstr1Bill({
    required this.invoiceNo,
    required this.partyName,
    required this.gstin,
    required this.inter,
    required this.value,
    required this.taxable,
    required this.cgst,
    required this.sgst,
    required this.igst,
  });
}

/// GSTR-1 as get_gstr1_outward returns it: one entry per bill with the GST
/// that bill charged, the same rule as GSTR-3B 3.1 (the web reads the same
/// function). The automatic `INV-<sale>` copies are never read as the bill,
/// and a shop set to charge no GST shows none. The phone works nothing out.
class Gstr1Outward {
  static const double b2clThreshold = 250000;

  final List<Gstr1Bill> b2b;
  final List<Gstr1Bill> b2cl;
  final double b2csTaxable;
  final double b2csCgst;
  final double b2csSgst;
  final double b2csIgst;
  final double taxable;
  final double cgst;
  final double sgst;
  final double igst;
  final int bills;

  /// One plain line: returns, and bills whose GST cannot be read.
  final String note;

  const Gstr1Outward({
    required this.b2b,
    required this.b2cl,
    required this.b2csTaxable,
    required this.b2csCgst,
    required this.b2csSgst,
    required this.b2csIgst,
    required this.taxable,
    required this.cgst,
    required this.sgst,
    required this.igst,
    required this.bills,
    required this.note,
  });

  double get totalTax => cgst + sgst + igst;

  static double _d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
  static int _i(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
  static Map<String, dynamic> _m(Object? v) =>
      v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};
  static String _n(int n, String w) => '$n $w${n == 1 ? '' : 's'}';

  /// Throws [FormatException] on an answer without bills, so a bad reply
  /// shows as a failed read, never as zero tax.
  factory Gstr1Outward.fromJson(Object? raw) {
    final j = _m(raw);
    if (j['bills'] is! List || j['totals'] is! Map) {
      throw const FormatException('GSTR-1 figures came back empty');
    }
    final b2b = <Gstr1Bill>[];
    final b2cl = <Gstr1Bill>[];
    double csT = 0, csC = 0, csS = 0, csI = 0;
    for (final r in j['bills'] as List) {
      final m = _m(r);
      final bill = Gstr1Bill(
        invoiceNo: '${m['invoice_no'] ?? ''}',
        partyName: (m['party_name'] as String?) ?? '',
        gstin: m['gstin'] as String?,
        inter: m['inter'] == true,
        value: _d(m['value']),
        taxable: _d(m['taxable']),
        cgst: _d(m['cgst']),
        sgst: _d(m['sgst']),
        igst: _d(m['igst']),
      );
      if (m['b2b'] == true) {
        b2b.add(bill);
      } else if (bill.inter && bill.value > b2clThreshold) {
        b2cl.add(bill);
      } else {
        csT += bill.taxable;
        csC += bill.cgst;
        csS += bill.sgst;
        csI += bill.igst;
      }
    }
    final t = _m(j['totals']);
    final rt = _m(j['returns']);
    final unk = _m(_m(j['gstr3b'])['unknown']);
    final nrSets = [unk['rate_not_recorded'], unk['no_lines_no_tax'], unk['gst_above_bill']].map(_m);
    final nrBills = nrSets.fold<int>(0, (a, s) => a + _i(s['bills']));
    final nrValue = nrSets.fold<double>(0, (a, s) => a + _d(s['value']));
    final noGst = _m(_m(j['gstr3b'])['no_gst_shop']);
    final parts = <String>[
      if (_i(noGst['bills']) > 0)
        'This shop is set to charge no GST: ${_n(_i(noGst['bills']), 'bill')} (${Money.inr(_d(noGst['value']))}) carry no tax.',
      if (nrBills > 0)
        'GST could not be read on ${_n(nrBills, 'bill')} (${Money.inr(nrValue)}): left out, no tax assumed.',
      if (_i(rt['count']) > 0)
        '${_n(_i(rt['count']), 'return')} (${Money.inr(_d(rt['value']))}, GST ${Money.inr(_d(rt['tax']))}) not in these tables; GSTR-3B nets them.',
    ];
    return Gstr1Outward(
      b2b: b2b,
      b2cl: b2cl,
      b2csTaxable: csT,
      b2csCgst: csC,
      b2csSgst: csS,
      b2csIgst: csI,
      taxable: _d(t['taxable']),
      cgst: _d(t['cgst']),
      sgst: _d(t['sgst']),
      igst: _d(t['igst']),
      bills: _i(t['bills']),
      note: parts.join(' '),
    );
  }
}
