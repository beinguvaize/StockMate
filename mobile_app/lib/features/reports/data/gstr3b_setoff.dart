/// GSTR-3B 6.1 as get_gstr3b_setoff returns it: the period's ITC set off
/// against its 3.1(a) tax by Sec 49 / Rule 88A (IGST credit first; CGST
/// credit never pays SGST, nor SGST credit CGST; cess only against cess).
/// The web tile, 6.1 and set-off tab read the same answer; the phone never
/// works the net out itself.
class Gstr3bSetoff {
  /// Cash still to pay, per tax head, after the credit is used.
  final Map<String, double> cash;

  /// Credit used, keyed by the credit's own head.
  final Map<String, double> itcUsed;

  /// Credit left over, carried to next month, per credit head.
  final Map<String, double> leftover;

  /// Net tax to pay: the sum of [cash].
  final double cashTotal;

  /// Credit carried forward: the sum of [leftover].
  final double leftoverTotal;

  const Gstr3bSetoff({
    required this.cash,
    required this.itcUsed,
    required this.leftover,
    required this.cashTotal,
    required this.leftoverTotal,
  });

  static const heads = ['igst', 'cgst', 'sgst', 'cess'];

  double get itcUsedTotal =>
      heads.fold(0.0, (s, h) => s + (itcUsed[h] ?? 0));

  static double _d(Object? v) =>
      v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
  static Map<String, double> _byHead(Object? v) {
    final m = v is Map ? v : const {};
    return {for (final h in heads) h: _d(m[h])};
  }

  /// Throws [FormatException] on an answer without the cash figures, so a
  /// bad reply shows as a failed read, never as a local sum or a zero.
  factory Gstr3bSetoff.fromJson(Object? raw) {
    final j = raw is Map ? raw : const {};
    if (j['cash'] is! Map || j['cash_total'] == null) {
      throw const FormatException('GSTR-3B tax to pay came back empty');
    }
    return Gstr3bSetoff(
      cash: _byHead(j['cash']),
      itcUsed: _byHead(j['itc_used']),
      leftover: _byHead(j['leftover']),
      cashTotal: _d(j['cash_total']),
      leftoverTotal: _d(j['leftover_total']),
    );
  }
}
