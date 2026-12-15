/// One row of client_refunds (server 20270186): money paid back to a
/// customer in Cash, UPI or Bank. clientId null = walk-in.
class ClientRefund {
  final String id;
  final String? clientId;
  final String? returnId;
  final double amount;
  final String method;
  final String date;
  final String? notes;

  /// RETURN (paid back with a return) or CREDIT ("Pay back credit").
  final String? source;
  final DateTime? createdAt;

  const ClientRefund({
    required this.id,
    this.clientId,
    this.returnId,
    required this.amount,
    required this.method,
    required this.date,
    this.notes,
    this.source,
    this.createdAt,
  });

  static const columns =
      'id, client_id, return_id, amount, method, date, notes, source, created_at';

  factory ClientRefund.fromMap(Map<String, dynamic> m) => ClientRefund(
        id: '${m['id']}',
        clientId: m['client_id'] as String?,
        returnId: m['return_id'] as String?,
        amount: (m['amount'] as num?)?.toDouble() ?? 0,
        method: ((m['method'] as String?) ?? 'CASH').toUpperCase(),
        date: ((m['date'] ?? '') as String).length >= 10
            ? (m['date'] as String).substring(0, 10)
            : (m['date'] ?? '') as String,
        notes: m['notes'] as String?,
        source: m['source'] as String?,
        createdAt: m['created_at'] == null
            ? null
            : DateTime.tryParse('${m['created_at']}'),
      );
}
