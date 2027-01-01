import 'daybook_models.dart';
import 'day_book_rules.dart';

/// The words for cash that reached the books after a day was settled: the web's
/// lib/lateCash.js, the same sentences. The usual case is bills made offline whose
/// cash was in the drawer at the last count: that count came out over by it, the
/// next one comes out short by it, and nobody took anything.
const _what = 'Bills, payments or changes of earlier days, saved later.';

/// What of the last count's difference the late cash explains.
class LateExplained {
  final String date;
  final double was; // the difference posted then
  final double amount; // how much of it is this cash
  final bool whole; // that is all of both
  const LateExplained(this.date, this.was, this.amount, this.whole);
}

LateExplained? explainedBy(DayBookLedger l) {
  final late = l.lateCash, last = l.lastClosed, was = last?.variance ?? 0;
  if (late == 0 || was == 0 || (was > 0) != (late > 0) || last?.physicalCash == null) return null;
  if (l.hasOpening && l.openingBal != last!.physicalCash) return null; // counted again since
  final amount = was.abs() < late.abs() ? was.abs() : late.abs();
  return LateExplained(last!.date, was, amount, addUp([was, -late]) == 0);
}

/// Under "Arrived after the close".
String lateWords(DayBookLedger l, {required String Function(double) money, required String Function(String) day}) {
  final e = explainedBy(l), more = l.lateCash > 0;
  if (e != null) {
    final (over, short) = more ? ('over', 'short') : ('short', 'over');
    final end = "Today's count will${e.whole ? '' : ' then'} be ${money(e.amount)} $short, which cancels that.${more ? ' No cash is missing.' : ''}";
    final why = more ? 'this cash was already in the drawer' : 'this cash was already paid out';
    return e.whole
        ? 'Your count of ${day(e.date)} was right. It was ${money(e.was.abs())} $over because $why, and was entered here later. $end'
        : 'Your count of ${day(e.date)} was ${money(e.was.abs())} $over. If $why, that count was right. $end';
  }
  if (!l.hasOpening || l.isLocked) return _what;
  return '$_what If your opening count already ${more ? 'had' : 'was without'} this cash, save the opening again.';
}

/// Under the difference of today's count; null for nothing to say.
String? lateCountWords(double diff, DayBookLedger l, {required String Function(double) money, required String Function(String) day}) {
  final e = explainedBy(l);
  if (e == null || diff == 0 || (diff > 0) == (l.lateCash > 0)) return null;
  final rest = addUp([diff.abs(), -e.amount]);
  if (rest < 0) return null;
  final then = 'the ${money(e.was.abs())} ${e.was > 0 ? 'over' : 'short'} of ${day(e.date)}';
  return rest == 0
      ? '${l.lateCash > 0 ? 'No cash is missing. ' : ''}This cancels $then.'
      : "${money(e.amount)} of this cancels $then. The other ${money(rest)} is today's.";
}
