/// GSTR-3B 6.1 as get_gstr3b_setoff returns it: the period's ITC set off
/// against its 3.1(a) tax by Sec 49 / Rule 88A (IGST credit first; CGST
/// credit never pays SGST, nor SGST credit CGST; cess only against cess).
/// The web sum, 6.1 and set-off section read the same answer; the phone never
/// works the net out itself.
class Gstr3bSetoff {
  /// Tax to set off, per tax head: 3.1(a) tax (plus any credit reversed above
  /// what was claimed, which is owed in that head).
  final Map<String, double> liability;

  /// Claimable credit per head, as the set-off took it (a head below zero
  /// counts as 0 here; that reversal is inside [liability]).
  final Map<String, double> credit;

  /// Credit used, keyed by the tax head it paid ("paid through ITC").
  final Map<String, double> paidViaItc;

  /// Credit used, keyed by the credit's own head.
  final Map<String, double> itcUsed;

  /// Cash still to pay, per tax head, after the credit is used.
  final Map<String, double> cash;

  /// Credit left over, carried to next month, per credit head.
  final Map<String, double> leftover;

  /// Net tax to pay: the sum of [cash].
  final double cashTotal;

  /// Credit carried forward: the sum of [leftover].
  final double leftoverTotal;

  const Gstr3bSetoff({
    required this.liability,
    required this.credit,
    required this.paidViaItc,
    required this.itcUsed,
    required this.cash,
    required this.leftover,
    required this.cashTotal,
    required this.leftoverTotal,
  });

  static const heads = ['igst', 'cgst', 'sgst', 'cess'];

  static double _sum(Map<String, double> m) =>
      ((heads.fold(0.0, (s, h) => s + (m[h] ?? 0))) * 100).round() / 100;

  /// "Tax on your sales" in the summary card.
  double get liabilityTotal => _sum(liability);

  /// "GST on purchases used this month". Equal to the sum of [itcUsed];
  /// liabilityTotal − paidViaItcTotal = cashTotal, head by head.
  double get paidViaItcTotal => _sum(paidViaItc);

  /// Credit used, summed by credit head (same total as [paidViaItcTotal]).
  double get itcUsedTotal => _sum(itcUsed);

  /// Claimable credit the set-off started from: creditTotal − used = left over.
  double get creditTotal => _sum(credit);

  static double _d(Object? v) =>
      v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
  static Map<String, double> _byHead(Object? v) {
    final m = v is Map ? v : const {};
    return {for (final h in heads) h: _d(m[h])};
  }

  /// Throws [FormatException] on an answer without the figures the screen
  /// shows, so a bad reply is a failed read, never a local sum or a zero.
  factory Gstr3bSetoff.fromJson(Object? raw) {
    final j = raw is Map ? raw : const {};
    if (j['cash'] is! Map ||
        j['cash_total'] == null ||
        j['liability'] is! Map ||
        j['paid_via_itc'] is! Map) {
      throw const FormatException('GSTR-3B tax to pay came back empty');
    }
    return Gstr3bSetoff(
      liability: _byHead(j['liability']),
      credit: _byHead(j['credit']),
      paidViaItc: _byHead(j['paid_via_itc']),
      itcUsed: _byHead(j['itc_used']),
      cash: _byHead(j['cash']),
      leftover: _byHead(j['leftover']),
      cashTotal: _d(j['cash_total']),
      leftoverTotal: _d(j['leftover_total']),
    );
  }
}
