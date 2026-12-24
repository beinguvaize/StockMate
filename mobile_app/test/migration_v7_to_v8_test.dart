// The local schema step v7 -> v8 (collections are receipts, server 20270104):
// sales.receipt_paid, client_payments.allocated_to_json and .for_sale_id.
//
// The v7 fixture is today's DDL without those three columns, which IS the v7
// schema (v8 adds them and touches nothing else). It holds what must survive
// the upgrade: a queued sale, a cached sale and a cached receipt.

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:sqlite3/sqlite3.dart';

Future<List<String>> _v7Ddl() async {
  final db = AppDatabase.connect(NativeDatabase.memory());
  final rows = await db
      .customSelect("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
          "AND name NOT LIKE 'sqlite_%' ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END")
      .get();
  await db.close();
  return [
    for (final r in rows)
      (r.data['sql'] as String)
          .replaceAll(RegExp(r',\s*"receipt_paid" REAL NOT NULL DEFAULT 0\.0'), '')
          .replaceAll(RegExp(r',\s*"allocated_to_json" TEXT NULL'), '')
          .replaceAll(RegExp(r',\s*"for_sale_id" TEXT NULL'), ''),
  ];
}

void main() {
  test('a v7 database upgrades to v8: rows kept, new columns empty', () async {
    final ddl = await _v7Ddl();
    expect(ddl.join().contains('receipt_paid'), isFalse,
        reason: 'the fixture must be the v7 schema');
    final file = File(
        '${Directory.systemTemp.path}/ledgr_v7_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    addTearDown(() {
      if (file.existsSync()) file.deleteSync();
    });
    final raw = sqlite3.open(file.path);
    for (final sql in ddl) {
      raw.execute(sql);
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    raw.execute(
        "INSERT INTO sync_mutations (target_table, action, payload, rpc_name, created_at, is_synced, status, attempts, next_attempt_at) "
        "VALUES ('sales', 'rpc', '{\"p_id\":\"S-OFFLINE\"}', 'process_sale', $now, 0, 'PENDING', 1, $now)");
    raw.execute(
        "INSERT INTO sales (id, tenant_id, client_id, payment_method, payment_status, subtotal, tax, total_amount, paid_amount, date, items_json) "
        "VALUES ('S1', 'T1', 'C1', 'CASH', 'PARTIAL', 500, 0, 500, 200, $now, '[]')");
    raw.execute(
        "INSERT INTO client_payments (id, tenant_id, client_id, amount, date, payment_method) "
        "VALUES ('P1', 'T1', 'C1', 150, '2026-12-01', 'CASH')");
    raw.execute('PRAGMA user_version = 7');
    raw.dispose();

    final db = AppDatabase.connect(NativeDatabase(file));
    addTearDown(db.close);
    final v = await db.customSelect('PRAGMA user_version').getSingle();
    expect(v.data['user_version'], db.schemaVersion);

    final sale = await db.select(db.sales).getSingle();
    expect(sale.paidAmount, 200);
    expect(sale.receiptPaid, 0);
    final pay = await db.select(db.clientPayments).getSingle();
    expect(pay.amount, 150);
    expect(pay.allocatedToJson, isNull);
    expect(pay.forSaleId, isNull);
    final q = await db.select(db.syncMutations).getSingle();
    expect(q.payload, contains('S-OFFLINE'));
    expect(q.attempts, 1);

    // A row from a migrated server fills them; the offline read hands them on.
    await db.into(db.clientPayments).insertOnConflictUpdate(clientPaymentFromServer({
      'id': 'P2',
      'tenant_id': 'T1',
      'client_id': 'C1',
      'amount': 300,
      'date': '2026-12-02',
      'payment_method': 'UPI',
      'allocated_to': [
        {'sale_id': 'S1', 'amount': 300}
      ],
      'for_sale_id': 'S1',
    }));
    final cached = await cachedClientPayments(db, 'T1', clientId: 'C1');
    final p2 = cached.firstWhere((r) => r['id'] == 'P2');
    expect(p2['allocated_to'], [
      {'sale_id': 'S1', 'amount': 300}
    ]);
    expect(p2['for_sale_id'], 'S1');
    // An old server's row has neither: stays an old receipt.
    expect(cached.firstWhere((r) => r['id'] == 'P1').containsKey('allocated_to'),
        isFalse);
  });

  test('a fresh install has the v8 columns', () async {
    final db = AppDatabase.connect(NativeDatabase.memory());
    addTearDown(db.close);
    final cols = (await db.customSelect('PRAGMA table_info(sales)').get())
        .map((r) => r.data['name'])
        .toSet();
    expect(cols, contains('receipt_paid'));
  });
}
