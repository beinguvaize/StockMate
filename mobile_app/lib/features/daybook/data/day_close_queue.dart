// What of this phone's queue stands in the way of closing a day. The queue is
// only read here; it is sent by SyncService.
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart' show JobStatus;
import 'package:mobile_app/core/utils/money.dart';

import 'day_book_rules.dart' show addUp;

/// Tables and calls that move no money of a day. Anything else that is owed
/// counts as money, also a kind added later.
const _noMoney = {'clients', 'suppliers', 'vehicles', 'products', 'product_batches', 'adjust_inventory_atomic'};

const _names = {
  'process_sale': ('bill', 'bills'), 'sales': ('bill change', 'bill changes'), 'void_sale': ('voided bill', 'voided bills'),
  'settle_client_payment': ('collection', 'collections'),
  'edit_client_payment': ('collection change', 'collection changes'),
  'delete_client_payment': ('collection change', 'collection changes'),
  'process_purchase': ('purchase', 'purchases'), 'settle_purchase_payment': ('supplier payment', 'supplier payments'),
  'expenses': ('expense', 'expenses'),
};

Map<String, dynamic> _payload(SyncMutation j) {
  try {
    return Map<String, dynamic>.from(jsonDecode(j.payload) as Map);
  } catch (_) {
    return const {};
  }
}

/// Money entries not delivered yet, in words ("1 bill, 2 collections"); null
/// when there are none. A change to a bill the server refused is left out: it
/// waits for the owner like the bill, and is in no figure.
Future<String?> moneyOwed(AppDatabase db, String tenantId) async {
  final jobs = await (db.select(db.syncMutations)
        ..where((t) => t.status.isIn([...JobStatus.owed, JobStatus.failed]))
        ..orderBy([(t) => OrderingTerm(expression: t.id)]))
      .get();
  final refused = {
    for (final j in jobs)
      if (j.status == JobStatus.failed && j.rpcName == 'process_sale') '${_payload(j)['p_id']}',
  };
  final count = <(String, String), int>{};
  for (final j in jobs) {
    final kind = j.rpcName ?? j.targetTable;
    if (j.status == JobStatus.failed || _noMoney.contains(kind)) continue;
    final p = _payload(j);
    final shop = p['p_tenant_id'] ?? p['tenant_id'];
    if (shop != null && shop != tenantId) continue;
    if (kind == 'sales' && refused.contains('${p['id']}')) continue;
    if (kind == 'void_sale' && refused.contains('${p['p_id']}')) continue;
    final name = _names[kind] ?? ('entry', 'entries');
    count[name] = (count[name] ?? 0) + 1;
  }
  if (count.isEmpty) return null;
  return [for (final MapEntry(:key, :value) in count.entries) '$value ${value == 1 ? key.$1 : key.$2}'].join(', ');
}

/// The field that says what a refused entry was worth, by kind.
const _amountOf = {
  'process_sale': 'p_total_amount', 'settle_client_payment': 'p_amount',
  'process_purchase': 'p_total_amount', 'settle_purchase_payment': 'p_amount', 'expenses': 'amount',
};

/// The cash a refused entry put in the drawer, below 0 when it went out. Of a
/// bill it is what was taken as process_sale records it (offlineSaleTakings): on
/// a cash bill, and on a credit bill of a client. On a credit bill of no client
/// the server posts no cash, sent or not, so it is 0 there; and for UPI.
double _cashMoved(String kind, Map<String, dynamic> p) {
  double n(String key) => (p[key] as num?)?.toDouble() ?? 0;
  String upper(String key) => '${p[key] ?? 'CASH'}'.toUpperCase();
  switch (kind) {
    case 'settle_client_payment':
      return upper('p_method') == 'CASH' ? n('p_amount') : 0;
    case 'process_purchase':
      // As the server posts it: on a credit purchase, the part paid now.
      final credit = upper('p_payment_type') == 'CREDIT';
      if (!credit && upper('p_payment_type') != 'CASH') return 0;
      final total = n('p_total_amount');
      final paid = p['p_paid_amount'] == null ? (credit ? 0.0 : total) : n('p_paid_amount');
      return -paid.clamp(0, total).toDouble();
    case 'settle_purchase_payment':
      return upper('p_method') == 'CASH' ? -n('p_amount') : 0;
    case 'expenses':
      return upper('payment_method') == 'CASH' ? -n('amount') : 0;
  }
  final method = upper('p_payment_method');
  final client = p['p_shop_id'] != null && !const ['', 'WALKIN'].contains(upper('p_shop_id'));
  if (method != 'CASH' && !(method == 'CREDIT' && client)) return 0;
  final total = n('p_total_amount');
  final paid = p['p_paid_amount'] == null ? (p['p_payment_status'] == 'PAID' ? total : 0) : n('p_paid_amount');
  return paid <= 0 ? 0 : (paid > total ? total : paid.toDouble());
}

/// The dialog's line on entries of [date] the server refused, each kind by
/// name with its count and total; null when there are none.
///
/// With cash in them it says what to do. Retry sends an entry with its own
/// date, so it is for before the close. After it, the entry is entered again on
/// the next day: its cash then must not be in this day's count (or, paid out,
/// must be), or the difference and the entry both bring it.
Future<String?> refusedLine(AppDatabase db, String tenantId, String date) async {
  final jobs = await (db.select(db.syncMutations)
        ..where((t) => t.status.equals(JobStatus.failed))
        ..orderBy([(t) => OrderingTerm(expression: t.id)]))
      .get();
  final amounts = <String, List<double>>{};
  final moved = <double>[];
  for (final j in jobs) {
    final kind = j.rpcName ?? j.targetTable;
    final field = _amountOf[kind];
    if (field == null) continue;
    final p = _payload(j);
    final shop = p['p_tenant_id'] ?? p['tenant_id'];
    if (shop != null && shop != tenantId) continue;
    if ('${p['p_date'] ?? p['date']}'.split('T').first != date) continue;
    (amounts[kind] ??= []).add((p[field] as num?)?.toDouble() ?? 0);
    moved.add(_cashMoved(kind, p));
  }
  if (amounts.isEmpty) return null;
  final parts = [
    for (final kind in _amountOf.keys)
      if (amounts[kind] case final List<double> a)
        '${a.length} ${a.length == 1 ? _names[kind]!.$1 : _names[kind]!.$2} of ${Money.inr(addUp(a))}${a.length == 1 ? '' : ' in all'}',
  ];
  final list = parts.length == 1 ? parts.single : '${parts.take(parts.length - 1).join(', ')} and ${parts.last}';
  final one = moved.length == 1;
  final (it, its) = one ? ('it', 'its') : ('them', 'their');
  final start = 'The server refused $list. ${one ? 'It is' : 'They are'} not in these figures';
  final taken = addUp(moved.where((v) => v > 0)), paid = -addUp(moved.where((v) => v < 0));
  if (taken == 0 && paid == 0) return '$start.';
  String money(double v) => v == v.roundToDouble() ? Money.inr(v) : Money.inrExact(v);
  final cash = taken > 0 && paid > 0 ? 'have moved' : taken > 0 ? 'be in the drawer' : 'have left the drawer';
  final count = [
    if (taken > 0) 'do not count the ${money(taken)} taken in cash',
    if (paid > 0) 'count the ${money(paid)} paid in cash as if it were still there',
  ].join(' and ');
  return '$start, but $its cash may $cash. Retry or discard $it before you close. '
      'If you close now, $count; the next day, discard $it and enter $it again.';
}
