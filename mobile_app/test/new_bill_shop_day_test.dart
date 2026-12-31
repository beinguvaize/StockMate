// A bill made on New sale is dated by the shop's (India) day, not the phone's,
// so it is in "Sales today" at once, offline and still waiting. Money collected
// from that screen is dated the same way.
//
// The real screen, sync queue and dashboard provider; no internet. The phone's
// clock is fixed at instants where its own date differs from India's: run this
// file with TZ=Asia/Kolkata, America/Halifax and Pacific/Auckland.

import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' hide Tenant, Client;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const tenant = 'T1';

String _jwt() {
  String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part({'sub': 'U1', 'exp': 4102444800})}.sig';
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      // Only the customer list answers; everything else is "no internet".
      httpClient: MockClient((r) async => r.url.path.endsWith('/clients')
          ? http.Response(
              jsonEncode([{'id': 'C1', 'name': 'Ramesh', 'phone': '9', 'outstanding_balance': 500}]),
              200,
              request: r,
              headers: {'content-type': 'application/json'})
          : http.Response('{"message":"down"}', 500,
              request: r, headers: {'content-type': 'application/json'})),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
    await Supabase.instance.client.auth.recoverSession(jsonEncode({
      'access_token': _jwt(),
      'token_type': 'bearer',
      'refresh_token': 'r',
      'user': {'id': 'U1', 'app_metadata': {}, 'user_metadata': {}, 'aud': 'authenticated', 'created_at': '2026-01-01T00:00:00Z'},
    }));
  });

  tearDown(() => phoneNow = DateTime.now);

  for (final (name, instant, india) in [
    // 00:30 in India on the 11th; still the 10th west of India.
    ('just after India midnight', DateTime.utc(2026, 3, 10, 19), '2026-03-11'),
    // 17:30 in India on the 10th; already the 11th in Auckland.
    ('India afternoon', DateTime.utc(2026, 3, 10, 12), '2026-03-10'),
  ]) {
    testWidgets('$name: the bill and the money are on the India day', (t) async {
      phoneNow = () => instant.toLocal();
      t.view.physicalSize = const Size(900, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final db = AppDatabase.connect(NativeDatabase.memory());
      final svc = SyncService(db, transport: FakeSyncTransport(online: false), autoStart: false);
      // Not closed: an in-memory database, and drift's close never finishes under
      // the test's fake clock once the screen has watched it.
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => const TenantContext(
              userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
              tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
            )),
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.none)),
        productsProvider.overrideWith((ref) async => const [
              Product(id: 'P', tenantId: tenant, name: 'Soap', costPrice: 0, sellingPrice: 40, stock: 100, taxRate: 0, cessRate: 0),
            ]),
        tenantProfileProvider.overrideWith((ref) async => {'tax_mode': 'NONE'}),
        posStoresProvider.overrideWith((ref) async => const []),
        topSellingQtyProvider.overrideWith((ref) async => const {}),
      ]);

      Future<void> pumps() async {
        for (var i = 0; i < 12; i++) {
          await t.pump(const Duration(milliseconds: 200));
        }
      }

      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: Consumer(builder: (context, ref, _) {
          ref.watch(tenantContextProvider);
          ref.watch(tenantProfileProvider);
          return const MaterialApp(home: AddSaleScreen());
        }),
      ));
      await pumps();

      // Pick the customer, put one item in the basket, save for cash.
      await t.tap(find.bySemanticsLabel(RegExp('^Customer:')));
      await pumps();
      await t.tap(find.text('Ramesh'));
      await pumps();
      await t.tap(find.text('Soap'));
      await pumps();
      await t.tap(find.textContaining('Add to basket'));
      await pumps();
      await t.tap(find.bySemanticsLabel(RegExp('^Checkout,')));
      await pumps();
      t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
      await pumps();

      // Then collect some of what the customer still owes.
      await t.enterText(find.byType(TextField).last, '100');
      await t.ensureVisible(find.text('Collect'));
      await t.tap(find.text('Collect'));
      await pumps();
      await t.tap(find.text('Confirm'));
      await pumps();

      final jobs = await db.select(db.syncMutations).get();
      Map<String, dynamic> sent(String rpc) =>
          jsonDecode(jobs.singleWhere((j) => j.rpcName == rpc).payload) as Map<String, dynamic>;
      expect(sent('process_sale')['p_date'], india);
      expect(sent('process_sale')['p_sold_at'], instant.toIso8601String());
      expect(sent('settle_client_payment')['p_date'], india);

      // Sales today, offline, with the bill still waiting.
      DashboardMetrics? m;
      c.listen(telemetryProvider, (_, next) => m = next.valueOrNull);
      await pumps();
      expect((m!.todaySales, m!.todayBillCount), (40.0, 1));

      await t.pumpWidget(const SizedBox());
      c.dispose();
      svc.dispose();
      await t.pump(const Duration(seconds: 10));
    });
  }
}
