// "Adjust stock" on the phone, driven through the real Inventory screen.
//
//  - Decimal stock is kept: adding 1 to 2.5 sends 1, not 0.5.
//  - Minus and plus send the change that was asked for, whatever figure this
//    phone holds.
//  - A typed count is a "Set to": it is worked out from the server's stock and
//    is never sent as a difference from this phone's copy.
//
// Uses only what the screen had before the fix, so it runs against it too.

import 'dart:convert';

import 'package:drift/drift.dart' show Value;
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
import 'package:mobile_app/features/inventory/presentation/inventory_screen.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

/// A signed-in OWNER. The product sheet's Edit, Adjust stock and Delete
/// buttons answer to the inventory role matrix, so without a context the sheet
/// is read-only and there is no "Adjust stock" to tap. This test is about the
/// dialog's arithmetic, not about who may open it.
const _owner = TenantContext(
  userProfile: UserProfile(
    id: 'U1',
    email: '',
    name: 'Owner',
    roles: ['OWNER'],
    tenantId: 'T1',
  ),
  tenant: Tenant(
    id: 'T1',
    name: 'Shop',
    slug: 'shop',
    plan: 'PRO',
    status: 'ACTIVE',
  ),
);

/// The count in the dialog, not the screen's search box behind it.
Finder stockField() => find.byWidgetPredicate((w) =>
    w is TextField && w.textAlign == TextAlign.center);

/// What the server holds for the product; null = it cannot be reached.
double? serverStock;

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async {
        if (serverStock != null && r.url.path.endsWith('/inventory_balances')) {
          return http.Response(
              jsonEncode([
                {'quantity': serverStock}
              ]),
              200,
              request: r,
              headers: {'content-type': 'application/json'});
        }
        return http.Response('{"message":"down"}', 500,
            request: r, headers: {'content-type': 'application/json'});
      }),
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  late AppDatabase db;
  late FakeSyncTransport net;
  late SyncService svc;

  Future<void> open(WidgetTester t, double phoneStock) async {
    t.view.physicalSize = const Size(1200, 2600);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: false);
    svc = SyncService(db, transport: net, autoStart: false);
    await db.into(db.products).insert(ProductsCompanion.insert(
        id: 'P1',
        tenantId: 'T1',
        name: 'Loose rice',
        unit: const Value('KG'),
        stock: Value(phoneStock)));
    final products = await db.select(db.products).get();
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        productsProvider.overrideWith((ref) async => products),
        productsRealtimeSubscriberProvider.overrideWithValue(null),
        tenantContextProvider.overrideWith((ref) async => _owner),
      ],
      child: const MaterialApp(home: Scaffold(body: InventoryScreen())),
    ));
    await t.pumpAndSettle();
    t.takeException(); // the test font overflows the stock card by 4 px
    await t.tap(find.text('Loose rice'));
    await t.pumpAndSettle();
    await t.tap(find.text('Adjust stock'));
    await t.pumpAndSettle();
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle(const Duration(seconds: 10));
    svc.dispose();
    await db.close();
  }

  Future<void> apply(WidgetTester t) async {
    await t.tap(find.text('Apply'));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<List<double>> sent() async => [
        for (final j in await db.select(db.syncMutations).get())
          (jsonDecode(j.payload)['p_amount'] as num).toDouble()
      ];

  Future<double> onPhone() async =>
      (await db.select(db.products).getSingle()).stock;

  testWidgets('plus on 2.5 sends 1 and leaves 3.5', (t) async {
    serverStock = null;
    await open(t, 2.5);
    await t.tap(find.bySemanticsLabel('One more'));
    await t.pump();
    await apply(t);
    expect(await sent(), [1.0]);
    expect(await onPhone(), 3.5);
    await close(t);
  });

  testWidgets('minus on 2.5 sends -1 and leaves 1.5', (t) async {
    serverStock = null;
    await open(t, 2.5);
    await t.tap(find.bySemanticsLabel('One less'));
    await t.pump();
    await apply(t);
    expect(await sent(), [-1.0]);
    expect(await onPhone(), 1.5);
    await close(t);
  });

  testWidgets('on -3, plus sends +1', (t) async {
    serverStock = null;
    await open(t, -3);
    await t.tap(find.bySemanticsLabel('One more'));
    await t.pump();
    await apply(t);
    expect(await sent(), [1.0]);
    expect(await onPhone(), -2);
    await close(t);
  });

  testWidgets('on -3, minus sends -1', (t) async {
    serverStock = null;
    await open(t, -3);
    await t.tap(find.bySemanticsLabel('One less'));
    await t.pump();
    await apply(t);
    expect(await sent(), [-1.0]);
    expect(await onPhone(), -4);
    await close(t);
  });

  testWidgets('from -3 up to 0, minus still takes a plus back', (t) async {
    serverStock = null;
    await open(t, -3);
    for (var i = 0; i < 3; i++) {
      await t.tap(find.bySemanticsLabel('One more'));
      await t.pump();
    }
    await t.tap(find.bySemanticsLabel('One less'));
    await t.pump();
    await apply(t);
    expect(await sent(), [2.0]);
    expect(await onPhone(), -1);
    await close(t);
  });

  testWidgets('minus never sends a part of one', (t) async {
    serverStock = null;
    await open(t, 0.5);
    await t.tap(find.bySemanticsLabel('One less'));
    await t.pump();
    await apply(t); // Apply stays off: nothing was changed
    expect(await sent(), isEmpty);
    expect(await onPhone(), 0.5);
    await close(t);
  });

  testWidgets('a typed count is worked out from the server, not this phone',
      (t) async {
    serverStock = 6.25; // another device has sold since this phone's copy
    await open(t, 10);
    await t.enterText(stockField(), '7.5');
    await t.pump();
    await apply(t);
    expect(await sent(), [1.25]);
    expect(await onPhone(), 7.5);
    await close(t);
  });

  testWidgets('a typed count with no server figure changes nothing', (t) async {
    serverStock = null;
    await open(t, 10);
    await t.enterText(stockField(), '7');
    await t.pump();
    await apply(t);
    expect(await sent(), isEmpty);
    expect(await onPhone(), 10);
    expect(find.textContaining('Nothing was changed'), findsOneWidget);
    await close(t);
  });

  testWidgets('a typed count equal to the server figure sends nothing',
      (t) async {
    serverStock = 8;
    await open(t, 10);
    await t.enterText(stockField(), '8');
    await t.pump();
    await apply(t);
    expect(await sent(), isEmpty);
    expect(await onPhone(), 8);
    expect(find.textContaining('nothing was changed'), findsOneWidget);
    await close(t);
  });

  testWidgets('a typed count waits for unsent bills of that product', (t) async {
    serverStock = 10;
    await open(t, 8);
    await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
        targetTable: 'rpc:process_sale',
        action: 'rpc',
        rpcName: const Value('process_sale'),
        payload: jsonEncode({
          'p_items': [
            {'id': 'P1', 'quantity': 2}
          ]
        })));
    await t.enterText(stockField(), '7');
    await t.pump();
    await apply(t);
    expect((await db.select(db.syncMutations).get()), hasLength(1));
    expect(await onPhone(), 8);
    expect(find.textContaining('not sent'), findsOneWidget);
    // It says where to go and what to do there.
    expect(find.textContaining('Open the sync sheet'), findsOneWidget);
    expect(find.textContaining('retry or discard it'), findsOneWidget);
    await close(t);
  });
}
