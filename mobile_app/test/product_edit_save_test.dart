// Editing a product on the phone sends only what was changed on the form.
// The real Edit Product screen, the real outbox, and a stand-in server whose
// copy has moved on: stock sold, cost worked out again, renamed elsewhere.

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
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' hide Tenant, Client;
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/features/inventory/presentation/add_product_screen.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

/// What the phone holds.
const onPhone = <String, dynamic>{
  'id': 'P1', 'tenant_id': 'T1', 'name': 'Rice', 'sku': 'R-1', 'category': 'Grocery', 'unit': 'kg',
  'costPrice': 30.1234, 'sellingPrice': 40.0, 'stock': 12.5, 'taxRate': 5.0, 'cess_rate': 0.0, 'hsn_code': '1006', 'image': null,
};

/// What the server holds by now.
final onServer = <String, dynamic>{
  ...onPhone, 'costPrice': 33.3333, 'stock': 7.25, 'taxRate': 12.0, 'category': 'Staples', 'hsn_code': '100630', 'image': 'new.jpg', 'barcode': '8900000000036',
};

class _Server extends FakeSyncTransport {
  _Server({super.online});
  Map<String, dynamic> product = {...onServer};
  final sent = <Map<String, dynamic>>[];

  @override
  Future<void> upsert(String table, Map<String, dynamic> row) async {
    await super.upsert(table, row);
    sent.add(row);
    product = {...product, ...row};
  }

  @override
  Future<void> update(String table, String id, Map<String, dynamic> fields) async {
    await super.update(table, id, fields);
    sent.add(fields);
    product = {...product, ...fields};
  }
}

void main() {
  // The screen's own requests to Supabase, past the outbox.
  final direct = <Map<String, dynamic>>[];
  var barcodeRead = true;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async {
        const json = {'content-type': 'application/json'};
        if (r.method == 'GET' && barcodeRead && r.url.path.endsWith('/products')) {
          return http.Response('[{"barcode":"8900000000036"}]', 200, request: r, headers: json);
        }
        if (r.method == 'PATCH') {
          direct.add(jsonDecode(r.body) as Map<String, dynamic>);
          return http.Response('', 204, request: r);
        }
        return http.Response('{"message":"down"}', 500, request: r, headers: json);
      }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  late AppDatabase db;
  late _Server server;
  late SyncService svc;
  setUp(() {
    direct.clear();
    barcodeRead = true;
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Finder field(String label) => find.descendant(
      of: find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == 'BlField')).first,
      matching: find.byType(EditableText));

  /// Opens the form, types [values] by field label, and saves.
  Future<void> edit(WidgetTester t, Map<String, String> values, {bool online = true, String? unit, String? slab, Map<String, dynamic> moved = const {}}) async {
    t.view.physicalSize = const Size(430, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    db = AppDatabase.connect(NativeDatabase.memory());
    await db.into(db.products).insert(productFromServer(onPhone));
    final product = await db.select(db.products).getSingle();
    server = _Server(online: online)..product = {...onServer, ...moved};
    svc = SyncService(db, transport: server, autoStart: false);
    final net = StreamController<ConnectivityResult>()..add(ConnectivityResult.wifi);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
            tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => net.stream),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      productsRealtimeSubscriberProvider.overrideWith((ref) {}),
    ]);
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      c.dispose();
      svc.dispose();
      await t.pump(const Duration(seconds: 20));
    });
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: Consumer(builder: (context, ref, _) {
        ref.watch(tenantContextProvider);
        ref.watch(productsProvider);
        return MaterialApp(home: Scaffold(body: Builder(builder: (context) => TextButton(
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => AddProductScreen(product: product))),
              child: const Text('open'),
            ))));
      }),
    ));
    await settle(t);
    await t.tap(find.text('open'));
    await settle(t);
    Future<void> fill() async {
      for (final MapEntry(:key, :value) in values.entries) {
        if (find.text(key).evaluate().isEmpty) continue;
        await t.enterText(field(key), value);
        await settle(t);
      }
    }
    await fill();
    await t.tap(find.text('Next: pricing'));
    await settle(t);
    await fill();
    if (slab != null) {
      await t.tap(find.text('GST 5%'));
      await settle(t);
      await t.tap(find.text(slab));
      await settle(t);
    }
    await t.tap(find.text('Next: stock'));
    await settle(t);
    await fill();
    if (unit != null) {
      await t.tap(find.text(unit));
      await settle(t);
    }
    await t.tap(find.text('Save changes'));
    await settle(t);
    await svc.sync(force: true);
    await settle(t);
    expect(find.text('Save changes'), findsNothing, reason: 'saved, so the form closed');
  }

  Map<String, dynamic> serverWith(Map<String, dynamic> changed) => {...onServer, ...changed};

  testWidgets('only the name changed: stock, cost and the rest stay as the server has them', (t) async {
    await edit(t, {'Product name': 'Basmati Rice'});
    expect(server.product, serverWith({'name': 'Basmati Rice'}));
    expect(server.sent, [{'name': 'Basmati Rice'}]);
    expect(direct, isEmpty);
    final local = await db.select(db.products).getSingle();
    expect((local.name, local.stock, local.costPrice), ('Basmati Rice', 12.5, 30.1234));
  });

  testWidgets('only the selling price, offline: the queued save sends nothing else either', (t) async {
    await edit(t, {'Selling price': '45'}, online: false);
    expect(server.product, onServer);
    server.goOnline();
    await svc.sync(force: true);
    await settle(t);
    expect(server.product, serverWith({'sellingPrice': 45.0}));
  });

  testWidgets('stock or cost typed on the form is still sent, and only that', (t) async {
    await edit(t, {'Current stock': '20', 'Cost price': '31'});
    expect(server.product, serverWith({'stock': 20.0, 'costPrice': 31.0}));
  });

  testWidgets('every other field, changed together', (t) async {
    await edit(t, {'SKU': 'R-2', 'HSN / SAC code': ''}, unit: 'box');
    expect(server.product, serverWith({'sku': 'R-2', 'hsn_code': null, 'unit': 'box'}));
  });

  testWidgets('a tax slab picked here sends the rate and the cess together', (t) async {
    // The phone still has 5% + no cess; the server has moved to 12% + 1% cess.
    await edit(t, {}, slab: 'GST 18%', moved: {'cess_rate': 1.0});
    expect(server.sent, [{'taxRate': 18.0, 'cess_rate': 0.0}]);
    expect((server.product['taxRate'], server.product['cess_rate']), (18.0, 0.0));
    final local = await db.select(db.products).getSingle();
    expect((local.taxRate, local.cessRate), (18.0, 0.0));
  });

  testWidgets('a barcode is sent when it was changed', (t) async {
    await edit(t, {'Barcode': '8900000000012'});
    expect(direct, [{'barcode': '8900000000012'}]);
    expect(server.sent, isEmpty);
  });

  testWidgets('the saved barcode could not be read: it is not wiped', (t) async {
    barcodeRead = false;
    await edit(t, {'Product name': 'Basmati Rice'});
    expect(direct, isEmpty);
  });

  testWidgets('nothing changed: nothing is sent', (t) async {
    await edit(t, {});
    expect(server.sent, isEmpty);
    expect(direct, isEmpty);
    expect(await db.select(db.syncMutations).get(), isEmpty);
  });
}
