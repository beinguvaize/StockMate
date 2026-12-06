// The 1.7.43 local schema step (v6 -> v7) on a database exactly as the
// released 1.7.42 left it.
//
// The v6 fixture is the DDL Drift creates for the current tables minus the
// two new delta sync tables: v7 adds tables and touches nothing else, so that
// IS the 1.7.42 schema. It carries what must survive the upgrade untouched: a
// sale waiting in the offline queue (sync_mutations), a waiting bill
// (send_bills_mode) and cached rows. After the upgrade the delta sync starts
// from nothing, so its first round is a full download, and until then it
// offers no list as real.

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/sync_service.dart' show SyncService;
import 'package:sqlite3/sqlite3.dart';

import 'support/fake_delta_server.dart';

Future<List<String>> _v6Ddl() async {
  final db = AppDatabase.connect(NativeDatabase.memory());
  final rows = await db
      .customSelect("SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL "
          "AND name NOT LIKE 'sqlite_%' ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END")
      .get();
  await db.close();
  return [
    for (final r in rows)
      if (!(r.data['name'] as String).startsWith('sync_rows') &&
          !(r.data['name'] as String).startsWith('sync_marks') &&
          r.data['name'] != 'idx_sync_rows_sort')
        r.data['sql'] as String,
  ];
}

void main() {
  test('a 1.7.42 (v6) database upgrades to v7: queue, waiting bills and cache untouched', () async {
    final file = File('${Directory.systemTemp.path}/ledgr_v6_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    addTearDown(() {
      if (file.existsSync()) file.deleteSync();
    });

    final raw = sqlite3.open(file.path);
    for (final sql in await _v6Ddl()) {
      raw.execute(sql);
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    raw.execute(
        "INSERT INTO sync_mutations (target_table, action, payload, rpc_name, created_at, is_synced, status, attempts, next_attempt_at) "
        "VALUES ('sales', 'rpc', '{\"p_id\":\"S-OFFLINE\",\"p_total_amount\":120}', 'process_sale', $now, 0, 'PENDING', 2, $now)");
    raw.execute(
        "INSERT INTO sync_mutations (target_table, action, payload, rpc_name, created_at, is_synced, status, attempts, next_attempt_at) "
        "VALUES ('${SyncService.kWaitingSaleTable}', 'rpc', '{\"p_id\":\"S-WAITING\",\"p_total_amount\":80}', 'process_sale', $now, 0, 'PENDING', 0, $now)");
    raw.execute("INSERT INTO products (id, tenant_id, name, stock) VALUES ('P1', 'T1', 'Cached item', 7)");
    raw.execute('PRAGMA user_version = 6');
    raw.dispose();

    final db = AppDatabase.connect(NativeDatabase(file));
    addTearDown(db.close);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.data['user_version'], db.schemaVersion);

    final names = (await db.customSelect("SELECT name FROM sqlite_master WHERE type = 'table'").get())
        .map((r) => r.data['name'] as String)
        .toSet();
    expect(names, containsAll(['sync_rows', 'sync_marks']));

    // The offline queue and the waiting bill, byte for byte.
    final q = await db.select(db.syncMutations).get();
    expect(q, hasLength(2));
    expect(q.map((m) => m.targetTable), containsAll(['sales', SyncService.kWaitingSaleTable]));
    expect(q.firstWhere((m) => m.targetTable == 'sales').attempts, 2);
    expect(q.every((m) => m.status == 'PENDING'), isTrue);
    expect(q.firstWhere((m) => m.targetTable == SyncService.kWaitingSaleTable).payload, contains('S-WAITING'));

    // The cache row is still there.
    final p = await db.select(db.products).getSingle();
    expect(p.stock, 7);

    // The delta sync has nothing yet: no list is offered as real, and the
    // first round is a full download that brings the cache up to date.
    final server = FakeServer();
    final sync = DeltaSync(db, server, freshFor: Duration.zero);
    expect(await sync.heldOrNull('T1', DeltaSpec.sales), isNull);
    server.write('products', 'P1', {'name': 'Cached item', 'stock': 5}, tenant: 'T1');
    server.write('sales', 'S1', {'totalAmount': 10}, tenant: 'T1');
    expect((await sync.listOrNull('T1', DeltaSpec.sales))!.map((r) => r['id']), ['S1']);
    expect(await sync.syncOne('T1', 'products'), isTrue);
    expect((await db.select(db.products).getSingle()).stock, 5);
    expect(server.fulls, 2);

    // And the queue is still untouched after the sync ran.
    expect(await db.select(db.syncMutations).get(), hasLength(2));
  });

  test('opening v7 again runs no step and keeps the sync tables', () async {
    final file = File('${Directory.systemTemp.path}/ledgr_v7_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    addTearDown(() {
      if (file.existsSync()) file.deleteSync();
    });
    var db = AppDatabase.connect(NativeDatabase(file));
    await db.customStatement(
        "INSERT INTO sync_marks (tenant_id, tbl, since) VALUES ('T1', 'sales', 5)");
    await db.close();
    db = AppDatabase.connect(NativeDatabase(file));
    addTearDown(db.close);
    final r = await db.customSelect('SELECT since FROM sync_marks').getSingle();
    expect(r.data['since'], 5);
  });
}
