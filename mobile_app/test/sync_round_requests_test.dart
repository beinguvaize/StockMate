// What one automatic refresh round costs on the home screen, through the real
// providers: the list sync on a fake delta server (probe + changed rows), the
// home figures and the shop's settings on a fake PostgREST.
//
//   1.7.42 round = 6 telemetry + expenses list + recent sales + clients
//                  + shop sync settings                                 = 10
//   1.7.43 round, nothing changed            = 1 (the probe)
//          a sale made on another device     = probe + changed sales for the
//                                              list and for the offline cache
//                                              + the 6 home figures      = 9
//          the round after a change          = probe + one re-read of the
//                                              2 min overlap per table that
//                                              moved (changes nothing)
//          the settings re-read              = +1, at most every 45 min
//   ten_minutes, idle hour: 1.7.42 60 requests; 1.7.43 6 + 1 settings = 7
//   resume after 30 s away: 1.7.42 10 + the 18-table pull (~19)         = 29
//                           1.7.43 idle 1 (the same round)
//
// Also: a failed round (offline) changes no list and does not move the home
// line's "Updated ..."; pull-to-refresh offline shows the synced copy; in the
// (locked) live mode a realtime event starts the same delta round.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart'
    show unsyncedSaleCountProvider, refusedJobCountProvider;
import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/finance/presentation/providers/finance_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_delta_server.dart' as fd;
import 'support/fake_postgrest.dart';

const t1 = fd.t;

class LiveConnector implements RealtimeConnector {
  void Function(String)? onChange;
  int opens = 0;

  @override
  Object open(String tenantId, List<String> tables, void Function(String) onChange,
      void Function(bool) onStatus) {
    opens++;
    this.onChange = onChange;
    return Object();
  }

  @override
  void close(Object handle) {}
}

