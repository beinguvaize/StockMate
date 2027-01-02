import 'daybook_models.dart';
import 'day_book_rules.dart';

/// The words for cash that reached the books after a day was settled: the web's
/// lib/lateCash.js, the same sentences. The usual case is bills made offline whose
/// cash was in the drawer at the last count: that count came out over by it, the
/// next one comes out short by it. The app sees the amounts, not the drawer: so
/// "probably", and never that nothing is missing.
const _what = 'Bills, payments or changes of earlier days, saved later.';

/// Where over or short would stand, while the server has not said what came late.
const lateNoDifference = 'The difference is shown once the cash that arrived after the close is read.';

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
  // Only the last count itself is surely not a new one: a figure equal to the cash
  // carried over days nobody closed can have been counted with the late cash in it.
  if (l.hasOpening && l.openingBal != last!.physicalCash) return null;
  // Late cash of its own, the other way, was its difference before: only the rest counts.
  final own = last!.lateCash ?? 0;
  final rest = (own > 0) == (was > 0) ? was.abs() : addUp([was.abs(), -own.abs()]);
  if (rest <= 0) return null;
  final amount = rest < late.abs() ? rest : late.abs();
  return LateExplained(last.date, was, amount, amount == addUp([was.abs()]) && amount == addUp([late.abs()]));
}

/// Under "Arrived after the close"; a closed day has no count to come.
String lateWords(DayBookLedger l, {required String Function(double) money, required String Function(String) day}) {
  final e = explainedBy(l), more = l.lateCash > 0;
  if (e != null) {
    final (over, short) = more ? ('over', 'short') : ('short', 'over');
    final then = '${e.whole ? 'was probably' : 'may have been'} ${more ? 'in the drawer then' : 'paid out by then'}';
    return '${day(e.date)} was counted ${money(e.was.abs())} $over. This cash $then and entered here later.'
        "${l.isLocked ? '' : " If so, today's count will be ${money(e.amount)} $short, and ${e.whole ? 'the two cancel out' : 'that much cancels out'}."}";
  }
  if (!l.hasOpening || l.isLocked) return _what;
  return '$_what If your opening count ${more ? 'already had' : 'was already without'} this cash, save the opening again.';
}

/// Under the difference of today's count; null for nothing to say.
String? lateCountWords(double diff, DayBookLedger l, {required String Function(double) money, required String Function(String) day}) {
  final e = explainedBy(l);
  if (e == null || diff == 0 || (diff > 0) == (l.lateCash > 0)) return null;
  final rest = addUp([diff.abs(), -e.amount]);
  if (rest < 0) return null;
  final then = 'the ${money(e.was.abs())} ${e.was > 0 ? 'over' : 'short'} on ${day(e.date)}';
  final all = e.was.abs() == e.amount;
  if (rest > 0) return "${money(e.amount)} of this is probably ${all ? '' : 'part of '}$then. The other ${money(rest)} is today's.";
  return '${all ? 'Same amount as $then. The two probably cancel out.' : 'Probably part of $then.'} If not, check the cash.';
}
