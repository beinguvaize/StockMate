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

/// What a refused entry was worth, by kind, and whether its cash came in.
const _refusable = {
  'process_sale': (amount: 'p_total_amount', cashIn: true),
  'settle_client_payment': (amount: 'p_amount', cashIn: true),
  'process_purchase': (amount: 'p_total_amount', cashIn: false),
  'settle_purchase_payment': (amount: 'p_amount', cashIn: false),
  'expenses': (amount: 'amount', cashIn: false),
};

/// The cash a refused entry put in the drawer: a cash collection, or what was
/// taken on a bill as process_sale records it (offlineSaleTakings): on a cash
/// bill, and on a credit bill of a client. 0 for UPI and for money that went out.
double _cashIn(String kind, Map<String, dynamic> p) {
  double n(String key) => (p[key] as num?)?.toDouble() ?? 0;
  String upper(String key) => '${p[key] ?? 'CASH'}'.toUpperCase();
  if (kind == 'settle_client_payment') return upper('p_method') == 'CASH' ? n('p_amount') : 0;
  if (kind != 'process_sale') return 0;
  final method = upper('p_payment_method');
  final client = p['p_shop_id'] != null && !const ['', 'WALKIN'].contains(upper('p_shop_id'));
  if (method != 'CASH' && !(method == 'CREDIT' && client)) return 0;
  final total = n('p_total_amount');
  final paid = p['p_paid_amount'] == null ? (p['p_payment_status'] == 'PAID' ? total : 0) : n('p_paid_amount');
  return paid <= 0 ? 0 : (paid > total ? total : paid.toDouble());
}

/// The dialog's line on entries of [date] the server refused, each kind by
/// name with its count and total; null when there are none. Cash of theirs that
/// came in is not to be counted: the next day starts from the count, and the
/// entry made again on it would bring the same cash a second time.
Future<String?> refusedLine(AppDatabase db, String tenantId, String date) async {
  final jobs = await (db.select(db.syncMutations)
        ..where((t) => t.status.equals(JobStatus.failed))
        ..orderBy([(t) => OrderingTerm(expression: t.id)]))
      .get();
  final amounts = <String, List<double>>{};
  final cashTaken = <double>[];
  for (final j in jobs) {
    final kind = j.rpcName ?? j.targetTable;
    final rule = _refusable[kind];
    if (rule == null) continue;
    final p = _payload(j);
    final shop = p['p_tenant_id'] ?? p['tenant_id'];
    if (shop != null && shop != tenantId) continue;
    if ('${p['p_date'] ?? p['date']}'.split('T').first != date) continue;
    (amounts[kind] ??= []).add((p[rule.amount] as num?)?.toDouble() ?? 0);
    cashTaken.add(_cashIn(kind, p));
  }
  if (amounts.isEmpty) return null;
  final parts = [
    for (final kind in _refusable.keys)
      if (amounts[kind] case final List<double> a)
        '${a.length} ${a.length == 1 ? _names[kind]!.$1 : _names[kind]!.$2} of ${Money.inr(addUp(a))}${a.length == 1 ? '' : ' in all'}',
  ];
  final list = parts.length == 1 ? parts.single : '${parts.take(parts.length - 1).join(', ')} and ${parts.last}';
  final cashIn = {for (final kind in amounts.keys) _refusable[kind]!.cashIn};
  final cash = cashIn.length > 1 ? 'have moved' : cashIn.single ? 'be in the drawer' : 'have left the drawer';
  final taken = addUp(cashTaken);
  final whole = taken == taken.roundToDouble();
  final dont = taken > 0 ? ' Do not count the ${whole ? Money.inr(taken) : Money.inrExact(taken)} taken in cash.' : '';
  return amounts.length == 1 && amounts.values.single.length == 1
      ? 'The server refused $list. It is not in these figures, but its cash may $cash.$dont'
      : 'The server refused $list. They are not in these figures, but their cash may $cash.$dont';
}