void main() {
  late FakePostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) => server.handle(r)),
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  Future<void> settle() async {
    for (var i = 0; i < 25; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  const ctx = TenantContext(
    userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: t1),
    tenant: Tenant(id: t1, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
  );

  ({ProviderContainer c, fd.FakeServer delta, AppDatabase db, RealtimeSync rt, void Function(Duration) advance})
      setUpShop({RealtimeConnector? connector, bool liveLocked = true}) {
    server = FakePostgrest({
      'sales': [],
      'expenses': [],
      'purchases': [],
      'day_book': [],
      'settings': [
        {'tenant_id': t1, 'key': 'sync_mode', 'value': 'ten_minutes'},
      ],
    });
    final delta = fd.FakeServer();
    final db = AppDatabase.connect(NativeDatabase.memory());
    var clock = DateTime(2026, 11, 30, 11);
    final container = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => ctx),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      unsyncedSaleCountProvider.overrideWith((ref) => Stream.value(0)),
      refusedJobCountProvider.overrideWith((ref) => Stream.value(0)),
      databaseProvider.overrideWithValue(db),
      deltaSyncProvider.overrideWith((ref) => DeltaSync(db, delta)),
      realtimeSyncProvider.overrideWith((ref) => RealtimeSync(ref,
          connector: connector ?? LiveConnector(), now: () => clock, liveLocked: liveLocked)),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
    });
    return (
      c: container,
      delta: delta,
      db: db,
      rt: container.read(realtimeSyncProvider),
      advance: (Duration d) {
        clock = clock.add(d);
        delta.tick(d);
      },
    );
  }

  test('rounds through the real providers: idle 1 request, a change 9, settings every 45 min', () async {
    final s = setUpShop();
    final c = s.c;
    for (var i = 0; i < 30; i++) {
      s.delta.write('sales', 'S$i', {'totalAmount': 10, 'date': '2026-11-30', 'items': []});
      s.delta.write('clients', 'C$i', {'name': 'Client $i', 'outstanding_balance': i});
    }
    s.advance(const Duration(minutes: 3));
    final subs = [
      c.listen(telemetryProvider, (_, _) {}),
      c.listen(recentSalesProvider, (_, _) {}),
      c.listen(clientsProvider, (_, _) {}),
      c.listen(expensesProvider, (_, _) {}),
      c.listen(shopSyncSettingsProvider, (_, _) {}),
    ];
    s.rt.start(t1);
    expect(await s.rt.syncNow(cache: true), isTrue); // first time: in full
    await settle();
    expect((await c.read(recentSalesProvider.future)), hasLength(30));

    // Idle round.
    s.advance(const Duration(minutes: 10));
    server.requests.clear();
    var d0 = s.delta.requests;
    s.rt.refreshAll();
    await settle();
    // ignore: avoid_print
    print('idle round: ${s.delta.requests - d0} delta + ${server.requests.length} other requests');
    expect(s.delta.requests - d0, 1, reason: 'the probe');
    expect(server.requests, isEmpty, reason: 'no list, figure or settings re-read');

    // Another device sells.
    s.advance(const Duration(minutes: 10));
    s.delta.write('sales', 'NEW', {'totalAmount': 99, 'date': '2026-11-30', 'items': []});
    s.advance(const Duration(seconds: 5));
    server.requests.clear();
    d0 = s.delta.requests;
    s.rt.refreshAll();
    await settle();
    // ignore: avoid_print
    print('round with a sale: ${s.delta.requests - d0} delta + ${server.requests.length} other\n  '
        '${server.requests.join('\n  ')}');
    expect(s.delta.requests - d0, 3, reason: 'probe + sales list + sales cache');
    expect(server.requests.where((q) => q.contains('GET sales?')), hasLength(3),
        reason: 'the home figures: today, week, yesterday');
    expect(server.requests.where((q) => q.contains('settings')), isEmpty);
    expect(server.requests.length, 6);
    expect((await c.read(recentSalesProvider.future)).first.id, 'NEW');

    // The next round re-reads the 2 min overlap once (that sale, for the list
    // and the cache): it changes nothing, so no screen and no figure re-reads.
    s.advance(const Duration(minutes: 10));
    server.requests.clear();
    d0 = s.delta.requests;
    s.rt.refreshAll();
    await settle();
    expect(s.delta.requests - d0, 3);
    expect(server.requests, isEmpty);

    // 45 minutes after the last settings read: that round also re-reads the
    // shop's sync settings.
    s.advance(const Duration(minutes: 40));
    server.requests.clear();
    d0 = s.delta.requests;
    s.rt.refreshAll();
    await settle();
    expect(s.delta.requests - d0, 1);
    expect(server.requests.where((q) => q.startsWith('GET settings?')), hasLength(1));

    // Offline: the round fails, the lists stay as they were, the home line's
    // "Updated" does not move.
    final shown = (await c.read(recentSalesProvider.future)).map((x) => x.id).toList();
    final updated = s.rt.lastRefresh.value;
    s.advance(const Duration(minutes: 10));
    s.delta.offline = true;
    expect(await s.rt.syncNow(), isFalse);
    await settle();
    expect(s.rt.lastRefresh.value, updated);
    expect((await c.read(recentSalesProvider.future)).map((x) => x.id), shown);

    // Pull-to-refresh offline: each list re-reads and shows the synced copy,
    // no error, nothing emptied.
    c.invalidate(recentSalesProvider);
    c.invalidate(clientsProvider);
    await settle();
    expect((await c.read(recentSalesProvider.future)).map((x) => x.id), shown);
    expect(await c.read(clientsProvider.future), hasLength(30));

    for (final sub in subs) {
      sub.close();
    }
    s.rt.stop();
  });

  test('live mode (when unlocked): a burst of realtime events is one delta round', () async {
    final conn = LiveConnector();
    final s = setUpShop(connector: conn, liveLocked: false);
    s.delta.write('sales', 'S1', {'totalAmount': 10, 'date': '2026-11-30', 'items': []});
    s.advance(const Duration(minutes: 3));
    final sub = s.c.listen(recentSalesProvider, (_, _) {});
    s.rt.start(t1);
    s.rt.applySyncMode(SyncMode.live);
    expect(conn.opens, 1);
    await s.rt.syncNow(cache: true);
    await settle();

    s.advance(const Duration(minutes: 3));
    s.delta.write('sales', 'S2', {'totalAmount': 20, 'date': '2026-11-30', 'items': []});
    final p0 = s.delta.probes;
    conn.onChange!('sales');
    conn.onChange!('sales');
    conn.onChange!('invoices');
    await Future<void>.delayed(RealtimeSync.liveDebounce + const Duration(milliseconds: 300));
    await settle();
    expect(s.delta.probes - p0, 1);
    expect((await s.c.read(recentSalesProvider.future)).first.id, 'S2');
    sub.close();
    s.rt.stop();
  });
}
