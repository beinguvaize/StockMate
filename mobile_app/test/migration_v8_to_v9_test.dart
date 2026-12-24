// The local schema step v8 -> v9: products.barcode. The v8 fixture is today's
// DDL without that column. The cached products and a queued sale survive, and
// the products watermark is forgotten so the next sync fills the barcodes.

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a v8 database upgrades to v9', () async {
    final fresh = AppDatabase.connect(NativeDatabase.memory());
    final ddl = [
      for (final r in await fresh
          .customSelect("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
              "AND name NOT LIKE 'sqlite_%' ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END")
          .get())
        (r.data['sql'] as String).replaceAll(RegExp(r',\s*"barcode" TEXT NULL'), ''),
    ];
    await fresh.close();
    expect(ddl.join().contains('"barcode"'), isFalse, reason: 'the fixture must be the v8 schema');

    final file = File('${Directory.systemTemp.path}/ledgr_v8_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    addTearDown(() {
      if (file.existsSync()) file.deleteSync();
    });
    final raw = sqlite3.open(file.path);
    for (final sql in ddl) {
      raw.execute(sql);
    }
    raw.execute("INSERT INTO products (id, tenant_id, name) VALUES ('P1', 'T1', 'Soap')");
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    raw.execute(
        "INSERT INTO sync_mutations (target_table, action, payload, rpc_name, created_at, is_synced, status, attempts, next_attempt_at) "
        "VALUES ('sales', 'rpc', '{\"p_id\":\"S-OFFLINE\"}', 'process_sale', $now, 0, 'PENDING', 0, $now)");
    for (final t in ['products', 'clients']) {
      raw.execute("INSERT INTO sync_marks (tenant_id, tbl, since, cols) VALUES ('T1', '$t', 1, '*')");
    }
    raw.execute('PRAGMA user_version = 8');
    raw.dispose();

    final db = AppDatabase.connect(NativeDatabase(file));
    addTearDown(db.close);
    final product = await db.select(db.products).getSingle();
    expect(product.name, 'Soap');
    expect(product.barcode, isNull);
    expect((await db.select(db.syncMutations).getSingle()).payload, contains('S-OFFLINE'));
    final marks = await db.customSelect('SELECT tbl FROM sync_marks').get();
    expect(marks.map((r) => r.data['tbl']), ['clients']);

    // The sync that follows writes barcodes into the upgraded table.
    await db.into(db.products).insertOnConflictUpdate(productFromServer(
        {'id': 'P1', 'tenant_id': 'T1', 'name': 'Soap', 'barcode': '8901234567894'}));
    expect((await db.select(db.products).getSingle()).barcode, '8901234567894');
  });
}
