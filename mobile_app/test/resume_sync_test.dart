// Resume sync: coming back to the app used to run pullSync, 18 full table
// downloads. Now one probe covers the 18-table offline cache (and the
// screens' lists), and only what moved is fetched.

import 'dart:math';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/database/realtime_sync.dart';

import 'support/fake_delta_server.dart';

final mirrorKeys = {for (final m in mirrorSpecs) m.key};

/// One row for each of the 18 tables, with the fields their local tables
/// require.
void seedShop(FakeServer s, {int sales = 800, int products = 300, int clients = 120}) {
  for (var i = 0; i < sales; i++) {
    s.write('sales', 'S$i', {
      'totalAmount': i, 'subtotal': i, 'tax': 0, 'paidAmount': i,
      'paymentMethod': 'CASH', 'paymentStatus': 'PAID',
      'date': '2026-11-${(i % 28 + 1).toString().padLeft(2, '0')}', 'items': [],
    });
    s.tick(const Duration(seconds: 1));
  }
  for (var i = 0; i < products; i++) {
    s.write('products', 'P$i', {'name': 'Item $i', 'stock': 10});
  }
  for (var i = 0; i < clients; i++) {
    s.write('clients', 'C$i', {'name': 'Client $i'});
  }
  for (var i = 0; i < 60; i++) {
    s.write('expenses', 'E$i', {'amount': 10, 'category': 'Tea', 'date': '2026-11-20'});
  }
  for (var i = 0; i < 40; i++) {
    s.write('purchases', 'PU$i', {'quantity': 1, 'total_amount': 100, 'date': '2026-11-20'});
    s.write('suppliers', 'SU$i', {'name': 'Supplier $i'});
    s.write('invoices', 'I$i', {'invoice_date': '2026-11-20', 'grand_total': 100});
    s.write('client_payments', 'CP$i', {'amount': 50});
    s.write('product_batches', 'B$i', {'product_id': 'P$i', 'qty_remaining': 5});
    s.write('inventory_balances', 'IB$i', {'product_id': 'P$i', 'quantity': 10});
  }
  for (var i = 0; i < 30; i++) {
    s.write('day_book', 'D$i', {'date': '2026-11-${(i % 28 + 1).toString().padLeft(2, '0')}'});
  }
  for (var i = 0; i < 5; i++) {
    s.write('employees', 'EM$i', {'name': 'Staff $i'});
    s.write('vehicles', 'V$i', {'name': 'Van $i'});
    s.write('inventory_locations', 'L$i', {'name': 'Loc $i', 'type': 'WAREHOUSE'});
    s.write('users', 'U$i', {'name': 'User $i'});
    s.write('purchase_returns', 'PR$i', {'quantity': 1});
  }
  for (var i = 0; i < 20; i++) {
    s.write('route_stops', 'RS$i', {'route_id': 'R1'});
  }
  s.write('business_profile', 'BP1', {'name': 'Demo Kirana'});
}

