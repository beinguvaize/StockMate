// Load Van on the real screen, against a small server that keeps the ids it has seen.
//
//  - One product is one server call: the warehouse and the van change together.
//  - When the answer is lost the screen stays, the number stays picked, and loading
//    again moves the goods once, even when the screen was left and opened again.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/logistics/data/van_load_words.dart';
import 'package:mobile_app/features/logistics/data/van_place.dart';
import 'package:mobile_app/features/logistics/presentation/load_van_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

double warehouse = 10, van = 0;
final seen = <String>{};
final calls = <String>[];

/// The order the warehouse was asked for in.
String? warehouseOrder;

/// And the van's place.
String? vanOrder;

/// The van has no place when first asked for; another device makes one meanwhile.
bool madeElsewhere = false;

/// The kind of place that cannot be read.
String? placeDown;

/// What happens to the next move: 'ok', 'lost' (moved, no answer), 'short' (refused).
List<String> next = [];

http.Response _json(Object? body, http.Request r, [int status = 200]) =>
    http.Response(jsonEncode(body), status, request: r, headers: {'content-type': 'application/json'});

Future<http.Response> server(http.Request r) async {
  final path = r.url.path;
  if (path.endsWith('/inventory_locations')) {
    if (r.method == 'POST') {
      madeElsewhere = false;
      return _json({'code': '23505', 'hint': 'VAN_PLACE_EXISTS', 'message': 'This van already has its stock place. Try again.'}, r, 409);
    }
    if (madeElsewhere && r.url.queryParameters['type'] == 'eq.VEHICLE') return _json([], r);
    if (r.url.queryParameters['type'] == 'eq.$placeDown') return _json({'code': 'XX000', 'message': 'down'}, r, 400);
    if (r.url.queryParameters['type'] == 'eq.VEHICLE') vanOrder = r.url.queryParameters['order'];
    if (r.url.queryParameters['type'] == 'eq.WAREHOUSE') warehouseOrder = r.url.queryParameters['order'];
    return _json([{'id': r.url.queryParameters['type'] == 'eq.VEHICLE' ? 'VAN' : 'WH'}], r);
  }
  if (path.endsWith('/inventory_balances')) return _json([{'product_id': 'P1', 'quantity': warehouse}], r);
  if (path.endsWith('/products')) return _json([{'id': 'P1', 'name': 'Soap'}], r);
  if (path.contains('/rpc/')) {
    final fn = path.split('/').last;
    calls.add(fn);
    final p = jsonDecode(r.body) as Map<String, dynamic>;
    final how = next.isEmpty ? 'ok' : next.removeAt(0);
    if (how == 'short') {
      return _json({'code': 'P0001', 'message': 'TRANSFER_SHORT: Soap has 1 at the source and this moves 2'}, r, 400);
    }
    final fresh = seen.add('${p['p_op_id']}');
    if (fresh) {
      if (fn == 'transfer_inventory_atomic') {
        warehouse -= p['p_qty'] as num;
        van += p['p_qty'] as num;
      } else {
        if (p['p_location_id'] == 'WH') warehouse += p['p_amount'] as num;
        if (p['p_location_id'] == 'VAN') van += p['p_amount'] as num;
      }
    }
    if (how == 'lost') throw http.ClientException('Connection closed before full header was received');
    return _json(fresh, r);
  }
  return _json({'message': 'down'}, r, 500);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient(server),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });
  setUp(() {
    warehouse = 10;
    van = 0;
    seen.clear();
    calls.clear();
    next = [];
    placeDown = null;
    madeElsewhere = false;
  });

  Future<void> pumps(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => const TenantContext(
              userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
              tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
            )),
      ],
      child: MaterialApp(
        home: Consumer(builder: (context, ref, _) {
          ref.watch(tenantContextProvider);
          return Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const LoadVanScreen(vehicleId: 'V1', vehicleName: 'Van 1'))),
              child: const Text('open'),
            ),
          );
        }),
      ),
    ));
    await pumps(t);
    await t.tap(find.text('open'));
    await pumps(t);
  }

  Future<void> pick(WidgetTester t, int n) async {
    for (var i = 0; i < n; i++) {
      await t.tap(find.bySemanticsLabel('One more Soap'));
      await t.pump();
    }
  }

  Future<void> load(WidgetTester t) async {
    await t.tap(find.text('Load vehicle'));
    await pumps(t);
  }

  testWidgets('with several warehouses it is always the oldest, as on the web', (t) async {
    await open(t);
    expect(warehouseOrder, matches(r'^created_at\.asc[^,]*,id\.asc'));
  });

  testWidgets('one call per product; the screen closes', (t) async {
    await open(t);
    await pick(t, 3);
    await load(t);
    expect(calls, ['transfer_inventory_atomic']);
    expect((warehouse, van), (7, 3));
    expect(find.text('Load Van'), findsNothing);
    expect(find.textContaining('Loaded 3 units onto Van 1'), findsOneWidget);
  });

  testWidgets('a lost answer: the screen stays, and loading again moves them once', (t) async {
    next = ['lost'];
    await open(t);
    await pick(t, 3);
    await load(t);
    expect(find.textContaining('could not be confirmed'), findsOneWidget);
    expect(find.text('Load Van'), findsOneWidget);
    expect(find.text('3 units'), findsOneWidget);
    await load(t);
    expect((warehouse, van), (7, 3));
    expect(find.text('Load Van'), findsNothing);
  });

  testWidgets('a lost answer, the screen left and opened again: still once; a later load is a new one', (t) async {
    next = ['lost'];
    await open(t);
    await pick(t, 2);
    await load(t);
    await open(t);
    await pick(t, 2);
    await load(t);
    expect((warehouse, van), (8, 2));
    expect(find.textContaining('had already moved on the first try'), findsOneWidget);
    await open(t);
    await pick(t, 2);
    await load(t);
    expect((warehouse, van), (6, 4));
  });

  testWidgets('a lost answer and the app started again: still once', (t) async {
    next = ['lost'];
    await open(t);
    await pick(t, 4);
    await load(t);
    OpenVanMoves.restart();
    await open(t);
    await pick(t, 4);
    await load(t);
    expect((warehouse, van), (6, 4));
    expect(find.textContaining('had already moved on the first try'), findsOneWidget);
  });

  testWidgets('the same numbers the next day are a new load', (t) async {
    next = ['lost'];
    await open(t);
    await pick(t, 1);
    await load(t);
    final now = DateTime.now();
    OpenVanMoves.clock = () => now.add(OpenVanMoves.keepFor);
    addTearDown(() => OpenVanMoves.clock = DateTime.now);
    await open(t);
    await pick(t, 1);
    await load(t);
    expect((warehouse, van), (8, 2));
  });

  testWidgets('the time counts from the last try, also after the app was started again', (t) async {
    final start = DateTime.now();
    addTearDown(() => OpenVanMoves.clock = DateTime.now);
    Future<void> at(Duration after) async {
      OpenVanMoves.clock = () => start.add(after);
      OpenVanMoves.restart();
      await open(t);
      await pick(t, 3);
      await load(t);
    }

    next = ['lost', 'lost'];
    await at(Duration.zero);
    await at(const Duration(hours: 11, minutes: 59));
    await at(const Duration(hours: 12, minutes: 1));
    expect((warehouse, van), (7, 3));
    expect(find.textContaining('had already moved on the first try'), findsOneWidget);
  });

  testWidgets('the phone cannot keep the load: said until the load is confirmed', (t) async {
    final store = OpenVanMoves.store;
    addTearDown(() => OpenVanMoves.store = store);
    for (final broken in <Future<bool> Function(String)>[(_) async => false, (_) async => throw 'disk full']) {
      OpenVanMoves.store = broken;
      next = ['lost'];
      await open(t);
      expect(find.text(vanLoadNotKept), findsNothing);
      await pick(t, 1);
      await load(t);
      expect(find.textContaining('could not be confirmed'), findsOneWidget);
      expect(find.text(vanLoadNotKept), findsOneWidget);
      await load(t);
      expect(OpenVanMoves.notKept.value, isFalse);
    }
    expect((warehouse, van), (8, 2));
    // Refused at once: nothing moved, nothing to keep.
    next = ['short'];
    await open(t);
    await pick(t, 1);
    await load(t);
    expect(find.textContaining('did not move'), findsOneWidget);
    expect(find.text(vanLoadNotKept), findsNothing);
  });

  testWidgets('a lost answer, then refused, then sent again: still the first load', (t) async {
    next = ['lost', 'short'];
    await open(t);
    await pick(t, 2);
    await load(t);
    await load(t);
    expect(find.textContaining('did not move'), findsOneWidget);
    await load(t);
    expect((warehouse, van), (8, 2));
  });

  testWidgets("the van's place cannot be read: nothing is sent, and an open try stays open", (t) async {
    await open(t);
    await pick(t, 2);
    placeDown = 'VEHICLE';
    await load(t);
    expect(calls, isEmpty);
    expect(find.textContaining('Nothing was loaded: the stock places could not be read.'), findsOneWidget);
    placeDown = null;
    next = ['lost'];
    await load(t);
    placeDown = 'VEHICLE';
    await load(t);
    expect(calls, hasLength(1));
    expect(find.textContaining('Nothing was loaded'), findsNothing);
    expect(find.textContaining('The earlier try of 1 product is still not confirmed.'), findsOneWidget);
    placeDown = null;
    await load(t);
    expect((warehouse, van), (8, 2));
  });

  testWidgets('of two places of the van it is always the oldest, then by id', (t) async {
    await open(t);
    await pick(t, 2);
    await load(t);
    expect(vanOrder, matches(r'^created_at\.asc[^,]*,id\.asc'));
    expect(firstPlaceByVan([
      {'id': 'old', 'reference_id': 'V1'},
      {'id': 'new', 'reference_id': 'V1'},
      {'id': 'x', 'reference_id': null},
    ]), {'V1': 'old'});
  });

  testWidgets('a lost load of 2, then 3 picked and the place not read: the open 2 is named', (t) async {
    next = ['lost'];
    await open(t);
    await pick(t, 2);
    await load(t);
    await pick(t, 1);
    expect(find.text('3 units'), findsOneWidget);
    placeDown = 'VEHICLE';
    await load(t);
    expect(calls, hasLength(1));
    expect(find.textContaining('Nothing was loaded'), findsNothing);
    expect(find.textContaining('An earlier load of 2 Soap is still not confirmed.'), findsOneWidget);
  });

  testWidgets("the van's place was made elsewhere in the same moment: the load goes on it", (t) async {
    madeElsewhere = true;
    await open(t);
    await pick(t, 2);
    await load(t);
    expect(calls, hasLength(1));
    expect((warehouse, van), (8, 2));
    expect(find.text('Load Van'), findsNothing);
  });

  testWidgets('refused: nothing moves, the reason is shown, the number stays', (t) async {
    next = ['short'];
    await open(t);
    await pick(t, 2);
    await load(t);
    expect((warehouse, van), (10, 0));
    expect(find.textContaining('1 product did not move. (Soap has 1 at the source and this moves 2)'), findsOneWidget);
    expect(find.text('2 units'), findsOneWidget);
  });
}
