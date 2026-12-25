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
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/data/van_place.dart';
import 'package:mobile_app/features/logistics/presentation/driver_route_screen.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'support/fake_sync_transport.dart';

/// My route with no trip, "Make a sale": a van that has two stock places (made before
/// 20270281). The bill goes to the place whose stock the sale screen shows, the oldest.
/// The server here answers in the order asked for, and newest first when none is asked.
List<Map<String, dynamic>> places = [];
Map<String, num> qty = {};
String? shown;
http.Response j(Object? b, http.Request r, [int s = 200]) => http.Response(jsonEncode(b), s, request: r, headers: {'content-type': 'application/json'});
Future<http.Response> server(http.Request r) async {
  final q = r.url.queryParameters;
  if (r.url.path.endsWith('/inventory_locations')) {
    var rows = [...places];
    if (q['reference_id'] != null) rows = rows.where((x) => 'eq.${x['reference_id']}' == q['reference_id']).toList();
    if ((q['order'] ?? '').startsWith('created_at.asc')) rows.sort((a, b) { final c = '${a['created_at']}'.compareTo('${b['created_at']}'); return c != 0 ? c : '${a['id']}'.compareTo('${b['id']}'); });
    if (q['limit'] != null) rows = rows.take(int.parse(q['limit']!)).toList();
    return j(rows, r);
  }
  if (r.url.path.endsWith('/inventory_balances')) {
    return j([for (final e in qty.entries) if ((q['location_id'] == null || q['location_id'] == 'eq.${e.key}') && (q['quantity'] == null || e.value > 0)) {'product_id': 'P1', 'location_id': e.key, 'quantity': e.value}], r);
  }
  if (r.url.path.endsWith('/products')) return j([{'id': 'P1', 'name': 'Soap', 'sellingPrice': 40}], r);
  if (r.url.path.endsWith('/vehicles')) return j([{'id': 'V', 'name': 'Blue', 'plate': 'K', 'status': 'ACTIVE'}], r);
  return j([], r);
}
Map<String, dynamic> pl(String id, String at, {String v = 'V'}) => {'id': id, 'tenant_id': 'T1', 'name': 'Van $v', 'type': 'VEHICLE', 'reference_id': v, 'created_at': at};

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(url: 'http://fake.local', anonKey: 'anon', httpClient: MockClient(server), authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false), debug: false);
  });
  setUp(() { places = []; qty = {}; shown = null; });
  Future<void> pumps(WidgetTester t) async { for (var i = 0; i < 12; i++) { await t.pump(const Duration(milliseconds: 200)); } }
  Future<void> Function() close = () async {};
  Future<void> open(WidgetTester t, Widget screen) async {
    t.view.physicalSize = const Size(900, 1800); t.view.devicePixelRatio = 1; addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    await db.into(db.products).insert(productFromServer({'id': 'P1', 'tenant_id': 'T1', 'name': 'Soap', 'barcode': '8901234567894', 'sellingPrice': 40, 'stock': 100}));
    final svc = SyncService(db, transport: FakeSyncTransport(online: false), autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(userProfile: UserProfile(id: 'U1', email: '', name: 'O', roles: ['OWNER'], tenantId: 'T1'), tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'))),
      databaseProvider.overrideWithValue(db), syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.none)),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      tenantProfileProvider.overrideWith((ref) async => {'tax_mode': 'NONE'}),
      posStoresProvider.overrideWith((ref) async => const []), topSellingQtyProvider.overrideWith((ref) async => const {}),
      activeRouteProvider.overrideWith((ref) => Stream.value(null)),
      productsRealtimeSubscriberProvider.overrideWith((ref) {}),
      // the place vanStockProvider reads, without its live stream (no realtime server here)
      vanStockProvider.overrideWith((ref, van) async* {
        shown = await readVanPlace(Supabase.instance.client, van);
        yield const [];
      }),
    ]);
    close = () async {
      await t.pumpWidget(const SizedBox());
      c.dispose();
      svc.dispose();
      await t.pump(const Duration(seconds: 90));
    };
    await t.pumpWidget(UncontrolledProviderScope(container: c, child: Consumer(builder: (_, ref, _) { ref.watch(tenantContextProvider); ref.watch(tenantProfileProvider); ref.watch(productsProvider); return MaterialApp(home: screen); })));
    await pumps(t);
  }

  Future<void> makeASale(WidgetTester t) async {
    await open(t, const Scaffold(body: DriverRouteScreen()));
    t.takeException();
    await t.tap(find.text('Make a sale'));
    await pumps(t);
  }

  testWidgets('stock on both places: the van is not listed twice, bill and stock are of the oldest', (t) async {
    places = [pl('new', '2026-06-01'), pl('old', '2026-01-01')];
    qty = {'new': 5, 'old': 3};
    await makeASale(t);
    expect(t.widget<AddSaleScreen>(find.byType(AddSaleScreen)).locationId, 'old');
    expect(shown, 'old');
    await close();
  });

  testWidgets('stock only on the newer place: it says so, no sale screen with nothing in it', (t) async {
    places = [pl('new', '2026-06-01'), pl('old', '2026-01-01')];
    qty = {'new': 5, 'old': 0};
    await makeASale(t);
    expect(find.byType(AddSaleScreen), findsNothing);
    expect(find.textContaining('No vans have stock loaded.'), findsOneWidget);
    await close();
  });

  testWidgets('two vans, one with two places: each once, and the pick opens its oldest place', (t) async {
    places = [pl('new', '2026-06-01'), pl('w', '2026-03-01', v: 'W'), pl('old', '2026-01-01')];
    qty = {'new': 5, 'old': 3, 'w': 2};
    await makeASale(t);
    expect(find.text('Van V'), findsOneWidget);
    expect(find.text('Van W'), findsOneWidget);
    await t.tap(find.text('Van V'));
    await pumps(t);
    expect(t.widget<AddSaleScreen>(find.byType(AddSaleScreen)).locationId, 'old');
    await close();
  });
}
