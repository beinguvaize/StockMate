/// One line of a client's ledger, oldest first: a bill (debit) or money
/// received (credit).
typedef LedgerEntry = ({String date, double debit, double credit});

/// What a ledger line is, for the statement's summary. A return is a credit
/// that is not money received; a refund is a debit that is not a bill.
enum LedgerKind { bill, payment, ret, refund }

/// What a statement shows for one date range.
class StatementWindow {
  final double opening;
  final double billed;
  final double received;
  final int bills;
  final int payments;

  /// Sales returns in the range (credit notes), and money paid back.
  final double returned;
  final int returns;
  final double paidBack;
  final int refunds;
  const StatementWindow({
    this.opening = 0,
    this.billed = 0,
    this.received = 0,
    this.bills = 0,
    this.payments = 0,
    this.returned = 0,
    this.returns = 0,
    this.paidBack = 0,
    this.refunds = 0,
  });

  double get closing => opening + billed - received - returned + paidBack;
}

String _day(String d) => d.length >= 10 ? d.substring(0, 10) : d;

/// True when [date] falls inside [fromIso]..[toIso], both included.
bool inStatementRange(String date, String fromIso, String toIso) {
  final d = _day(date);
  return d.compareTo(fromIso) >= 0 && d.compareTo(toIso) <= 0;
}

/// What the client owed before the first entry in [asc].
///
/// The phone holds only recent sales, so the entries rarely add up to what the
/// client owes today. Whatever is missing is carried here, so the last balance
/// on the statement is always [owedNow], the same figure every other screen
/// shows.
double carriedBalance(List<LedgerEntry> asc, double owedNow) =>
    owedNow - asc.fold<double>(0, (t, e) => t + e.debit - e.credit);

/// The balance after each entry of [asc].
List<double> runningBalances(List<LedgerEntry> asc, double owedNow) {
  var run = carriedBalance(asc, owedNow);
  return [
    for (final e in asc) run += e.debit - e.credit,
  ];
}

/// Opening balance, totals and counts for one date range.
///
/// [kinds], when given, runs alongside [asc] and sorts returns and refunds
/// into their own totals; without it every debit is a bill and every credit
/// a payment, as before.
StatementWindow statementWindow(
  List<LedgerEntry> asc,
  double owedNow,
  String fromIso,
  String toIso, {
  List<LedgerKind>? kinds,
}) {
  var opening = carriedBalance(asc, owedNow);
  double billed = 0, received = 0, returned = 0, paidBack = 0;
  var bills = 0, payments = 0, returns = 0, refunds = 0;
  for (var i = 0; i < asc.length; i++) {
    final e = asc[i];
    final kind = kinds == null || i >= kinds.length ? null : kinds[i];
    final d = _day(e.date);
    if (d.compareTo(fromIso) < 0) {
      opening += e.debit - e.credit;
    } else if (d.compareTo(toIso) <= 0) {
      if (kind == LedgerKind.ret) {
        returned += e.credit - e.debit;
        returns++;
        continue;
      }
      if (kind == LedgerKind.refund) {
        paidBack += e.debit - e.credit;
        refunds++;
        continue;
      }
      if (e.debit > 0) {
        billed += e.debit;
        if (kind != LedgerKind.payment) bills++;
      }
      if (e.credit > 0) {
        received += e.credit;
        payments++;
      } else if (e.credit < 0) {
        // A reversed later collection (20270230): a negative received
        // amount. It takes its money back off Received, never adds to Billed.
        received += e.credit;
      }
    }
  }
  return StatementWindow(
    opening: opening,
    billed: billed,
    received: received,
    bills: bills,
    payments: payments,
    returned: returned,
    returns: returns,
    paidBack: paidBack,
    refunds: refunds,
  );
}
