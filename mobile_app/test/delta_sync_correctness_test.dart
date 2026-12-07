// Delta sync correctness (lib/core/database/delta_sync.dart), against the
// requirements for the 1.7.43 port:
//
//  - property: after ANY sequence of server changes (inserts, edits, soft
//    deletes, undeletes, hard deletes, rows moving out of / into a capped
//    list, rows with no created_at, late commits inside the overlap, updated_at
//    running backwards, another shop writing alongside, failed rounds), every
//    list the phone keeps by deltas equals what the old full fetch returns.
//  - a failed round (offline, or a drop after the probe) moves no watermark
//    and changes nothing held; the next round catches up.
//  - the watermark boundary is inclusive.
//  - keyset paging: a row changing while the pages are read is not skipped.
//  - a missing or corrupt local copy reloads in full, and is never offered as
//    a real (empty or partial) list in between.

import 'dart:convert';
import 'dart:math';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart'
    show compareClientRows;

import 'support/fake_delta_server.dart';

const _sec = 1000000;

final dayBook = DeltaSpec.byKey('m.day_book')!;

/// The keys the property test keeps by deltas.
final propertyKeys = {'sales', 'expenses', 'clients', 'products', 'm.day_book'};

/// Changes [table] while the changed rows are being paged.
class RacingServer extends FakeServer {
  void Function()? onSecondPage;
  int _calls = 0;

  @override
  Future<List<Map<String, dynamic>>> changed(
      DeltaSpec spec, String tenantId, String sinceIso,
      {String? afterUpd, String? afterId, int limit = 1000}) async {
    final page = await super.changed(spec, tenantId, sinceIso,
        afterUpd: afterUpd, afterId: afterId, limit: limit);
    if (++_calls == 1) onSecondPage?.call();
    return page;
  }
}

