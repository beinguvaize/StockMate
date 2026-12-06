import 'dart:convert';

/// One bill a receipt's money is on (client_payments.allocated_to).
class ReceiptAllocation {
  final String saleId;
  final double amount;
  const ReceiptAllocation(this.saleId, this.amount);
}

/// client_payments.allocated_to as the server sends it (a jsonb list), as the
/// offline cache holds it (the same list, decoded), or a JSON string. Null
/// when the receipt has none: recorded before server 20270104, or a server
/// without the column. An empty list is a new receipt held as an advance.
List<ReceiptAllocation>? parseAllocations(dynamic raw) {
  if (raw == null) return null;
  dynamic v = raw;
  if (v is String) {
    try {
      v = jsonDecode(v);
    } catch (_) {
      return null;
    }
  }
  if (v is! List) return null;
  final out = <ReceiptAllocation>[];
  for (final e in v) {
    if (e is! Map) continue;
    final id = e['sale_id']?.toString();
    final a = e['amount'];
    final amt = a is num ? a.toDouble() : double.tryParse('$a') ?? 0;
    if (id == null || id.isEmpty || amt == 0) continue;
    out.add(ReceiptAllocation(id, amt));
  }
  return out;
}

class ClientPayment {
  final String id;
  final String clientId;
  final String tenantId;
  final String date;           // YYYY-MM-DD
  final double amount;
  final String paymentMethod;  // CASH | CARD | UPI | BANK | CHEQUE
  final String? notes;
  final DateTime? createdAt;
  final List<dynamic>? appliedInvoiceIds;

  /// The bills this receipt's money is on. Null: an old receipt (or an older
  /// server), whose money the server puts on credit bills, oldest first.
  final List<ReceiptAllocation>? allocatedTo;

  /// The bill a one-bill Record payment was made against, if any.
  final String? forSaleId;

  ClientPayment({
    required this.id, required this.clientId, required this.tenantId,
    required this.date, required this.amount, required this.paymentMethod,
    this.notes, this.createdAt, this.appliedInvoiceIds,
    this.allocatedTo, this.forSaleId,
  });

  /// Recorded as one receipt for the whole amount (server 20270104).
  bool get isNewReceipt => allocatedTo != null;

  factory ClientPayment.fromJson(Map<String, dynamic> j) => ClientPayment(
    id: j['id'] as String,
    clientId: (j['client_id'] ?? '') as String,
    tenantId: (j['tenant_id'] ?? '') as String,
    date: (j['date'] ?? '') as String,
    amount: (j['amount'] as num?)?.toDouble() ?? 0,
    paymentMethod: (j['payment_method'] as String?) ?? 'CASH',
    notes: j['notes'] as String?,
    createdAt: j['created_at'] != null ? DateTime.tryParse(j['created_at'] as String) : null,
    appliedInvoiceIds: j['applied_invoice_ids'] as List<dynamic>?,
    allocatedTo: parseAllocations(j['allocated_to']),
    forSaleId: j['for_sale_id'] as String?,
  );
}
