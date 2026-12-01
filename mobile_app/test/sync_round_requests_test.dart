// What one automatic refresh round costs on the home screen, through the real
// providers on a fake server, and so the requests per idle foreground hour
// for each sync_mode:
//
//   round = 6 telemetry + expenses list + recent sales + clients
//           + shop sync settings (new in 1.7.42)                      = 10
//   ten_minutes  6 rounds x 10 = 60 requests/h (50 to 70 with jitter), no socket
//   hour         1 round  x 10 = 10 requests/h, no socket
//   manual       0 requests/h, no socket
//   1.7.41       6 rounds x 9 = 54 requests/h PLUS a realtime websocket held
//                open (heartbeat every 30 s = 120 frames/h, 6 table
//                subscriptions, and every other device's change pushed in,
//                each push re-reading a list), and ~60 rounds/h (540 requests/h)
//                whenever that socket was down.

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/offline_sales_ui.dart'
    show unsyncedSaleCountProvider, refusedJobCountProvider;
import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_postgrest.dart';
import 'sync_mode_pacing_test.dart' show FakeConnector;

const t1 = 'T1';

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

  test('one refresh round on the home screen: 10 requests, nothing twice', () async {
    server = FakePostgrest({
      'sales': [
        {'id': 's1', 'tenant_id': t1, 'date': '2026-11-29', 'totalAmount': 10, 'items': []},
      ],
      'clients': [],
      'expenses': [],
      'purchases': [],
      'day_book': [],
      'settings': [
        {'tenant_id': t1, 'key': 'sync_mode', 'value': 'ten_minutes'},
      ],
    });
    final db = AppDatabase.connect(NativeDatabase.memory());
    const ctx = TenantContext(
      userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: t1),
      tenant: Tenant(id: t1, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
    );
    final conn = FakeConnector();
    final container = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => ctx),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      unsyncedSaleCountProvider.overrideWith((ref) => Stream.value(0)),
      refusedJobCountProvider.overrideWith((ref) => Stream.value(0)),
      databaseProvider.overrideWithValue(db),
      realtimeConnectorProvider.overrideWithValue(conn),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    final subs = [
      container.listen(telemetryProvider, (_, _) {}),
      container.listen(recentSalesProvider, (_, _) {}),
      container.listen(clientsProvider, (_, _) {}),
    ];
    final rt = container.read(realtimeSyncProvider);
    rt.start(t1);
    await settle();
    expect(conn.opens, 0, reason: 'live locked: no realtime connection');

    server.requests.clear();
    rt.refreshAll();
    await settle();
    // ignore: avoid_print
    print('one round: ${server.requests.length} requests\n  ${server.requests.join('\n  ')}');
    expect(server.duplicates, isEmpty);
    expect(server.requests.where((q) => q.startsWith('GET settings?')), hasLength(1));
    expect(server.requests.length, 10);
    expect(container.read(currentShopSyncSettingsProvider).syncMode, SyncMode.tenMinutes);

    for (final s in subs) {
      s.close();
    }
    rt.stop();
  });
}
