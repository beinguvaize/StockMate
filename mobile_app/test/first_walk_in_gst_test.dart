// The first walk-in bill after the app starts, on the real screens with the
// real profile provider: nothing here reads the profile but the app itself, as
// main.dart builds it (GstNotice above everything). What the checkout sheet
// shows, untouched, is what is saved. The purchase form waits for the shop's
// registration type.
import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' hide Tenant, Client;
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart' show BlSlide;
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:mobile_app/features/purchases/presentation/purchase_gst_widgets.dart' show GstPricesModeSwitch;
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/presentation/widgets/gst_notice.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const soap = {'id': 'P1', 'tenant_id': 'T1', 'name': 'Soap', 'sku': 'SOAP-1', 'sellingPrice': 100, 'stock': 100, 'taxRate': 18};

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      // Only the purchase form's two lists answer; all else is down.
      httpClient: MockClient((r) async {
        final rows = r.url.path.endsWith('/products') ? [soap] : r.url.path.endsWith('/suppliers') ? [{'id': 'S1', 'name': 'Acme'}] : null;
        return http.Response(jsonEncode(rows ?? {'message': 'down'}), rows == null ? 500 : 200,
            request: r, headers: {'content-type': 'application/json'});
      }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
    // Someone is signed in: a sale is not taken otherwise.
    await Supabase.instance.client.auth.recoverSession(jsonEncode({
      'access_token': 'test', 'token_type': 'bearer', 'refresh_token': 'test', 'expires_in': 999999,
      'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 999999,
      'user': {'id': 'U1', 'aud': 'authenticated', 'app_metadata': {}, 'user_metadata': {}, 'created_at': '2026-01-01T00:00:00Z'},
    }));
  });

  late AppDatabase db;
  late void Function() close;

  /// Starts the app on [screen]. The main row takes [seconds] (null: no
  /// internet), and the registration type as long again.
  Future<void> start(WidgetTester t, Widget screen,
      {required Map<String, dynamic>? saved, required Map<String, dynamic> server, required int? seconds}) async {
    SharedPreferences.setMockInitialValues({});
    if (saved != null) await OfflineContextCache.saveBusinessProfile('T1', saved);
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    db = AppDatabase.connect(NativeDatabase.memory());
    await db.into(db.products).insert(productFromServer(soap));
    final svc = SyncService(db, transport: FakeSyncTransport(online: false), autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
            tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.none)),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      saleProfileReaderProvider.overrideWithValue((_) async {
        await Future<void>.delayed(Duration(seconds: seconds ?? 0));
        if (seconds == null) throw Exception('Failed host lookup');
        return {...server}..remove('gst_registration_type');
      }),
      registrationTypeReaderProvider.overrideWithValue((_) async {
        await Future<void>.delayed(Duration(seconds: seconds ?? 0));
        return {'gst_registration_type': ?server['gst_registration_type']};
      }),
      posStoresProvider.overrideWith((ref) async => const []),
      topSellingQtyProvider.overrideWith((ref) async => const {}),
      productsRealtimeSubscriberProvider.overrideWith((ref) {}),
    ]);
    close = () {
      c.dispose();
      svc.dispose();
    };
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(builder: (_, child) => GstNotice(child: child!), home: screen),
    ));
  }

  Future<void> beat(WidgetTester t, [int n = 5]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  /// Closes the app and lets its timers run out.
  Future<void> stop(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    close();
    await t.pump(const Duration(seconds: 40));
  }

  for (final (speed, seconds) in [('1 s', 1), ('3 s', 3), ('8 s', 8), ('no internet', null)]) {
    for (final (mode, want) in [('INCLUSIVE', 100), ('EXCLUSIVE', 118), ('NONE', 100)]) {
      testWidgets('$mode shop, $speed: the untouched sheet shows what is saved', (t) async {
        final row = {'name': 'Shop', 'tax_mode': mode};
        await start(t, const AddSaleScreen(), saved: row, server: row, seconds: seconds);
        await beat(t);
        await t.tap(find.text('Soap').first);
        await beat(t);
        await t.tap(find.textContaining('Add to basket'));
        await beat(t);
        await t.tap(find.bySemanticsLabel(RegExp('^Checkout, 1 item')));
        await beat(t, 160); // whatever is still being read lands under the open sheet
        // The total is drawn one figure at a time.
        final drawn = t.widgetList<RichText>(find.descendant(of: find.byType(BottomSheet), matching: find.byType(RichText)))
            .map((w) => w.text.toPlainText()).join();
        final shown = RegExp(r'Grand Total₹([\d.,]+)').firstMatch(drawn)?[1];
        unawaited(Future.sync(t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed));
        await beat(t, 20);
        final sent = await (db.select(db.syncMutations)..where((m) => m.rpcName.equals('process_sale'))).get();
        final saved = (jsonDecode(sent.single.payload) as Map)['p_total_amount'];
        expect((shown, saved), ('$want.00', want));
        await stop(t);
      });
    }
  }

  // The form is as it was before New sale was given the profile early: it
  // waits for the server's registration type, whatever the phone has saved.
  group('the purchase form', () {
    setUp(() => PurchaseGstPayload.serverReady = true);
    tearDown(() => PurchaseGstPayload.serverReady = null);

    for (final (saved, server) in [
      (null, 'REGULAR'),
      (null, 'COMPOSITION'),
      ('REGULAR', 'COMPOSITION'),
      ('COMPOSITION', 'REGULAR'),
    ]) {
      testWidgets('saved ${saved ?? 'nothing'}, server $server: goes by the server', (t) async {
        Map<String, dynamic> row(String type) =>
            {'name': 'Shop', 'tax_mode': 'EXCLUSIVE', 'gst_no': '29AAAAA0000A1Z5', 'gst_registration_type': type};
        await start(t, const PurchasesScreen(), saved: saved == null ? null : row(saved), server: row(server), seconds: 2);
        await beat(t);
        await t.tap(find.text('Add purchase').last);
        await beat(t, 10);
        // The main row lands at 2 s, the type at 4 s: not open before that.
        for (var i = 0; i < 40; i++) {
          expect(find.text('Select a supplier'), findsNothing);
          await beat(t, 1);
        }
        await beat(t, 30);
        await t.tap(find.text('Select a supplier'));
        await beat(t, 10);
        await t.tap(find.text('Acme'));
        await beat(t, 10);
        await t.tap(find.text('Next: items'));
        await beat(t, 10);
        expect(find.byType(GstPricesModeSwitch), server == 'REGULAR' ? findsOneWidget : findsNothing);
        await stop(t);
      });
    }
  });
}
