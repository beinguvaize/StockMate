// "Sales today" on the Dashboard and the Sales screen when the server's total
// is not available: the same bills the server would count, on the shop's
// (India) day, plus the bills still waiting on this phone.
//
// Real providers, real local database; the server answers 500 to everything.
// The figures must not depend on the phone's own time zone: run this file with
// TZ=Asia/Kolkata, America/New_York, Asia/Dubai and Pacific/Auckland.

import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' hide Tenant;
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/mirror_tables.dart' show saleFromServer;
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_delta_server.dart' as fd;

const tenant = 'T1';

String istDay(int back) {
  final i = DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30));
  return DateTime.utc(i.year, i.month, i.day - back).toIso8601String().substring(0, 10);
}

Map<String, dynamic> bill(String id, num total, {int back = 0, String pay = 'PAID', Map<String, dynamic>? more}) => {
      'id': id, 'tenant_id': tenant, 'date': istDay(back), 'totalAmount': total,
      'paidAmount': total, 'paymentStatus': pay, 'paymentMethod': 'CASH', 'items': [],
      'created_at': '${istDay(back)}T06:00:00Z', ...?more,
    };

void main() {
  late AppDatabase db;
  late ProviderContainer c;
  late fd.FakeServer delta;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async => http.Response('{"message":"down"}', 500,
          request: r, headers: {'content-type': 'application/json'})),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  void open(ConnectivityResult net) {
    db = AppDatabase.connect(NativeDatabase.memory());
    delta = fd.FakeServer();
    c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
            tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      connectivityProvider.overrideWith((ref) => Stream.value(net)),
      databaseProvider.overrideWithValue(db),
      deltaSyncProvider.overrideWith((ref) => DeltaSync(db, delta, freshFor: Duration.zero)),
    ]);
    addTearDown(() async {
      c.dispose();
      await db.close();
    });
  }

  Future<void> save(Map<String, dynamic> b) => db.into(db.sales).insert(saleFromServer(b));
  Future<void> queue(String rpc, Map<String, dynamic> payload, {String status = 'PENDING'}) =>
      db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
          targetTable: 'rpc', action: 'rpc', payload: jsonEncode(payload),
          rpcName: Value(rpc), status: Value(status)));
  Map<String, dynamic> job(String id, num total, {int back = 0}) => {
        'p_id': id, 'p_tenant_id': tenant, 'p_total_amount': total, 'p_paid_amount': total,
        'p_payment_status': 'PAID', 'p_payment_method': 'CASH', 'p_date': istDay(back), 'p_items': [],
      };

  Future<DashboardMetrics> dashboard() async {
    c.listen(telemetryProvider, (_, _) {});
    await c.read(connectivityProvider.future);
    await Future<void>.delayed(Duration.zero);
    return c.read(telemetryProvider.future);
  }

  Future<List<String>> list() async {
    final today = salesHistoryProvider((from: istDay(0), to: istDay(0), limit: salesPageSize));
    c.listen(today, (_, _) {});
    return [for (final s in await c.read(today.future)) s.id];
  }

  for (final net in [ConnectivityResult.none, ConnectivityResult.wifi]) {
    test('$net, server not answering: only bills that count, waiting ones too', () async {
      open(net);
      await save(bill('ok', 100));
      await save(bill('void', 1000, pay: 'VOIDED'));
      await save(bill('cancel', 1000, pay: 'CANCELLED'));
      await save(bill('refund', 1000, pay: 'REFUNDED'));
      await save(bill('yday', 5000, back: 1));
      await queue('process_sale', job('wait', 40));
      await queue('process_sale', job('refused', 7000), status: 'FAILED');
      await queue('process_sale', job('waitYday', 9000, back: 1));
      final m = await dashboard();
      expect((m.todaySales, m.todayBillCount, m.fromCache), (140.0, 2, true));
      expect(m.weeklySales.map((d) => d.amount), [0, 0, 0, 0, 0, 14000, 140]);
      expect(m.hourlySales.fold<double>(0, (a, b) => a + b), 140);
      expect(await list(), unorderedEquals(['ok', 'void', 'cancel', 'refund', 'wait', 'refused']));
    });
  }

  test('a waiting bill whose void waits behind it does not count', () async {
    open(ConnectivityResult.none);
    await queue('process_sale', job('upi', 300));
    await queue('void_sale', {'p_id': 'upi', 'p_tenant_id': tenant});
    expect((await dashboard()).todaySales, 0);
  });

  test('voided_at or status alone is enough, from the synced copy', () async {
    open(ConnectivityResult.none);
    for (final b in [
      bill('ok', 100),
      bill('v1', 1000, more: {'voided_at': '${istDay(0)}T07:00:00Z'}),
      bill('v2', 1000, more: {'status': 'CANCELLED'}),
    ]) {
      await save(b);
      delta.write('sales', b['id'] as String, b);
    }
    await c.read(recentSalesProvider.future);
    delta.offline = true;
    expect((await dashboard()).todaySales, 100);
  });

  test('a day saved while the phone was on India time is still that day', () async {
    open(ConnectivityResult.none);
    final midnight = DateTime.parse('${istDay(0)}T00:00:00+05:30').toLocal();
    final dayBefore = DateTime.parse('${istDay(1)}T00:00:00+05:30').toLocal();
    await save(bill('today', 100));
    await save(bill('yday', 900));
    await (db.update(db.sales)..where((t) => t.id.equals('today'))).write(SalesCompanion(date: Value(midnight)));
    await (db.update(db.sales)..where((t) => t.id.equals('yday'))).write(SalesCompanion(date: Value(dayBefore)));
    expect((await dashboard()).todaySales, 100);
    expect(await list(), ['today']);
  });

  test('offline, a busy day is totalled whole, not one page of it', () async {
    open(ConnectivityResult.none);
    for (var i = 0; i < 130; i++) {
      await save(bill('b$i', 1));
    }
    expect(await list(), hasLength(130));
  });
}