void main() {
  late AppDatabase db;
  late FakeServer server;
  late DeltaSync sync;

  DeltaSync engine() => DeltaSync(db, server,
      freshFor: Duration.zero, random: Random(1), localNow: () => DateTime(2026, 11, 28, 12));

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    server = FakeServer();
    sync = engine();
  });
  tearDown(() => db.close());

  String enc(List<Map<String, dynamic>> rows) => jsonEncode(rows);

  /// Every kept list against the old full fetch.
  Future<void> expectAllMatch(String why) async {
    for (final spec in [DeltaSpec.sales, DeltaSpec.expenses]) {
      final held = await sync.heldOrNull(t, spec);
      expect(held, isNotNull, reason: '${spec.key} trusted after a round ($why)');
      expect(enc(held!), enc(server.fullList(spec, t)), reason: '${spec.key}: $why');
    }
    final clients = (await sync.heldOrNull(t, DeltaSpec.clients))!..sort(compareClientRows);
    final fullClients = server.fullList(DeltaSpec.clients, t)..sort(compareClientRows);
    expect(enc(clients), enc(fullClients), reason: 'clients: $why');

    final products = await (db.select(db.products)..where((p) => p.tenantId.equals(t))).get();
    expect({for (final p in products) p.id: p.stock},
        {for (final r in server.fullList(DeltaSpec.products, t)) r['id']: (r['stock'] as num).toDouble()},
        reason: 'products: $why');

    final days = await (db.select(db.dayBookLocal)..where((d) => d.tenantId.equals(t))).get();
    expect({for (final d in days) d.id: d.closingBalance},
        {for (final r in server.fullList(dayBook, t)) r['id']: (r['closing_balance'] as num?)?.toDouble()},
        reason: 'day book: $why');
  }

  group('property: delta-kept lists equal a fresh full fetch', () {
    for (var seed = 0; seed < 30; seed++) {
      test('seed $seed', () async {
        final rng = Random(seed);
        var n = 0;
        String nid(String p) => '$p${(n++).toString().padLeft(5, '0')}';
        final sales = <String>[], expenses = <String>[], clients = <String>[];
        final products = <String>[], days = <String>[];

        // A shop past the caps: 560 sales (cap 500 + margin 50), 130 expenses
        // (cap 100), and rows of another shop alongside.
        for (var i = 0; i < 560; i++) {
          final id = nid('S');
          sales.add(id);
          server.write('sales', id, {'totalAmount': i});
          server.tick(const Duration(seconds: 7));
        }
        for (var i = 0; i < 130; i++) {
          final id = nid('E');
          expenses.add(id);
          server.write('expenses', id, {'amount': i});
          server.tick(const Duration(seconds: 3));
        }
        for (var i = 0; i < 25; i++) {
          final id = nid('C');
          clients.add(id);
          server.write('clients', id, {'name': ['Asha', 'asha', 'Babu', 'Chitra', null][i % 5], 'outstanding_balance': i * 10});
        }
        for (var i = 0; i < 15; i++) {
          final id = nid('P');
          products.add(id);
          server.write('products', id, {'name': 'Item $i', 'stock': 10});
        }
        for (var i = 0; i < 10; i++) {
          final id = nid('D');
          days.add(id);
          server.write('day_book', id, {'date': '2026-11-${(i + 1).toString().padLeft(2, '0')}', 'closing_balance': i * 100});
        }
        for (var i = 0; i < 40; i++) {
          server.write('sales', nid('X'), {'totalAmount': 1}, tenant: t2);
        }

        server.tick(const Duration(seconds: 1));
        await sync.sync(t, tables: propertyKeys);
        await expectAllMatch('first load');

        String pick(List<String> l) => l[rng.nextInt(l.length)];
        int? lateAt() => rng.nextInt(4) == 0 ? server.now - rng.nextInt(100) * _sec : null;

        for (var step = 0; step < 70; step++) {
          final at = lateAt();
          switch (rng.nextInt(14)) {
            case 0: // a new sale, now
              final id = nid('S');
              sales.add(id);
              server.write('sales', id, {'totalAmount': step}, at: at);
            case 1: // a sale entered with an old date: below the list's window
              final id = nid('S');
              sales.add(id);
              server.write('sales', id,
                  {'totalAmount': step, 'created_at': microsIso(server.now - rng.nextInt(30) * 86400 * _sec)});
            case 2: // an edit (payment)
              server.write('sales', pick(sales), {'paidAmount': step}, at: at);
            case 3: // soft delete
              server.write('sales', pick(sales), {}, delete: true, at: at);
            case 4: // undelete
              server.write('sales', pick(sales), {'deleted_at': null});
            case 5: // a sale's date moved: out of, or into, the newest 500
              server.write('sales', pick(sales), {
                'created_at': rng.nextBool()
                    ? microsIso(server.now - rng.nextInt(60) * 86400 * _sec)
                    : microsIso(server.now)
              });
            case 6: // no created_at at all (sorts first, as in Postgres)
              server.write('sales', pick(sales), {'created_at': null});
            case 7: // expenses: new, deleted, moved
              final r = rng.nextInt(3);
              if (r == 0) {
                final id = nid('E');
                expenses.add(id);
                server.write('expenses', id, {'amount': step}, at: at);
              } else if (r == 1) {
                server.write('expenses', pick(expenses), {}, delete: true);
              } else {
                server.write('expenses', pick(expenses),
                    {'created_at': microsIso(server.now - rng.nextInt(20) * 86400 * _sec)});
              }
            case 8: // clients: balance to 0, renamed, deleted, new
              final r = rng.nextInt(4);
              if (r == 0) {
                server.write('clients', pick(clients), {'outstanding_balance': 0}, at: at);
              } else if (r == 1) {
                server.write('clients', pick(clients), {'name': 'Renamed $step'});
              } else if (r == 2) {
                server.write('clients', pick(clients), {}, delete: true);
              } else {
                final id = nid('C');
                clients.add(id);
                server.write('clients', id, {'name': 'New $step'});
              }
            case 9: // stock moves; sometimes two writes with updated_at backwards
              final p = pick(products);
              server.write('products', p, {'stock': rng.nextInt(50)});
              if (rng.nextBool()) {
                server.write('products', p, {'stock': rng.nextInt(50)},
                    at: server.now - 3 * _sec);
              }
            case 10: // product deleted / back
              server.write('products', pick(products), {'deleted_at': rng.nextBool() ? microsIso(server.now) : null});
            case 11: // day book: hard delete, or written again under the same id
              final d = pick(days);
              if (server.tables['day_book']!.containsKey(d) && rng.nextBool()) {
                server.hardDelete('day_book', d);
              } else {
                server.write('day_book', d, {'date': '2026-11-20', 'closing_balance': step * 3});
              }
            case 12: // the other shop
              server.write('sales', nid('X'), {'totalAmount': 2}, tenant: t2);
            case 13: // nothing
              break;
          }
          server.tick(Duration(seconds: 1 + rng.nextInt(400)));

          if (rng.nextInt(10) < 7) {
            if (rng.nextInt(8) == 0) {
              // A round that fails: nothing held changes.
              final before = enc((await sync.heldOrNull(t, DeltaSpec.sales))!);
              server.offline = true;
              await expectLater(sync.sync(t, tables: propertyKeys), throwsA(isA<DeltaNetError>()));
              server.offline = false;
              expect(enc((await sync.heldOrNull(t, DeltaSpec.sales))!), before);
            } else {
              await sync.sync(t, tables: propertyKeys);
              await expectAllMatch('seed $seed step $step');
            }
          }
        }
        await sync.sync(t, tables: propertyKeys);
        await expectAllMatch('seed $seed end');
      });
    }
  });

  group('failed rounds and the watermark', () {
    test('offline: the round throws DeltaNetError, no watermark moves, the next round catches up', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      server.tick(const Duration(minutes: 3));
      await sync.sync(t, tables: {'sales'});
      final mark0 = (await sync.store.marks(t))['sales']!.since;
      server.tick(const Duration(minutes: 10));
      server.write('sales', 'S2', {'totalAmount': 2});
      server.offline = true;
      await expectLater(sync.sync(t, tables: {'sales'}), throwsA(isA<DeltaNetError>()));
      expect((await sync.store.marks(t))['sales']!.since, mark0);
      // Offline, the screen gets the synced copy, never an empty list.
      expect((await sync.heldOrNull(t, DeltaSpec.sales))!.map((r) => r['id']), ['S1']);
      await expectLater(sync.listOrNull(t, DeltaSpec.sales), throwsA(isA<DeltaNetError>()));
      server.offline = false;
      server.tick(const Duration(hours: 2));
      await sync.sync(t, tables: {'sales'});
      expect((await sync.heldOrNull(t, DeltaSpec.sales))!.map((r) => r['id']), ['S2', 'S1']);
    });

    test('a drop after the probe leaves that table\'s watermark where it was', () async {
      server.write('clients', 'C1', {'name': 'A'});
      server.tick(const Duration(minutes: 3));
      await sync.sync(t, tables: {'clients'});
      final mark0 = (await sync.store.marks(t))['clients']!.since;
      server.tick(const Duration(minutes: 10));
      server.write('clients', 'C1', {'name': 'B'});
      server.failChanged = true;
      await expectLater(sync.sync(t, tables: {'clients'}), throwsA(isA<DeltaNetError>()));
      expect((await sync.store.marks(t))['clients']!.since, mark0);
      server.failChanged = false;
      server.tick(const Duration(minutes: 30));
      await sync.sync(t, tables: {'clients'});
      expect((await sync.heldOrNull(t, DeltaSpec.clients))!.single['name'], 'B');
    });

    test('the boundary is inclusive: a late commit stamped exactly at the watermark arrives', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      server.tick(const Duration(minutes: 3));
      await sync.sync(t, tables: {'sales'});
      final roundAt = server.now;
      // Its transaction started exactly `overlap` before that round's probe
      // and committed after it.
      server.tick(const Duration(seconds: 1));
      server.write('sales', 'EDGE', {'totalAmount': 5},
          at: roundAt - const Duration(minutes: 2).inMicroseconds);
      server.tick(const Duration(minutes: 10));
      await sync.sync(t, tables: {'sales'});
      expect((await sync.heldOrNull(t, DeltaSpec.sales))!.map((r) => r['id']), contains('EDGE'));
    });

    test('the watermark is the server clock, whatever the phone clock says', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await sync.sync(t, tables: {'sales'});
      expect((await sync.store.marks(t))['sales']!.since,
          server.now - const Duration(minutes: 2).inMicroseconds - 1);
    });

    test('keyset paging: a row edited while the pages are read is not skipped', () async {
      final racing = RacingServer();
      server = racing;
      sync = engine();
      server.write('clients', 'C0000', {'name': 'first'});
      server.tick(const Duration(minutes: 3));
      await sync.sync(t, tables: {'clients'});
      server.tick(const Duration(minutes: 10));
      for (var i = 1; i <= 2500; i++) {
        server.write('clients', 'C${i.toString().padLeft(4, '0')}', {'name': 'c$i'});
        if (i % 100 == 0) server.tick(const Duration(milliseconds: 1));
      }
      // Between page 1 and page 2, a row from page 1 is edited (it moves to
      // the end); with offset paging the row after the cut would be skipped.
      racing.onSecondPage = () {
        server.tick(const Duration(milliseconds: 5));
        server.write('clients', 'C0003', {'name': 'edited'});
      };
      await sync.sync(t, tables: {'clients'});
      final held = (await sync.heldOrNull(t, DeltaSpec.clients))!;
      expect(held, hasLength(2501));
      expect(held.firstWhere((r) => r['id'] == 'C0003')['name'], 'edited');
    });
  });

  group('a local copy that cannot be trusted reloads in full', () {
    test('rows missing from sync_rows: not offered, reloaded next round', () async {
      for (var i = 0; i < 20; i++) {
        server.write('sales', 'S$i', {'totalAmount': i});
      }
      server.tick(const Duration(minutes: 3));
      await sync.sync(t, tables: {'sales'});
      await db.customStatement("DELETE FROM sync_rows WHERE tbl = 'sales' AND id IN ('S1','S2')");
      expect(await sync.heldOrNull(t, DeltaSpec.sales), isNull,
          reason: 'a partial list is never shown as real');
      final f = server.fulls;
      final list = (await sync.listOrNull(t, DeltaSpec.sales))!;
      expect(server.fulls, f + 1);
      expect(list, hasLength(20));
    });

    test('offline cache rows deleted under it: the table reloads', () async {
      server.write('products', 'P1', {'name': 'A', 'stock': 1});
      server.write('products', 'P2', {'name': 'B', 'stock': 2});
      server.tick(const Duration(minutes: 3));
      await sync.syncOne(t, 'products');
      await db.customStatement("DELETE FROM products WHERE id = 'P2'");
      final f = server.fulls;
      await sync.syncOne(t, 'products');
      expect(server.fulls, f + 1);
      expect((await db.select(db.products).get()).map((p) => p.id), unorderedEquals(['P1', 'P2']));
    });

    test('the sync tables gone: the old full fetch is used, never an empty list', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await sync.sync(t, tables: {'sales'});
      await db.customStatement('DROP TABLE sync_rows');
      expect(await sync.listOrNull(t, DeltaSpec.sales), isNull,
          reason: 'null = the caller runs its old full fetch');
      expect(await sync.heldOrNull(t, DeltaSpec.sales), isNull);
      expect(await sync.syncOne(t, 'products'), isFalse);
    });

    test('never loaded: nothing to offer offline', () async {
      expect(await sync.heldOrNull(t, DeltaSpec.sales), isNull);
    });
  });
}
