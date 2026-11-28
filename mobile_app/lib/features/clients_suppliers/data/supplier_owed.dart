/// What the shop owes each supplier: the supplier ledger's closing balance,
/// ported from web `src/lib/supplierOwed.js` (+ the parts of `src/lib/bills.js`
/// it uses) so the phone's "You owe" matches web's for the same supplier.
///
///   closing = every bill
///           - what was paid at the bill and every later payment on it
///           - debit notes (purchase returns)
///           - money paid on account
///
/// Purchases, returns and payments belong to a supplier by supplier_id, or by
/// supplier_name on older rows (name-only bills). A payment with no
/// purchase_id is money on account. Above 0 is owed; below 0 is an advance.
/// Display only; nothing here writes.
library;

const _burstMs = 10 * 60 * 1000;

double _n(Object? v) => v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;
int _at(Map<String, dynamic> p) =>
    (DateTime.tryParse('${p['created_at'] ?? p['date'] ?? ''}') ?? DateTime(1970))
        .millisecondsSinceEpoch;
double _amountOf(Map<String, dynamic> p) => _n(p['total_amount'] ?? p['total_cost']);

/// A bill: purchase lines grouped by bill_id, or (older rows) by supplier +
/// date + payment type within a 10-minute burst. As web groupPurchasesIntoBills.
class SupplierBill {
  final List<Map<String, dynamic>> lines;
  final double total;
  final double paid;
  SupplierBill(this.lines)
      : total = lines.fold(0.0, (s, r) => s + _amountOf(r)),
        paid = lines.fold(0.0, (s, r) => s + _n(r['paid_amount']));
}

List<SupplierBill> groupPurchasesIntoBills(Iterable<Map<String, dynamic>> rows) {
  final byBillId = <String, List<Map<String, dynamic>>>{};
  final legacy = <Map<String, dynamic>>[];
  for (final p in rows) {
    final b = p['bill_id'];
    if (b != null && '$b'.isNotEmpty) {
      (byBillId['$b'] ??= []).add(p);
    } else {
      legacy.add(p);
    }
  }
  final groups = <List<Map<String, dynamic>>>[
    for (final l in byBillId.values) [...l]..sort((a, b) => _at(a).compareTo(_at(b))),
  ];
  final byKey = <String, List<Map<String, dynamic>>>{};
  for (final p in legacy) {
    final key = [
      p['supplier_id'] ?? p['supplier_name'],
      p['date'],
      '${p['payment_type'] ?? ''}'.toUpperCase(),
    ].join('|');
    (byKey[key] ??= []).add(p);
  }
  for (final list in byKey.values) {
    final sorted = [...list]..sort((a, b) => _at(a).compareTo(_at(b)));
    var chunk = <Map<String, dynamic>>[];
    for (final r in sorted) {
      if (chunk.isNotEmpty && (_at(r) - _at(chunk.last)).abs() > _burstMs) {
        groups.add(chunk);
        chunk = [];
      }
      chunk.add(r);
    }
    if (chunk.isNotEmpty) groups.add(chunk);
  }
  return groups.map(SupplierBill.new).toList();
}

bool _belongs(String id, String? name, Map<String, dynamic> row) =>
    row['supplier_id'] == id || (name != null && row['supplier_name'] == name);

/// One supplier's ledger closing balance across all history, as web
/// supplierLedgerFor(...).closing.
double supplierClosing({
  required String supplierId,
  String? supplierName,
  Iterable<Map<String, dynamic>> purchases = const [],
  Iterable<Map<String, dynamic>> purchaseReturns = const [],
  Iterable<Map<String, dynamic>> supplierPayments = const [],
}) {
  bool mine(Map<String, dynamic> r) => _belongs(supplierId, supplierName, r);
  final bills = groupPurchasesIntoBills(purchases.where(mine));
  // Spent advances are soft-deleted and replaced by allocation rows.
  final payments = supplierPayments.where((p) => p['deleted_at'] == null).where(mine).toList();
  double balance = 0;
  for (final b in bills) {
    final ids = {for (final l in b.lines) l['id']};
    final linkedSum = payments
        .where((p) => p['purchase_id'] != null && ids.contains(p['purchase_id']))
        .fold(0.0, (s, p) => s + _n(p['amount']));
    final atBill = b.paid - linkedSum;
    // Money handed over at the counter is part of the bill; later payments
    // are their own credits.
    balance += b.total - (atBill > 0.01 ? atBill : 0) - linkedSum;
  }
  for (final r in purchaseReturns.where(mine)) {
    balance -= _n(r['total_amount']);
  }
  for (final p in payments.where((p) => p['purchase_id'] == null)) {
    balance -= _n(p['amount']);
  }
  return balance;
}

/// supplier id -> closing balance, for every supplier given (id, name).
Map<String, double> closingBySupplier(
  Iterable<({String id, String? name})> suppliers, {
  Iterable<Map<String, dynamic>> purchases = const [],
  Iterable<Map<String, dynamic>> purchaseReturns = const [],
  Iterable<Map<String, dynamic>> supplierPayments = const [],
}) =>
    {
      for (final s in suppliers)
        s.id: supplierClosing(
          supplierId: s.id,
          supplierName: s.name,
          purchases: purchases,
          purchaseReturns: purchaseReturns,
          supplierPayments: supplierPayments,
        ),
    };
