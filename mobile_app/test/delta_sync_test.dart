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
import 'package:mobile_app/core/database/realtime_sync.dart';

const t = 'T1';
const t2 = 'T2';

class FakeServer implements DeltaRemote {
  /// Server clock, microseconds. Starts 28 Nov 2026 10:00 UTC.
  int now = DateTime.utc(2026, 11, 28, 10).microsecondsSinceEpoch;
  int? restoredAt;
  final Map<String, Map<String, Map<String, dynamic>>> tables = {};
  int requests = 0, rows = 0, fulls = 0, deltas = 0, probes = 0;

  void tick(Duration d) => now += d.inMicroseconds;

  Map<String, Map<String, dynamic>> _t(String table) => tables.putIfAbsent(table, () => {});

  /// Write a row as the database would: updated_at = the server clock, unless
  /// [at] gives an older transaction start (a late commit).
  void write(String table, String id, Map<String, dynamic> fields,
      {String tenant = t, int? at, bool delete = false}) {
    final old = _t(table)[id];
    final row = <String, dynamic>{
      ...?old,
      'id': id,
      'tenant_id': tenant,
      'created_at': old?['created_at'] ?? microsIso(at ?? now),
      ...fields,
      'updated_at': microsIso(at ?? now),
      if (delete) 'deleted_at': microsIso(at ?? now),
    };
    _t(table)[id] = row;
  }

  int _u(Map<String, dynamic> r) => serverMicros(r['updated_at'])!;

  Iterable<Map<String, dynamic>> _of(String table, String tenant) =>
      _t(table).values.where((r) => r['tenant_id'] == tenant);

  @override
  Future<Map<String, dynamic>> probe(String tenantId, Map<String, dynamic> since) async {
    requests++;
    probes++;
    final out = <String, dynamic>{};
    for (final s in DeltaSpec.all) {
      if (!since.containsKey(s.table)) continue;
      final from = serverMicros(since[s.table])!;
      final rs = _of(s.table, tenantId).toList();
      out[s.table] = {
        'c': min(1000, rs.where((r) => _u(r) > from).length),
        'm': rs.isEmpty ? null : microsIso(rs.map(_u).reduce(max)),
      };
    }
    if (since.containsKey('_signals')) {
      for (final s in signalTables) {
        final rs = _of(s, tenantId).toList();
        out[s] = {'m': rs.isEmpty ? null : microsIso(rs.map(_u).reduce(max)), 'n': rs.length};
      }
    }
    return {
      'now': microsIso(now),
      'restored_at': restoredAt == null ? null : microsIso(restoredAt!),
      't': out,
    };
  }

  List<Map<String, dynamic>> _page(List<Map<String, dynamic>> l, int from, int to) {
    final page = l.skip(from).take(to - from + 1).map((r) => Map<String, dynamic>.from(r)).toList();
    requests++;
    rows += page.length;
    return page;
  }

  @override
  Future<List<Map<String, dynamic>>> changed(
      DeltaSpec spec, String tenantId, String sinceIso, int from, int to) async {
    deltas++;
    final s = serverMicros(sinceIso)!;
    final l = _of(spec.table, tenantId).where((r) => _u(r) > s).toList()
      ..sort((a, b) {
        final c = _u(a).compareTo(_u(b));
        return c != 0 ? c : (a['id'] as String).compareTo(b['id'] as String);
      });
    return _page(l, from, to);
  }

  @override
  Future<List<Map<String, dynamic>>> full(
      DeltaSpec spec, String tenantId, int from, int to) async {
    fulls++;
    final l = _of(spec.table, tenantId).where((r) => r['deleted_at'] == null).toList();
    if (spec.sortCol != null) {
      l.sort((a, b) => serverMicros(b[spec.sortCol])!.compareTo(serverMicros(a[spec.sortCol])!));
    } else {
      l.sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
    }
    return _page(l, from, to);
  }
}

