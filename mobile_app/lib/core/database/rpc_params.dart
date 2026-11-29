// The exact parameter lists of server functions the phone calls, as
// production has them.
//
// PostgREST picks a function by its parameter NAMES. One name the function
// does not have and it finds no function at all (PGRST202), so the call is
// refused every time. Cash Collection sent `p_invoice_ids` to
// settle_client_payment, which never had it: every Collect failed.
//
// settle_client_payment's list was checked against production's catalog
// (28 Nov 2026). It is the same before and after
// 20261128_b_settle_client_payment_matches_shop_id.sql, which changes only the
// body.

const String kSettleClientPayment = 'settle_client_payment';

/// rpc name -> the parameters production's function takes.
const Map<String, Set<String>> kProductionRpcParams = {
  kSettleClientPayment: {
    'p_id',
    'p_tenant_id',
    'p_client_id',
    'p_amount',
    'p_date',
    'p_method',
    'p_notes',
    'p_recorded_by',
  },
};

/// Keys of [params] that production's [rpc] does not take. Empty for an rpc
/// not listed above.
List<String> unknownRpcParams(String rpc, Map<String, dynamic> params) {
  final known = kProductionRpcParams[rpc];
  if (known == null) return const [];
  return [for (final k in params.keys) if (!known.contains(k)) k];
}

/// [params] without the keys production's [rpc] does not take. Only for
/// replaying jobs queued by an older app version (a queued Collect still
/// carries `p_invoice_ids`): sent as stored it would be refused forever. New
/// calls are built with the right keys and never need this.
Map<String, dynamic> fitToProduction(String rpc, Map<String, dynamic> params) {
  final drop = unknownRpcParams(rpc, params);
  if (drop.isEmpty) return params;
  return {
    for (final e in params.entries)
      if (!drop.contains(e.key)) e.key: e.value,
  };
}

/// One settle_client_payment call with all eight parameters, named exactly
/// as production has them. Nothing relies on a default. The server spreads
/// the money over the client's unpaid bills, oldest first, and writes the
/// client_payments row itself; the phone writes no payment row.
Map<String, dynamic> settleClientPaymentParams({
  required String id,
  required String tenantId,
  required String clientId,
  required double amount,
  required String date,
  required String method,
  String? notes,
  String? recordedBy,
}) =>
    {
      'p_id': id,
      'p_tenant_id': tenantId,
      'p_client_id': clientId,
      'p_amount': amount,
      'p_date': date,
      'p_method': method,
      'p_notes': (notes == null || notes.trim().isEmpty) ? null : notes.trim(),
      'p_recorded_by': recordedBy,
    };

/// How much of [sent] the server says it took in: the part it put on cash
/// bills plus the payment row it wrote. That is all of [sent] for a normal
/// answer. For no answer (queued) or one without the figures, [sent].
double settleRecordedAmount(dynamic answer, double sent) {
  if (answer is! Map || answer['duplicate'] == true) return sent;
  final cash = answer['cash_sale_portion'];
  final row = answer['payment_row_amount'];
  if (cash is! num || row is! num) return sent;
  return cash.toDouble() + row.toDouble();
}
