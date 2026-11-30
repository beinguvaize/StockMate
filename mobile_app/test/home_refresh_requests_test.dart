// Request count for one open and one pull-to-refresh of the phone home
// screen, through the real providers on a fake server: the period total is
// asked for once, the recent sales once, and nothing twice in one refresh,
// even though connectivity and the outbox counters answer a moment after the
// reads have started (which, in 1.7.40, re-sent them).

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/offline_sales_ui.dart'
    show unsyncedSaleCountProvider, refusedJobCountProvider;
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show connectivityProvider;
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/dashboard_logic.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_postgrest.dart';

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

  test('open, then pull-to-refresh: each read once per refresh', () async {
    server = FakePostgrest({
      'sales': [
        {'id': 's1', 'tenant_id': t1, 'date': '2026-11-29', 'totalAmount': 10, 'items': []},
      ],
      'clients': [
        {'id': 'c1', 'tenant_id': t1, 'name': 'Asha', 'outstanding_balance': 5},
      ],
      'expenses': [],
      'purchases': [],
      'day_book': [],
    }, latency: const Duration(milliseconds: 30));
    server.rpcs['sales_period_summary'] = {'total': 10, 'bills': 1};

    final conn = StreamController<ConnectivityResult>();
    final unsynced = StreamController<int>();
    final refused = StreamController<int>();
    final db = AppDatabase.connect(NativeDatabase.memory());
    final ctx = const TenantContext(
      userProfile: UserProfile(
          id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: t1),
      tenant: Tenant(id: t1, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
    );
    final container = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => ctx),
      connectivityProvider.overrideWith((ref) => conn.stream),
      unsyncedSaleCountProvider.overrideWith((ref) => unsynced.stream),
      refusedJobCountProvider.overrideWith((ref) => refused.stream),
      databaseProvider.overrideWithValue(db),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    final r = periodRange(DateTime.now(), DashPeriod.today);
    final summary = salesPeriodSummaryProvider((from: r.from, to: r.to));
    final history = salesHistoryProvider((from: r.from, to: r.to, limit: salesPageSize));

    // What the home screen (and the Sales tab, built beside it) watch.
    final subs = [
      container.listen(telemetryProvider, (_, _) {}),
      container.listen(recentSalesProvider, (_, _) {}),
      container.listen(clientsProvider, (_, _) {}),
      container.listen(summary, (_, _) {}),
      container.listen(history, (_, _) {}),
    ];

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    int count(bool Function(String) f) => server.requests.where(f).length;
    bool isSummary(String q) => q.contains('rpc/sales_period_summary');
    bool isRecent(String q) =>
        q.startsWith('GET sales?') && q.contains('limit=500') && q.contains('select=*');
    bool isHistory(String q) =>
        q.startsWith('GET sales?') && q.contains('limit=$salesPageSize');
    bool isClients(String q) => q.startsWith('GET clients?');

    // Open. The streams answer while the first reads are on the wire.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    conn.add(ConnectivityResult.wifi);
    unsynced.add(0);
    refused.add(0);
    await settle();

    final open = List.of(server.requests);
    // ignore: avoid_print
    print('open: ${open.length} requests\n  ${open.join('\n  ')}');
    expect(count(isSummary), 1);
    expect(count(isRecent), 1);
    expect(count(isHistory), 1);
    expect(count(isClients), 1);
    expect(server.duplicates, isEmpty);
    expect(open.length, 6 + 4, reason: '6 telemetry + recent, summary, history, clients');

    // Pull-to-refresh (DashboardHome._refresh): everything once more.
    server.requests.clear();
    container.invalidate(telemetryProvider);
    container.invalidate(recentSalesProvider);
    container.invalidate(clientsProvider);
    await settle();
    // ignore: avoid_print
    print('refresh: ${server.requests.length} requests');
    expect(count(isSummary), 1);
    expect(count(isRecent), 1);
    expect(count(isHistory), 1);
    expect(count(isClients), 1);
    expect(server.duplicates, isEmpty);
    expect(server.requests.length, 10);

    // A queued sale still re-reads the recent list, as before.
    server.requests.clear();
    unsynced.add(1);
    await settle();
    expect(count(isRecent), 1);

    // Going offline still re-runs the figures (from the phone's own copy).
    server.requests.clear();
    conn.add(ConnectivityResult.none);
    await settle();
    expect(container.read(telemetryProvider).valueOrNull?.fromCache, isTrue);

    for (final s in subs) {
      s.close();
    }
  });
}
