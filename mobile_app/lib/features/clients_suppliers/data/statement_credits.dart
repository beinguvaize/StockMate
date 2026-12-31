/// When money against a sale actually arrived.
///
/// A sale is dated when the BILL was raised. Crediting its whole paidAmount on
/// that date is wrong the moment part of it was collected later: a 10 Aug bill
/// showed the full 4,960 on the 10th though 1,185 was not handed over until the
/// 31st. `post_sale_to_ledger` writes one row per payment event with its own
/// date, so those rows decide the dates.
///
/// Kept out of the widget so it can be checked without opening the app — the
/// web twin (src/lib/clientStatement.js) was lifted out of its component for
/// exactly this reason, after a double-credit survived until a closing balance
/// visibly disagreed with what was owed.
library;

import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart'
    show ReceiptAllocation;

/// One credit to show on the statement.
class StatementCredit {
  final String date;
  final double amount;
  /// True when this arrived after the bill — worth saying on screen, because a
  /// later collection is a different event from money taken at the till.
  final bool collectedLater;

  /// True for an OUT row on the sale: money taken back off the bill (a later
  /// collection reversed, 20270230). [amount] stays positive; the statement
  /// shows it as a NEGATIVE received amount (owed again), never as billed.
  final bool reversal;

  const StatementCredit({
    required this.date,
    required this.amount,
    required this.collectedLater,
    this.reversal = false,
  });
}

double _num(dynamic v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? 0;
  return 0;
}

/// Credits for one sale, one per payment event.
///
/// Falls back to a single credit of [fallbackAmount] on [fallbackDate] when the
/// ledger has nothing for this sale — offline, or a query that failed. That is
/// still correct whenever nothing was collected late, which is the ordinary
/// case, so the statement degrades rather than emptying.
List<StatementCredit> creditsForSale({
  required String saleId,
  required double fallbackAmount,
  required String fallbackDate,
  required List<Map<String, dynamic>> receipts,
}) {
  final events = receipts.where((r) {
    if ((r['ref_id'] ?? '').toString() != saleId) return false;
    // Only sale rows: an expense or a client payment against the same id space
    // would be somebody else's money.
    final t = (r['ref_type'] ?? 'SALE').toString().toUpperCase();
    return t == 'SALE';
  }).toList();

  if (events.isEmpty) {
    return fallbackAmount > 0
        ? [StatementCredit(
            date: fallbackDate, amount: fallbackAmount, collectedLater: false)]
        : const [];
  }

  final out = <StatementCredit>[];
  for (final e in events) {
    final amt = _num(e['amount']);
    if (amt == 0) continue;
    final out_ = (e['direction'] ?? 'IN').toString().toUpperCase() == 'OUT';
    out.add(StatementCredit(
      date: (e['date'] ?? fallbackDate).toString().split('T').first,
      amount: amt,
      collectedLater:
          !out_ && (e['note'] ?? '').toString().startsWith('Collection'),
      reversal: out_,
    ));
  }
  // Every event summed to zero (a posting and its reversal): show nothing
  // rather than a zero-value row.
  return out;
}

// ─── Collections are receipts (server 20270104) ──────────────────────────────
//
// On a server with this change, money a client hands over later is ONE
// client_payments receipt. When the server spreads it onto a bill that was not
// a credit bill, it raises that bill's paidAmount too (and its invoice's
// paid_amount), and records how much in sales.receipt_paid and in the
// receipt's allocated_to. The statement already shows the receipt as its own
// row, so the "paid at sale" credit worked out from the bill must leave that
// part out, or the same money is credited twice.
//
// On an older server (production until it is migrated) neither column exists:
// every figure here is 0 and the statement is exactly what it was.

/// What receipts put on each bill: sales.receipt_paid where the bill carries
/// it, else the sum of the receipts' allocations naming it.
Map<String, double> receiptMoneyBySale({
  required Map<String, double> saleReceiptPaid,
  required Iterable<List<ReceiptAllocation>?> allocations,
}) {
  final fromReceipts = <String, double>{};
  for (final list in allocations) {
    for (final a in list ?? const <ReceiptAllocation>[]) {
      fromReceipts[a.saleId] = (fromReceipts[a.saleId] ?? 0) + a.amount;
    }
  }
  final out = <String, double>{...fromReceipts};
  saleReceiptPaid.forEach((id, v) {
    if (v > 0) out[id] = v;
  });
  return out;
}

/// The bill's own money: what was paid with it at the counter (or collected
/// the old way), never what a receipt put there.
double ownPaid(double paid, double receiptMoney) {
  final v = paid - receiptMoney;
  return v > 0.004 ? v : 0;
}

/// The second line of a receipt row: which bills its money went to.
/// Null for an old receipt (the server never said), so nothing is invented.
String? receiptBillsLine({
  required List<ReceiptAllocation>? allocations,
  required double amount,
  required String Function(String saleId) billName,
}) {
  if (allocations == null) return null;
  if (allocations.isEmpty) return 'kept as advance';
  final names = [for (final a in allocations) billName(a.saleId)];
  final on = allocations.fold<double>(0, (t, a) => t + a.amount);
  final rest = amount - on > 0.5 ? ', rest as advance' : '';
  return 'on ${names.join(', ')}$rest';
}
