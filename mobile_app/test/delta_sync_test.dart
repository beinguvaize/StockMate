// Delta sync (lib/core/database/delta_sync.dart): the phone fetches only what
// changed, and never shows stale or wrong rows for it.
//
// A fake server holds rows with a server clock the test moves by hand, and
// answers the probe, the changed-rows query and the full query exactly as
// phone_sync_probe and PostgREST do. Every request and row is counted.

import 'dart:math';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/backstop_pacer.dart';
import 'package:mobile_app/core/database/realtime_sync.dart';

import 'support/fake_delta_server.dart';


void main() {
  late AppDatabase db;
  late FakeServer server;
  late DeltaSync sync;

  DeltaSync engine({DateTime Function()? localNow}) =>
      DeltaSync(db, server,
          freshFor: Duration.zero,
          random: Random(1),
          localNow: localNow ?? () => DateTime(2026, 11, 28, 12));

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    server = FakeServer();
    sync = engine();
  });
  tearDown(() => db.close());

  Future<List<String>> saleIds([String tenant = t]) async =>
      [for (final r in (await sync.listOrNull(tenant, DeltaSpec.sales))!) r['id'] as String];

  group('watermark', () {
    test('first round loads in full; an idle round is one probe and no rows', () async {
      server.write('sales', 'S1', {'totalAmount': 100});
      server.tick(const Duration(seconds: 1));
      server.write('sales', 'S2', {'totalAmount': 50});

      expect(await saleIds(), ['S2', 'S1']);
      expect(server.fulls, 1);

      // The next round re-reads the rows written in the 2 min before the
      // load once (the overlap), changing nothing.
      server.tick(const Duration(minutes: 5));
      expect((await sync.sync(t, tables: {'sales'})).changed, isEmpty);

      server.tick(const Duration(minutes: 5));
      final before = server.requests;
      final rowsBefore = server.rows;
      final r = await sync.sync(t, tables: {'sales'});
      expect(r.changed, isEmpty);
      expect(server.requests - before, 1, reason: 'the probe only');
      expect(server.rows - rowsBefore, 0);
    });

    test('a change fetches only the changed row, and the watermark is the server clock minus the overlap', () async {
      for (var i = 0; i < 20; i++) {
        server.write('sales', 'S$i', {'totalAmount': i});
        server.tick(const Duration(seconds: 1));
      }
      // Loaded once the burst is older than the overlap: right after a full
      // load the rows inside the overlap window are read once more, by design.
      server.tick(const Duration(minutes: 3));
      await saleIds();
      server.tick(const Duration(minutes: 10));
      server.write('sales', 'S3', {'totalAmount': 999, 'paidAmount': 999});
      final rowsBefore = server.rows;

      final r = await sync.sync(t, tables: {'sales'});
      expect(r.changed, {'sales'});
      expect(server.rows - rowsBefore, 1, reason: 'S3 alone came over');
      final s3 = (await sync.listOrNull(t, DeltaSpec.sales))!.firstWhere((x) => x['id'] == 'S3');
      expect(s3['totalAmount'], 999);

      final mark = (await sync.store.marks(t))['sales']!;
      expect(mark.since, server.now - const Duration(minutes: 2).inMicroseconds - 1);
    });

    test('a row re-read inside the overlap window changes nothing and refreshes no screen', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      server.tick(const Duration(seconds: 30));
      server.write('sales', 'S2', {'totalAmount': 2});
      await sync.sync(t, tables: {'sales'}); // fetches S2
      server.tick(const Duration(seconds: 30)); // S2 still inside the 2 min overlap
      final before = server.rows;
      final r = await sync.sync(t, tables: {'sales'});
      expect(server.rows - before, lessThanOrEqualTo(2), reason: 'only the overlap is re-read');
      expect(r.changed, isEmpty, reason: 'the same versions again are a no-op');
      // Once the overlap has passed, an idle round is the probe alone.
      server.tick(const Duration(minutes: 3));
      await sync.sync(t, tables: {'sales'});
      final idle = server.requests;
      server.tick(const Duration(minutes: 10));
      await sync.sync(t, tables: {'sales'});
      expect(server.requests - idle, 1);
    });
  });

  group('overlap and clock', () {
    test('a transaction that started before the watermark but committed after it still arrives', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      server.tick(const Duration(minutes: 5));
      await sync.sync(t, tables: {'sales'}); // watermark = now - 2 min
      final txStart = server.now - const Duration(seconds: 90).inMicroseconds;
      server.tick(const Duration(seconds: 5));
      // process_sale began 90 s ago (updated_at = its start) and commits now.
      server.write('sales', 'LATE', {'totalAmount': 7}, at: txStart);

      final r = await sync.sync(t, tables: {'sales'});
      expect(r.changed, {'sales'});
      expect(await saleIds(), contains('LATE'));
    });

    test('a phone clock years off changes no watermark', () async {
      for (final skew in [const Duration(days: 900), -const Duration(days: 900)]) {
        await db.close();
        db = AppDatabase.connect(NativeDatabase.memory());
        server = FakeServer();
        sync = engine(localNow: () => DateTime.now().add(skew));
        server.write('sales', 'S1', {'totalAmount': 1});
        await saleIds();
        server.tick(const Duration(minutes: 3));
        server.write('sales', 'S2', {'totalAmount': 2});
        await sync.sync(t, tables: {'sales'});
        expect(await saleIds(), ['S2', 'S1']);
        final mark = (await sync.store.marks(t))['sales']!;
        expect(mark.since, server.now - const Duration(minutes: 2).inMicroseconds - 1);
      }
    });
  });

  group('deletions', () {
    test('a soft-deleted sale leaves the list', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      server.write('sales', 'S2', {'totalAmount': 2});
      await saleIds();
      server.tick(const Duration(minutes: 3));
      server.write('sales', 'S1', {}, delete: true);
      final r = await sync.sync(t, tables: {'sales'});
      expect(r.changed, {'sales'});
      expect(await saleIds(), ['S2']);
    });

    test('a deleted product leaves the local products table', () async {
      server.write('products', 'P1', {'name': 'Rice', 'stock': 5});
      server.write('products', 'P2', {'name': 'Dal', 'stock': 3});
      await sync.syncOne(t, 'products');
      expect((await db.select(db.products).get()).map((p) => p.id), unorderedEquals(['P1', 'P2']));
      server.tick(const Duration(minutes: 3));
      server.write('products', 'P2', {}, delete: true);
      server.write('products', 'P1', {'stock': 4});
      await sync.syncOne(t, 'products');
      final held = await db.select(db.products).get();
      expect(held.map((p) => p.id), ['P1']);
      expect(held.single.stock, 4);
    });

    test('deletions that eat into the 500-row cap reload the list so it is not short', () async {
      for (var i = 0; i < 600; i++) {
        server.write('sales', 'S${i.toString().padLeft(3, '0')}', {'totalAmount': i});
        server.tick(const Duration(seconds: 1));
      }
      expect((await saleIds()).length, 500);
      server.tick(const Duration(minutes: 3));
      // 10 deletions: the 50-row margin past the cap covers them, no reload.
      for (var i = 590; i < 600; i++) {
        server.write('sales', 'S$i', {}, delete: true);
      }
      var fullsBefore = server.fulls;
      var ids = await saleIds();
      expect(server.fulls, fullsBefore);
      expect(ids.length, 500);
      expect(ids.first, 'S589');
      expect(ids.last, 'S090');

      // 50 more: the held list is now short of 500, so it reloads.
      server.tick(const Duration(minutes: 3));
      for (var i = 540; i < 590; i++) {
        server.write('sales', 'S$i', {}, delete: true);
      }
      fullsBefore = server.fulls;
      await sync.sync(t, tables: {'sales'}); // 50 deletions, then the reload, one round
      ids = (await sync.heldOrNull(t, DeltaSpec.sales))!.map((r) => r['id'] as String).toList();
      expect(server.fulls, greaterThan(fullsBefore));
      expect(ids.length, 500);
      expect(ids.first, 'S539');
      expect(ids.last, 'S040');
    });
  });

  group('never an older copy', () {
    test('merge rule', () {
      bool ap(int? held, Dirt d, int inc, {bool heldLive = true, bool live = true}) =>
          shouldApply(heldUpd: held, dirt: d, heldLive: heldLive, incomingUpd: inc, incomingLive: live);
      expect(ap(null, Dirt.clean, 5), isTrue);
      expect(ap(10, Dirt.clean, 10), isFalse, reason: 'same version: no-op');
      expect(ap(10, Dirt.clean, 11), isTrue);
      expect(ap(10, Dirt.clean, 9), isTrue, reason: 'the current version, stamp moved backwards');
      expect(ap(10, Dirt.clean, 10, live: false), isTrue);
      expect(ap(10, Dirt.active, 10), isFalse, reason: 'a recent local write outranks the same version');
      expect(ap(10, Dirt.active, 9), isFalse);
      expect(ap(10, Dirt.active, 11), isTrue);
      expect(ap(10, Dirt.stale, 10), isTrue, reason: 'an old local write gives way');
    });

    test('two writes to one row whose updated_at runs backwards: the phone ends on the current one', () async {
      server.write('clients', 'C1', {'name': 'A', 'outstanding_balance': 100});
      server.tick(const Duration(minutes: 3));
      await sync.listOrNull(t, DeltaSpec.clients);
      server.tick(const Duration(seconds: 20));
      // T1 (started now) sets 50 and commits; the phone syncs it.
      server.write('clients', 'C1', {'outstanding_balance': 50});
      final t1 = server.now;
      server.tick(const Duration(seconds: 10));
      await sync.sync(t, tables: {'clients'});
      // T2 started 5 s before T1, waited on T1's row lock, commits 0 after:
      // its updated_at (its start) is OLDER than T1's.
      server.write('clients', 'C1', {'outstanding_balance': 0},
          at: t1 - const Duration(seconds: 5).inMicroseconds);
      server.tick(const Duration(seconds: 10));
      await sync.sync(t, tables: {'clients'});
      final c1 = (await sync.listOrNull(t, DeltaSpec.clients))!.single;
      expect(c1['outstanding_balance'], 0);
    });

    test('a local stock write survives the pre-sale server copy, then gives way to the newer one', () async {
      server.write('products', 'P1', {'name': 'Rice', 'stock': 10});
      await sync.syncOne(t, 'products');
      // The phone sold 2 and wrote stock 8 locally (decrementLocalStock).
      await (db.update(db.products)..where((p) => p.id.equals('P1')))
          .write(const ProductsCompanion(stock: Value(8)));
      await sync.store.markDirty(t, 'products', 'P1');

      // A full reload (pull-to-refresh) brings the server copy from before the sale.
      sync.requestFull(t, ['products']);
      await sync.syncOne(t, 'products');
      expect((await db.select(db.products).getSingle()).stock, 8);

      // The sale lands; the server's newer copy wins.
      server.tick(const Duration(seconds: 10));
      server.write('products', 'P1', {'stock': 8});
      server.tick(const Duration(minutes: 3));
      await sync.syncOne(t, 'products');
      expect((await db.select(db.products).getSingle()).stock, 8);
      server.tick(const Duration(minutes: 3));
      server.write('products', 'P1', {'stock': 20});
      await sync.syncOne(t, 'products');
      expect((await db.select(db.products).getSingle()).stock, 20);
    });
  });

  group('full reloads', () {
    test('shop switch: the other shop loads in full and nothing leaks across', () async {
      server.write('sales', 'A1', {'totalAmount': 1});
      server.write('sales', 'B1', {'totalAmount': 2}, tenant: t2);
      expect(await saleIds(), ['A1']);
      expect(await sync.store.activeTenant(), t);

      // The phone now syncs another shop: it loads in full, shows only its
      // own rows, and the first shop's copy is no longer trusted.
      final fullsBefore = server.fulls;
      expect(await saleIds(t2), ['B1']);
      expect(server.fulls, fullsBefore + 1);
      expect(await sync.store.activeTenant(), t2);
      expect(await sync.heldOrNull(t2, DeltaSpec.sales), isNotNull);

      // Back to the first shop: full again (its watermarks were forgotten on
      // the way back), never the other shop's rows.
      final f2 = server.fulls;
      expect(await saleIds(), ['A1']);
      expect(server.fulls, f2 + 1);
      final held = (await sync.heldOrNull(t, DeltaSpec.sales))!;
      expect(held.map((r) => r['tenant_id']).toSet(), {t});
    });

    test('sign-out forgets every watermark', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      await sync.store.forgetAll();
      // Forgotten: the held rows are not offered as a real list any more.
      expect(await sync.heldOrNull(t, DeltaSpec.sales), isNull);
      final f = server.fulls;
      await saleIds();
      expect(server.fulls, f + 1);
    });

    test('a changed column list (app update) reloads in full', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      final m = (await sync.store.marks(t))['sales']!;
      m.cols = 'id,old_list';
      await sync.store.putMark(t, 'sales', m);
      final f = server.fulls;
      await saleIds();
      expect(server.fulls, f + 1);
    });

    test('requestFull reloads in full', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      sync.requestFull(t, ['sales']);
      final f = server.fulls;
      await saleIds();
      expect(server.fulls, f + 1);
    });

    test('a restore of the shop reloads every table, hard-deleted rows included', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      server.write('sales', 'S2', {'totalAmount': 2});
      await sync.sync(t, tables: {'sales'}, signals: true);
      server.tick(const Duration(minutes: 5));
      // restore_apply: real deletes, rows back with the file's old updated_at.
      final oldAt = server.now - const Duration(days: 3).inMicroseconds;
      server.tables['sales']!.clear();
      server.write('sales', 'OLD', {'totalAmount': 9}, at: oldAt);
      server.restoredAt = server.now;

      var told = 0;
      sync.onRestored = () => told++;
      final r = await sync.sync(t, signals: true);
      expect(r.restored, isTrue);
      expect(told, 1);
      expect(screensToRefresh(r, dayRolled: false), containsAll(['sales', 'telemetry']));
      expect(await saleIds(), ['OLD']);
    });

    test('the daily reconcile runs after a day, off-peak, and is forced after 36 h', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      var hour = 14;
      sync = engine(localNow: () => DateTime(2026, 11, 29, hour));
      await saleIds();
      var f = server.fulls;

      server.tick(const Duration(hours: 27)); // past 24 h + any jitter, but peak hours
      await saleIds();
      expect(server.fulls, f, reason: 'not during trading hours');

      hour = 23;
      await saleIds();
      expect(server.fulls, f + 1, reason: 'off-peak');

      hour = 14;
      f = server.fulls;
      server.tick(const Duration(hours: 37));
      await saleIds();
      expect(server.fulls, f + 1, reason: 'forced after 36 h');
    });
  });

  group('backstop policy', () {
    test('only the screens whose data moved are refreshed', () {
      expect(screensToRefresh(RoundResult(changed: {}), dayRolled: false), isEmpty);
      // The home figures do not read clients (the dashboard sums them from
      // the clients list itself).
      expect(screensToRefresh(RoundResult(changed: {'clients'}), dayRolled: false),
          {'clients'});
      expect(screensToRefresh(RoundResult(changed: {'m.purchases'}), dayRolled: false),
          {'telemetry'});
      expect(screensToRefresh(RoundResult(changed: {'sales', 'm.sales'}), dayRolled: false),
          {'sales', 'telemetry'});
      expect(screensToRefresh(RoundResult(changed: {}, signalsChanged: true), dayRolled: false),
          {'telemetry'});
      expect(screensToRefresh(RoundResult(changed: {}), dayRolled: true), {'telemetry', 'sales'});
    });

    test('a purchase or a day-book write moves the dashboard signal', () async {
      await sync.sync(t, signals: true);
      server.tick(const Duration(minutes: 5));
      expect((await sync.sync(t, signals: true)).signalsChanged, isFalse);
      server.write('day_book', 'D1', {'closing_balance': 500});
      expect((await sync.sync(t, signals: true)).signalsChanged, isTrue);
      server.tables['day_book']!.clear(); // a hard delete moves the count
      expect((await sync.sync(t, signals: true)).signalsChanged, isTrue);
    });

    test('requests made while a round waits share it', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      final before = server.probes;
      await Future.wait([
        sync.sync(t, tables: {'sales'}),
        sync.sync(t, tables: {'sales'}),
        sync.sync(t, tables: {'clients'}),
        sync.sync(t, tables: {'sales'}),
      ]);
      expect(server.probes - before, lessThanOrEqualTo(2));
    });
  });

  test('idle hour in ten_minutes mode: requests and rows, before and after', () async {
    // A shop with 800 sales, 300 products, 120 clients, 60 expenses.
    for (var i = 0; i < 800; i++) {
      server.write('sales', 'S$i', {'totalAmount': i, 'items': [{'id': 'P${i % 300}', 'quantity': 1}]});
      server.tick(const Duration(seconds: 1));
    }
    for (var i = 0; i < 300; i++) {
      server.write('products', 'P$i', {'name': 'Item $i', 'stock': 10});
    }
    for (var i = 0; i < 120; i++) {
      server.write('clients', 'C$i', {'name': 'Client $i'});
    }
    for (var i = 0; i < 60; i++) {
      server.write('expenses', 'E$i', {'amount': 10});
    }
    // Opening the dashboard loads every list once (not counted: both before
    // and after pay it), after the seeding is older than the 2 min overlap.
    server.tick(const Duration(minutes: 3));
    for (final s in DeltaSpec.lists) {
      await sync.syncOne(t, s.key);
    }

    final rng = Random(3);
    final r0 = server.requests, w0 = server.rows;
    var elapsed = Duration.zero, rounds = 0;
    while (true) {
      final d = nextRoundDelay(PacingPlan.tenMinutes, realtimeHealthy: false, random: rng)!;
      if (elapsed + d > const Duration(hours: 1)) break;
      elapsed += d;
      server.tick(d);
      final r = await sync.sync(t, loaded: true, signals: true);
      expect(r.changed, isEmpty);
      rounds++;
    }
    final req = server.requests - r0, rows = server.rows - w0;

    // BEFORE (1.7.42, sync_round_requests_test on main): a round re-read the
    // home screen in full -- 6 telemetry reads + recent sales (500 rows) +
    // clients + expenses + the shop's sync settings = 10 requests.
    final beforeReq = rounds * 10;

    // ignore: avoid_print
    print('idle hour, $rounds rounds  before: $beforeReq requests | '
        'after: $req requests, $rows rows');
    expect(req, rounds, reason: 'one probe per idle round');
    expect(rows, 0);
  });
}
