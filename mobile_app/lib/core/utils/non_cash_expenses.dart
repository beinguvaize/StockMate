/// Expenses that are real expenses (they count in expense and profit figures)
/// but move NO cash or bank money. Mirrors the web's lib/staffAdvances.js.
///
///   ADVANCE     pay kept back against a staff advance (id `PAYADV-<run>-<emp>`),
///               or an advance written off (id `ADVWO-<op>`)
///   ADJUSTMENT  a stock write-off (write_off_batch): goods lost, not money
///
/// The server writes both and owns them: the phone shows them read-only.
library;

const nonCashExpenseMethods = ['ADVANCE', 'ADJUSTMENT'];

/// The id prefixes of the server's ADVANCE expenses. The offline cache does
/// not hold the payment method, so the id is how an ADVANCE row is still
/// known there. (ADJUSTMENT rows have plain ids and cannot be told apart
/// offline.)
bool isAdvanceExpenseId(String? id) {
  final s = id ?? '';
  return s.startsWith('PAYADV-') || s.startsWith('ADVWO-');
}

/// True when this expense moved no money: its method says so, or (method
/// unknown) its id is one of the server's ADVANCE ids.
bool isNonCashExpense({String? method, String? id}) {
  final m = (method ?? '').trim().toUpperCase();
  if (nonCashExpenseMethods.contains(m)) return true;
  return m.isEmpty && isAdvanceExpenseId(id);
}

/// 'Advance taken back from pay', 'Advance written off', 'Stock write-off',
/// or null for an ordinary expense.
String? lockedExpenseLabel({String? method, String? id}) {
  if (!isNonCashExpense(method: method, id: id)) return null;
  final s = id ?? '';
  if (s.startsWith('ADVWO-')) return 'Advance written off';
  if (s.startsWith('PAYADV-') || (method ?? '').toUpperCase() == 'ADVANCE') {
    return 'Advance taken back from pay';
  }
  return 'Stock write-off';
}

/// A day's expenses split into what left as money and what did not. `all`
/// is every expense; `money` plus `nonCash` equals it.
({double all, double money, double nonCash}) splitExpenses(
  Iterable<Map<String, dynamic>> rows,
) {
  double all = 0, nonCash = 0;
  for (final e in rows) {
    final a = (e['amount'] as num?)?.toDouble() ?? 0;
    all += a;
    if (isNonCashExpense(
      method: e['payment_method'] as String?,
      id: e['id'] as String?,
    )) {
      nonCash += a;
    }
  }
  return (all: all, money: all - nonCash, nonCash: nonCash);
}