void main() {
  late AppDatabase db;
  late FakeServer server;
  late DeltaSync sync;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    server = FakeServer();
    sync = DeltaSync(db, server, random: Random(1), localNow: () => DateTime(2026, 11, 28, 12));
  });
  tearDown(() => db.close());

  /// What RealtimeSync.syncOfflineCache asks for on resume.
  Future<RoundResult> resume() =>
      sync.sync(t, tables: mirrorKeys, loaded: true, signals: true);

  test('away less than 30 s: nothing; longer: sync; only inactive (no pause): nothing', () {
    expect(shouldSyncOnResume(const Duration(seconds: 5)), isFalse);
    expect(shouldSyncOnResume(const Duration(seconds: 29)), isFalse);
    expect(shouldSyncOnResume(const Duration(seconds: 30)), isTrue);
    expect(shouldSyncOnResume(const Duration(hours: 3)), isTrue);
    expect(shouldSyncOnResume(null), isFalse);
  });

  test('first resume loads every table in full; the next is one probe when nothing moved', () async {
    seedShop(server, sales: 50, products: 20, clients: 10);
    await resume();
    expect(await db.select(db.suppliers).get(), hasLength(40));
    expect(await db.select(db.routeStops).get(), hasLength(20));
    expect(await db.select(db.businessProfileLocal).get(), hasLength(1));
    server.tick(const Duration(minutes: 10));
    final r0 = server.requests;
    final r = await resume();
    expect(r.changed, isEmpty);
    expect(server.requests - r0, 1);
  });

  test('a hard delete arrives as a tombstone; a row deleted and written again survives', () async {
    seedShop(server, sales: 5, products: 5, clients: 5);
    await resume();
    server.tick(const Duration(minutes: 10));
    server.hardDelete('client_payments', 'CP1');
    server.hardDelete('route_stops', 'RS2');
    server.tick(const Duration(seconds: 1));
    server.write('route_stops', 'RS2', {'route_id': 'R1', 'status': 'DONE'}); // same id, again
    final r = await resume();
    expect(r.changed, containsAll(['m.client_payments', 'm.route_stops']));
    final cp = (await db.select(db.clientPayments).get()).map((x) => x.id);
    expect(cp, isNot(contains('CP1')));
    final rs2 = await (db.select(db.routeStops)..where((x) => x.id.equals('RS2'))).getSingle();
    expect(rs2.status, 'DONE');
  });

  test('soft deletes and a lot running out leave the cache', () async {
    seedShop(server, sales: 5, products: 5, clients: 5);
    await resume();
    server.tick(const Duration(minutes: 10));
    server.write('suppliers', 'SU3', {}, delete: true);
    server.write('product_batches', 'B4', {'qty_remaining': 0});
    await resume();
    expect((await db.select(db.suppliers).get()).map((x) => x.id), isNot(contains('SU3')));
    expect((await db.select(db.productBatches).get()).map((x) => x.id), isNot(contains('B4')));
  });

  test('a business profile deleted on the server leaves the phone', () async {
    seedShop(server, sales: 1, products: 1, clients: 1);
    await resume();
    server.tick(const Duration(minutes: 10));
    server.hardDelete('business_profile', 'BP1');
    await resume();
    expect(await db.select(db.businessProfileLocal).get(), isEmpty);
  });

  test('an older server copy never replaces the cached one', () async {
    seedShop(server, sales: 1, products: 1, clients: 1);
    await resume();
    final stale = Map<String, dynamic>.from(server.tables['suppliers']!['SU1']!);
    server.tick(const Duration(minutes: 10));
    server.write('suppliers', 'SU1', {'balance': 999});
    await resume();
    final spec = DeltaSpec.byKey('m.suppliers')!;
    expect(await sync.store.apply(t, spec, [stale]), 0);
    final su1 = await (db.select(db.suppliers)..where((x) => x.id.equals('SU1'))).getSingle();
    expect(su1.balance, 999);
  });

  test('old server: the tables its probe cannot answer are left to the old full pull, never skipped', () async {
    seedShop(server, sales: 5, products: 5, clients: 5);
    await resume(); // first round: full loads straight from the tables
    server.v1 = true;
    server.tick(const Duration(minutes: 10));
    server.write('suppliers', 'SU1', {'balance': 5});
    final marksBefore = (await sync.store.marks(t))['m.suppliers']!.since;
    final r = await resume();
    // Every table v1 does not know comes back unprobed for SyncService.pullTable.
    expect(r.unprobed, containsAll(['m.suppliers', 'm.clients', 'm.day_book', 'm.users']));
    expect(r.unprobed, isNot(contains('products')), reason: 'v1 knows products');
    // Its watermark did not move, so nothing is lost once a v2 probe answers.
    expect((await sync.store.marks(t))['m.suppliers']!.since, marksBefore);
    server.v1 = false;
    await resume();
    final su1 = await (db.select(db.suppliers)..where((x) => x.id.equals('SU1'))).getSingle();
    expect(su1.balance, 5);
  });

  test('shop switch and pull-to-refresh reload the cache in full', () async {
    seedShop(server, sales: 5, products: 5, clients: 5);
    await resume();
    var f = server.fulls;
    sync.requestFull(t);
    await resume();
    expect(server.fulls - f, greaterThanOrEqualTo(mirrorSpecs.length));
    f = server.fulls;
    await sync.store.forgetTenant(t);
    await resume();
    expect(server.fulls - f, greaterThanOrEqualTo(mirrorSpecs.length));
  });

  test('one resume, before and after: idle shop and 5 changed rows', () async {
    seedShop(server);
    // BEFORE: pullSync downloaded each of the 18 tables (products paged,
    // the capped ones their newest 500), and refreshAll re-ran the 5 watched
    // screens (15 requests, see delta_sync_test).
    final b0 = server.requests, w0 = server.rows;
    for (final m in mirrorSpecs) {
      if (m.limit != null) {
        await server.full(m, t, 0, m.limit! - 1);
      } else {
        await server.full(m, t, 0, 999);
      }
    }
    final beforeReq = server.requests - b0 + 15;
    final beforeRows = server.rows - w0 + 500 + 300 + 120 + 120 + 300 + 140;

    // The app as it runs: lists loaded, cache loaded. (Loaded once the seed
    // is older than the 2 min overlap; rows inside it are read once more
    // after a full load, by design.)
    server.tick(const Duration(minutes: 3));
    for (final s in DeltaSpec.lists) {
      await sync.syncOne(t, s.key);
    }
    await resume();

    server.tick(const Duration(minutes: 10));
    var r0 = server.requests, rw0 = server.rows;
    await resume();
    final idleReq = server.requests - r0, idleRows = server.rows - rw0;

    server.tick(const Duration(minutes: 10));
    server.write('sales', 'NEW1', {'totalAmount': 10, 'subtotal': 10, 'tax': 0, 'date': '2026-11-28', 'items': []});
    server.write('sales', 'S5', {'paidAmount': 0, 'paymentStatus': 'PENDING'});
    server.write('clients', 'C7', {'outstanding_balance': 300});
    server.write('day_book', 'D3', {'closing_balance': 1200});
    server.hardDelete('route_stops', 'RS4');
    r0 = server.requests;
    rw0 = server.rows;
    final r = await resume();
    final busyReq = server.requests - r0, busyRows = server.rows - rw0;

    // ignore: avoid_print
    print('one resume  before: $beforeReq requests, $beforeRows rows | '
        'after, idle: $idleReq requests, $idleRows rows | '
        'after, 5 changed rows: $busyReq requests, $busyRows rows (changed ${r.changed})');
    expect(idleReq, 1);
    expect(idleRows, 0);
    // probe + sales list + sales cache + clients list + clients cache + day book
    expect(busyReq, lessThanOrEqualTo(6));
    expect(busyRows, lessThanOrEqualTo(10));
    final cacheSales = await (db.select(db.sales)..where((x) => x.id.equals('S5'))).getSingle();
    expect(cacheSales.paymentStatus, 'PENDING');
    expect((await db.select(db.routeStops).get()).map((x) => x.id), isNot(contains('RS4')));
  });
}
