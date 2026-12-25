// A step after the sale that the server refuses (void the unpaid UPI bill, mark
// it paid, save the amount received) stays on the sale's success sheet until
// the person closes it. It used to be a snackbar that left by itself after six
// seconds. The server's own words go to the error log, under the reference the
// sheet shows.
//
// The real screen and sync service; only the network is faked.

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
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const tenant = 'T1';

String _jwt() {
  String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part({'sub': 'U1', 'exp': 4102444800})}.sig';
}

/// Records the sale, then refuses the steps named here: 'void_sale', or a
/// column of the sales row.
class _RefuseAfter extends FakeSyncTransport {
  final Set<String> refused;
  _RefuseAfter(this.refused) : super(online: true);

  Never _no() => throw PostgrestException(message: 'closed day 2026-03-10', code: 'P0001');

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) =>
      refused.contains(name) ? Future.sync(_no) : super.rpc(name, params);

  @override
  Future<void> update(String table, String id, Map<String, dynamic> fields) =>
      fields.keys.any(refused.contains) ? Future.sync(_no) : super.update(table, id, fields);
}

const notVoided = 'could not be voided';
const notPaid = 'could not be marked as paid';
const notReceived = 'The amount received was not saved';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    PackageInfo.setMockInitialValues(
        appName: 'app', packageName: 'p', version: '1.0.0', buildNumber: '1', buildSignature: '');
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

  late MemoryErrorQueueStore log;

  /// Sells one item. [upi] answers "Did the UPI payment arrive?" (null: a cash
  /// sale). Runs [check] with the success sheet open.
  Future<void> sell(WidgetTester t, Set<String> refused, bool? upi,
      Future<void> Function() check) async {
    log = MemoryErrorQueueStore();
    ErrorReporter.instance = ErrorReporter(
        store: log, sink: (_) async => throw Exception('kept on the phone'));
    final net = _RefuseAfter(refused);
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    final svc = SyncService(db, transport: net, autoStart: false);
    // Not closed: an in-memory database, and drift's close never finishes under
    // the test's fake clock once the screen has watched it.
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
            tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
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

    await t.tap(find.text('Soap'));
    await pumps();
    await t.tap(find.textContaining('Add to basket'));
    await pumps();
    await t.tap(find.bySemanticsLabel(RegExp('^Checkout,')));
    await pumps();
    if (upi != null) {
      await t.tap(find.text('UPI').first);
      await pumps();
      // This shop has no UPI ID, so any preview of the QR is closed again.
      if (find.text('Close').evaluate().isNotEmpty) {
        await t.tap(find.text('Close'));
        await pumps();
      }
    }
    t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
    await pumps();
    if (upi != null) {
      await t.tap(find.text(upi ? 'Payment received' : 'Not received'));
      await pumps();
    }
    expect(net.recorded, hasLength(1));

    // Well past any snackbar: whatever is said must still be there.
    await t.pump(const Duration(seconds: 30));
    await pumps();
    expect(find.text('Sale recorded!'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    await check();

    await t.pumpWidget(const SizedBox());
    c.dispose();
    svc.dispose();
    await t.pump(const Duration(seconds: 10));
  }

  // One test for every case: the app version is read once per run and kept, and
  // a second test's clock would wait for the first one's for ever.
  testWidgets('a refused step is said on the sheet until it is closed', (t) async {
    for (final (refused, upi, says, action) in [
      ('void_sale', false, notVoided, 'Void unpaid UPI bill'),
      ('paymentStatus', true, notPaid, 'Mark UPI bill paid'),
      ('amount_received', null, notReceived, 'Save amount received'),
    ]) {
      await sell(t, {refused}, upi, () async {
        for (final m in [notVoided, notPaid, notReceived]) {
          expect(find.textContaining(m), m == says ? findsOneWidget : findsNothing,
              reason: '$refused refused');
        }
        // The server's words are in the log, not on the sheet.
        expect(find.textContaining('closed day'), findsNothing);
        final row = jsonDecode(log.rows.single) as Map<String, dynamic>;
        expect(row['action'], action);
        expect(row['tenant_id'], tenant);
        expect(row['error_message'], contains('closed day 2026-03-10'));
        final ref = row['reference_id'] as String;

        // The line's Details opens the support sheet with the same reference.
        await t.ensureVisible(find.text('Details · $ref'));
        await t.tap(find.text('Details · $ref'));
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        expect(find.text(ref), findsOneWidget);
        expect(find.textContaining('closed day'), findsOneWidget);
      });
    }

    // Two steps refused: both are said.
    await sell(t, {'paymentStatus', 'amount_received'}, true, () async {
      expect(find.textContaining(notPaid), findsOneWidget);
      expect(find.textContaining(notReceived), findsOneWidget);
      expect(log.rows, hasLength(2));
    });

    // Nothing refused: nothing is said.
    await sell(t, {}, true, () async {
      expect(find.textContaining('Details'), findsNothing);
      expect(log.rows, isEmpty);
    });
  });
}
