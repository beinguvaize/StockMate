// What of this phone's queue stands in the way of closing a day. The queue is
// only read here; it is sent by SyncService.
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart' show JobStatus;
import 'package:mobile_app/core/database/unsynced_sales.dart';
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

/// Money entries not delivered yet, in words ("1 bill, 2 collections"); null
/// when there are none. A change to a bill the server refused is left out: it
/// waits for the owner like the bill, and is in no figure.
Future<String?> moneyOwed(AppDatabase db, String tenantId) async {
  Map<String, dynamic> read(SyncMutation j) {
    try {
      return Map<String, dynamic>.from(jsonDecode(j.payload) as Map);
    } catch (_) {
      return const {};
    }
  }

  final jobs = await (db.select(db.syncMutations)
        ..where((t) => t.status.isIn([...JobStatus.owed, JobStatus.failed]))
        ..orderBy([(t) => OrderingTerm(expression: t.id)]))
      .get();
  final refused = {
    for (final j in jobs)
      if (j.status == JobStatus.failed && j.rpcName == 'process_sale') '${read(j)['p_id']}',
  };
  final count = <(String, String), int>{};
  for (final j in jobs) {
    final kind = j.rpcName ?? j.targetTable;
    if (j.status == JobStatus.failed || _noMoney.contains(kind)) continue;
    final p = read(j);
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

/// The dialog's line on bills of [date] the server refused; null when there
/// are none.
Future<String?> refusedBillsLine(AppDatabase db, String tenantId, String date) async {
  final bills = [
    for (final o in await unsyncedOps(db, tenantId))
      if (o.state == UnsyncedState.refused && o.date == date) o.toSaleRow(),
  ];
  if (bills.isEmpty) return null;
  final total = addUp([for (final b in bills) b['totalAmount'] as double]);
  return bills.length == 1
      ? 'The server refused 1 bill of ${Money.inr(total)}. It is not in these figures, but its cash may be in the drawer.'
      : 'The server refused ${bills.length} bills of ${Money.inr(total)} in all. They are not in these figures, but their cash may be in the drawer.';
}