void main() {
  late AppDatabase db;
  late FakeServer server;
  late DeltaSync sync;

  DeltaSync engine({DateTime Function()? localNow}) =>
      DeltaSync(db, server, random: Random(1), localNow: localNow ?? () => DateTime(2026, 11, 28, 12));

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
      expect(mark.since, server.now - const Duration(minutes: 2).inMicroseconds);
    });

    test('a row re-read inside the overlap window is not fetched twice', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      server.tick(const Duration(seconds: 30));
      server.write('sales', 'S2', {'totalAmount': 2});
      await sync.sync(t, tables: {'sales'}); // fetches S2
      server.tick(const Duration(seconds: 30)); // S2 still inside the 2 min overlap
      final before = server.requests;
      await sync.sync(t, tables: {'sales'});
      expect(server.requests - before, 1, reason: 'probe matched what the phone holds');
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
        expect(mark.since, server.now - const Duration(minutes: 2).inMicroseconds);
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
      await sync.sync(t, tables: {'sales'}); // delta: 50 tombstones
      ids = await saleIds(); // next round sees the shortfall and reloads
      expect(server.fulls, greaterThan(fullsBefore));
      expect(ids.length, 500);
      expect(ids.first, 'S539');
      expect(ids.last, 'S040');
    });
  });

  group('never an older copy', () {
    test('merge rule', () {
      expect(shouldApply(heldUpd: null, heldDirty: false, heldLive: null, incomingUpd: 5, incomingLive: true), isTrue);
      expect(shouldApply(heldUpd: 10, heldDirty: false, heldLive: true, incomingUpd: 5, incomingLive: true), isFalse);
      expect(shouldApply(heldUpd: 10, heldDirty: false, heldLive: true, incomingUpd: 10, incomingLive: true), isFalse);
      expect(shouldApply(heldUpd: 10, heldDirty: true, heldLive: true, incomingUpd: 10, incomingLive: true), isFalse);
      expect(shouldApply(heldUpd: 10, heldDirty: true, heldLive: true, incomingUpd: 11, incomingLive: true), isTrue);
    });

    test('a stale response landing after a newer one changes nothing', () async {
      server.write('clients', 'C1', {'name': 'Ravi', 'outstanding_balance': 100});
      final stale = Map<String, dynamic>.from(server.tables['clients']!['C1']!);
      await sync.listOrNull(t, DeltaSpec.clients);
      server.tick(const Duration(minutes: 3));
      server.write('clients', 'C1', {'outstanding_balance': 0});
      await sync.sync(t, tables: {'clients'});
      expect(await sync.store.apply(t, DeltaSpec.clients, [stale]), 0);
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
      await sync.store.setActiveTenant(t);

      // RealtimeSync.start for another shop: forget its watermarks.
      expect(await sync.store.activeTenant(), t);
      await sync.store.forgetTenant(t2);
      await sync.store.setActiveTenant(t2);
      final fullsBefore = server.fulls;
      expect(await saleIds(t2), ['B1']);
      expect(server.fulls, fullsBefore + 1);

      // Back to the first shop after forgetting it: full again.
      await sync.store.forgetTenant(t);
      final f2 = server.fulls;
      expect(await saleIds(), ['A1']);
      expect(server.fulls, f2 + 1);
    });

    test('sign-out forgets every watermark', () async {
      server.write('sales', 'S1', {'totalAmount': 1});
      await saleIds();
      await sync.store.forgetAll();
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

    test('pull-to-refresh reloads in full', () async {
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
    test('every ~5 min with realtime up, every ~60 s with it down, jittered', () {
      final rng = Random(7);
      final up = [for (var i = 0; i < 200; i++) nextBackstopDelay(realtimeHealthy: true, random: rng)];
      final down = [for (var i = 0; i < 200; i++) nextBackstopDelay(realtimeHealthy: false, random: rng)];
      for (final d in up) {
        expect(d.inSeconds, inInclusiveRange(240, 360));
      }
      for (final d in down) {
        expect(d.inSeconds, inInclusiveRange(48, 72));
      }
      expect(up.toSet().length, greaterThan(150), reason: 'jitter spreads phones out');
    });

    test('only the screens whose data moved are refreshed', () {
      expect(screensToRefresh(RoundResult(changed: {}), dayRolled: false), isEmpty);
      expect(screensToRefresh(RoundResult(changed: {'clients'}), dayRolled: false),
          {'clients', 'telemetry'});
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

  test('idle phone, 10 minutes: requests and rows, before and after', () async {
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
    // and after pay it).
    for (final s in DeltaSpec.all) {
      await sync.syncOne(t, s.table);
    }

    Future<(int, int)> idle({required bool healthy}) async {
      final rng = Random(3);
      final r0 = server.requests, w0 = server.rows;
      var elapsed = Duration.zero;
      while (true) {
        final d = nextBackstopDelay(realtimeHealthy: healthy, random: rng);
        if (elapsed + d > const Duration(minutes: 10)) break;
        elapsed += d;
        server.tick(d);
        final r = await sync.sync(t, signals: true);
        expect(r.changed, isEmpty);
      }
      return (server.requests - r0, server.rows - w0);
    }

    final (upReq, upRows) = await idle(healthy: true);
    final (downReq, downRows) = await idle(healthy: false);

    // BEFORE, counted from the old code: every 60 s refreshAll re-ran each
    // provider the dashboard watches -- telemetry 10 queries (today, yesterday
    // and 7-day sales, expenses, purchases, day book, all clients, employees,
    // all products, routes), recent sales 1 (500 rows), products 1 page + the
    // tenant lookup, clients 1, the period summary 1 = 15 requests a minute.
    const beforeReq = 10 * 15;
    // Rows the same shop sends back: 500 sales + 300 products + 120 clients,
    // plus telemetry's all-clients and all-products reads and its 7-day sales.
    const beforeRows = 10 * (500 + 300 + 120 + 120 + 300 + 7 * 20);

    // ignore: avoid_print
    print('idle 10 min  before: $beforeReq requests, $beforeRows rows | '
        'after, realtime up: $upReq requests, $upRows rows | '
        'after, realtime down: $downReq requests, $downRows rows');
    expect(upRows, 0);
    expect(downRows, 0);
    expect(upReq * 10, lessThanOrEqualTo(beforeReq));
    expect(downReq * 10, lessThanOrEqualTo(beforeReq));
  });
}
