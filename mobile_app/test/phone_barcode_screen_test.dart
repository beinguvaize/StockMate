// The phone's barcodes, on the real screens.
//
//  - "Make one" makes an in-store code beginning 29, as the web does. 20, 21
//    and 22 are what a weighing scale prints.
//  - A scan on New sale finds a product by its barcode, then by its SKU.
//  - A code typed in the New sale search box finds it by the same rules.
//  - The scan on a purchase finds it by the same rules.

import 'dart:convert';
import 'dart:io' show File, Platform;
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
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
import 'package:mobile_app/core/utils/barcode.dart';
import 'package:mobile_app/core/widgets/barcode_scanner_screen.dart';
import 'package:mobile_app/features/inventory/presentation/add_product_screen.dart';
import 'package:mobile_app/features/inventory/presentation/inventory_screen.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/data/models/van_stock.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/widgets/gst_notice.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const tenant = 'T1';

Map<String, dynamic> row(String id, String name, {String? sku, String? barcode, String? category}) => {
      'id': id,
      'tenant_id': tenant,
      'name': name,
      'sku': sku,
      'barcode': barcode,
      'category': category,
      'sellingPrice': 40,
      'stock': 100,
    };

final shop = [
  row('P1', 'Soap', sku: 'SOAP-1', barcode: '8901234567894'),
  row('P2', 'Rice', sku: 'RICE-5', barcode: '123456789013'),
];

/// What the purchase form's product list answers with.
List<Map<String, dynamic>> productRows = shop;

void main() {
  setUp(() => productRows = shop);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      // Only the purchase form's two lists answer; all else is down.
      httpClient: MockClient((r) async => r.url.path.endsWith('/products')
          ? http.Response(jsonEncode(productRows), 200, request: r, headers: {'content-type': 'application/json'})
          : r.url.path.endsWith('/suppliers')
          ? http.Response(jsonEncode([{'id': 'S1', 'name': 'Acme'}]), 200, request: r, headers: {'content-type': 'application/json'})
          : http.Response('{"message":"down"}', 500, request: r, headers: {'content-type': 'application/json'})),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  Future<void> pumps(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  // [van]: product ids loaded on van 'V'.
  // [watchProducts] false: nothing else on screen has loaded the product list.
  Future<void> open(WidgetTester t, Widget screen, List<Map<String, dynamic>> rows,
      {bool watchProducts = true,
      List<String> van = const [],
      List<String> emptied = const [],
      // Null: the app's own van stock, read from what [seed] saved.
      Future<void> Function(AppDatabase db)? seed}) async {
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    for (final r in rows) {
      await db.into(db.products).insert(productFromServer(r));
    }
    await seed?.call(db);
    final svc = SyncService(db, transport: FakeSyncTransport(online: false), autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
            tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.none)),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      tenantProfileProvider.overrideWith((ref) async => {'tax_mode': 'NONE'}),
      posStoresProvider.overrideWith((ref) async => const []),
      topSellingQtyProvider.overrideWith((ref) async => const {}),
      if (seed == null)
        vanStockProvider.overrideWith((ref, id) => Stream.value([
              for (final p in [...van, ...emptied])
                VanStockItem(productId: p, productName: p, quantity: van.contains(p) ? 5 : 0, sellingPrice: 40, locationId: 'L'),
            ])),
      // No realtime socket: its retry timer outlives the test.
      productsRealtimeSubscriberProvider.overrideWith((ref) {}),
    ]);
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      c.dispose();
      svc.dispose();
      await t.pump(const Duration(seconds: 10));
    });
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: Consumer(builder: (context, ref, _) {
        ref.watch(tenantContextProvider);
        ref.watch(tenantProfileProvider);
        if (watchProducts) ref.watch(productsProvider);
        return MaterialApp(builder: (_, child) => GstNotice(child: child!), home: screen);
      }),
    ));
    await pumps(t);
  }

  testWidgets('"Make one" makes a code beginning 29, not the scale\'s 21', (t) async {
    await open(t, const AddProductScreen(), const []);
    await t.ensureVisible(find.text('Make one'));
    await t.tap(find.text('Make one'));
    await t.pump();
    final codes = t
        .widgetList<EditableText>(find.byType(EditableText))
        .map((e) => e.controller.text)
        .where((v) => v.length == 13)
        .toList();
    expect(codes, hasLength(1));
    expect(codes.single, startsWith('29'));
  });

  testWidgets('"Make one" passes over a code a product already has', (t) async {
    final used = '290000000000${ean13CheckDigit('290000000000')}';
    barcodeRandom = _Digits([...List.filled(10, 0), ...List.filled(10, 1)]);
    addTearDown(() => barcodeRandom = Random());
    await open(t, const AddProductScreen(), [row('P9', 'Salt', barcode: used)], watchProducts: false);
    await t.ensureVisible(find.text('Make one'));
    await t.tap(find.text('Make one'));
    await pumps(t);
    final codes = t
        .widgetList<EditableText>(find.byType(EditableText))
        .map((e) => e.controller.text)
        .where((v) => v.length == 13)
        .toList();
    expect(codes, ['291111111111${ean13CheckDigit('291111111111')}']);
  });

  Future<void> openProductPicker(WidgetTester t) async {
    await t.tap(find.text('Add purchase').last);
    await pumps(t);
    await t.tap(find.text('Select a supplier'));
    await pumps(t);
    await t.tap(find.text('Acme'));
    await pumps(t);
    await t.tap(find.text('Next: items'));
    await pumps(t);
    await t.ensureVisible(find.text('Select product').first);
    await t.tap(find.text('Select product').first);
    await pumps(t);
  }

  Future<void> scan(WidgetTester t, String code) async {
    await t.tap(find.bySemanticsLabel('Scan barcode'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    Navigator.of(t.element(find.byType(BarcodeScannerScreen))).pop(code);
    await pumps(t);
  }


  for (final (what, code, sku) in [
    ('a product\'s barcode', '8901234567894', 'SOAP-1'),
    ('its SKU, as before', 'RICE-5', 'RICE-5'),
    ('13 digits read off a label of a stored 12', '1234567890135', 'RICE-5'),
  ]) {
    testWidgets('a scan of $what opens that product', (t) async {
      await open(t, const AddSaleScreen(), shop);
      await scan(t, code);
      expect(find.textContaining('SKU: $sku'), findsOneWidget);
      expect(find.textContaining('not found'), findsNothing);
    });
  }

  for (final (what, typed, name) in [
    ('a whole barcode', '8901234567894', 'Soap'),
    ('a barcode with a leading zero in front', '0123456789013', 'Rice'),
    ('13 digits read off a label of a stored 12', '1234567890135', 'Rice'),
    ('part of a name, as before', 'ric', 'Rice'),
    ('part of a SKU, as before', 'soap-', 'Soap'),
  ]) {
    testWidgets('New sale search: $what', (t) async {
      await open(t, const AddSaleScreen(), shop);
      await t.enterText(find.byType(TextField).first, typed);
      await pumps(t);
      expect(find.text(name), findsOneWidget);
      expect(find.text(name == 'Soap' ? 'Rice' : 'Soap'), findsNothing);
    });
  }

  for (final (what, code, name) in [
    ('the barcode', '8901234567894', 'Soap'),
    ('a leading zero more', '0123456789013', 'Rice'),
    ('13 digits of a stored 12', '1234567890135', 'Rice'),
    ('the SKU in small letters', 'rice-5', 'Rice'),
  ]) {
    testWidgets('a purchase scan of $what picks that product', (t) async {
      await open(t, const PurchasesScreen(), shop);
      await openProductPicker(t);
      await scan(t, code);
      expect(find.textContaining('No product with barcode'), findsNothing);
      // The picker has closed with the product on the line.
      expect(find.text(name), findsOneWidget);
      expect(find.text(name == 'Soap' ? 'Rice' : 'Soap'), findsNothing);
    });
  }

  for (final (what, code, name) in [
    ('a barcode', '8901234567894', 'Soap'),
    ('13 digits of a stored 12', '1234567890135', 'Rice'),
    ('a SKU, as before', 'RICE-5', 'Rice'),
  ]) {
    testWidgets('an Inventory scan of $what shows that product', (t) async {
      await open(t, const Scaffold(body: InventoryScreen()), shop);
      t.takeException(); // the test font overflows the stock card by 4 px
      await scan(t, code);
      expect(find.text(name), findsOneWidget);
      expect(find.text(name == 'Soap' ? 'Rice' : 'Soap'), findsNothing);
    });
  }
  // Nothing stops two products carrying one barcode (the same soap at two
  // prices). The phone must never choose between them.
  final twins = [
    row('P1', 'Soap 40', sku: 'S40', barcode: '8901234567894'),
    row('P2', 'Soap 55', sku: 'S55', barcode: '8901234567894'),
    row('P3', 'Rice', sku: 'RICE-5', barcode: '123456789013'),
  ];

  void expectBothToChooseFrom() {
    expect(find.text('Soap 40'), findsOneWidget);
    expect(find.text('Soap 55'), findsOneWidget);
    expect(find.text('Rice'), findsNothing);
    // Neither was opened for them.
    expect(find.textContaining('SKU: '), findsNothing);
  }

  testWidgets('New sale search: a code two products carry shows both', (t) async {
    await open(t, const AddSaleScreen(), twins);
    await t.enterText(find.byType(TextField).first, '8901234567894');
    await pumps(t);
    expectBothToChooseFrom();
  });

  testWidgets('New sale scan: a code two products carry lets the person choose', (t) async {
    await open(t, const AddSaleScreen(), twins);
    await scan(t, '8901234567894');
    expectBothToChooseFrom();
  });

  // A van lists only what it carries, so a shared code can show one product.
  // It must not then look like the only one.
  for (final (what, van, said) in [
    ('one of two on the van', ['P1'], '2 products have this code. Only 1 is on your van.'),
    ('neither on the van', ['P3'], '2 products have this code. None is on your van.'),
    ('both on the van', ['P1', 'P2'], '2 products have this code. Choose one.'),
  ]) {
    testWidgets('van sale scan, $what: says how many share the code', (t) async {
      await open(t, const AddSaleScreen(vehicleId: 'V', locationId: 'L'), twins, van: van);
      await scan(t, '8901234567894');
      expect(find.text(said), findsOneWidget);
      expect(find.textContaining('SKU: '), findsNothing);
    });
  }

  testWidgets('a shared code clears the category filter, so both are listed', (t) async {
    await open(t, const AddSaleScreen(), [
      row('P1', 'Soap 40', sku: 'S40', barcode: '8901234567894', category: 'Bath'),
      row('P2', 'Soap 55', sku: 'S55', barcode: '8901234567894', category: 'Bath'),
      row('P3', 'Rice', sku: 'RICE-5', category: 'Grocery'),
    ]);
    await t.tap(find.text('Grocery'));
    await pumps(t);
    expect(find.text('Soap 40'), findsNothing);
    await scan(t, '8901234567894');
    expectBothToChooseFrom();
  });

  // The shop holds 100 of each; the van carries 5 Soap and no Rice.
  Future<void> vanScan(WidgetTester t, String code) async {
    await open(t, const AddSaleScreen(vehicleId: 'V', locationId: 'L'), shop, van: ['P1']);
    await scan(t, code);
  }

  for (final (what, code) in [('barcode', '8901234567894'), ('SKU', 'soap-1')]) {
    testWidgets('van sale: a scanned $what opens the product with the van\'s stock', (t) async {
      await vanScan(t, code);
      expect(find.text('Low · 5'), findsOneWidget);
      expect(find.text('In Stock · 100'), findsNothing);
      await t.tap(find.textContaining('Add to basket'));
      await pumps(t);
      expect(find.bySemanticsLabel(RegExp('^Checkout, 1 item')), findsOneWidget);
    });
  }

  for (final (what, code) in [('barcode', '123456789013'), ('SKU', 'RICE-5')]) {
    testWidgets('van sale: a scanned $what that is not on the van adds nothing', (t) async {
      await vanScan(t, code);
      expect(find.text('Not on your van'), findsOneWidget);
      expect(find.textContaining('Add to basket'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^Checkout, [1-9]')), findsNothing);
    });
  }

  // The camera keeps reading the code held in front of it. Feed the real
  // scanner screen the same code 60 times over 3 seconds.
  Future<void> holdUnderCamera(WidgetTester t, String code) async {
    await t.tap(find.bySemanticsLabel('Scan barcode').last);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    final detect = t.widget<MobileScanner>(find.byType(MobileScanner)).onDetect!;
    for (var i = 0; i < 60; i++) {
      detect(BarcodeCapture(barcodes: [Barcode(rawValue: code)]));
      await t.pump(const Duration(milliseconds: 50));
    }
    await pumps(t);
    // The scanner closed itself, and only itself.
    expect(find.byType(BarcodeScannerScreen), findsNothing);
  }

  testWidgets('a code held under the camera: New sale takes it once', (t) async {
    await open(t, const AddSaleScreen(), shop);
    await holdUnderCamera(t, '8901234567894');
    expect(find.byType(AddSaleScreen), findsOneWidget);
    expect(find.textContaining('SKU: SOAP-1'), findsOneWidget);
    // Nothing is in the basket until the person adds it, and then it is one.
    expect(find.bySemanticsLabel(RegExp('^Checkout, [1-9]')), findsNothing);
    await t.tap(find.textContaining('Add to basket · ₹40'));
    await pumps(t);
    expect(find.bySemanticsLabel(RegExp('^Checkout, 1 item,')), findsOneWidget);
  });

  testWidgets('the GST line shows over New sale and its checkout, and the basket stays', (t) async {
    await open(t, const AddSaleScreen(), shop);
    await holdUnderCamera(t, '8901234567894');
    await t.tap(find.textContaining('Add to basket · ₹40'));
    await pumps(t);
    final app = ProviderScope.containerOf(t.element(find.byType(AddSaleScreen)));
    app.read(profileMemoryProvider).unsure(tenant);
    await pumps(t);
    const line = 'GST setting may have changed. Check before billing.';
    expect(find.text(line), findsOneWidget);
    await t.tap(find.bySemanticsLabel(RegExp('^Checkout, 1 item,')));
    await pumps(t);
    expect(find.byType(BottomSheet), findsOneWidget);
    // Not under the sheet: it can still be tapped.
    expect(find.text(line).hitTestable(), findsOneWidget);
    expect(find.text('Retry').hitTestable(), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('a code held under the camera: a purchase takes it once', (t) async {
    await open(t, const PurchasesScreen(), shop);
    await openProductPicker(t);
    await holdUnderCamera(t, '8901234567894');
    expect(find.text('Soap'), findsOneWidget);
    expect(find.text('Select product'), findsNothing);
    expect(find.text('Add another product'), findsOneWidget);
  });

  testWidgets('a code held under the camera: Inventory searches it once', (t) async {
    await open(t, const Scaffold(body: InventoryScreen()), shop);
    t.takeException(); // the test font overflows the stock card by 4 px
    await holdUnderCamera(t, '8901234567894');
    expect(find.byType(InventoryScreen), findsOneWidget);
    expect(find.text('8901234567894'), findsOneWidget);
    expect(find.text('Soap'), findsOneWidget);
  });

  testWidgets('a code held under the camera: Add product takes it once', (t) async {
    await open(t, const AddProductScreen(), const []);
    await t.ensureVisible(find.bySemanticsLabel('Scan barcode'));
    await holdUnderCamera(t, '8901234567894');
    expect(find.byType(AddProductScreen), findsOneWidget);
    expect(find.text('8901234567894'), findsOneWidget);
  });

  for (final (filter, stock) in [('Low', 2), ('Out', 0)]) {
    testWidgets('an Inventory scan clears the $filter filter, so both on a code are listed', (t) async {
      await open(t, const Scaffold(body: InventoryScreen()), [
        {...row('P1', 'Soap 40', sku: 'S40', barcode: '8901234567894'), 'stock': stock},
        row('P2', 'Soap 55', sku: 'S55', barcode: '8901234567894'),
      ]);
      t.takeException();
      await t.tap(find.textContaining(RegExp('^$filter ')).last);
      await pumps(t);
      expect(find.text('Soap 55'), findsNothing);
      await scan(t, '8901234567894');
      expect(find.text('Soap 40'), findsOneWidget);
      expect(find.text('Soap 55'), findsOneWidget);
    });
  }

  testWidgets('van sale: a product the van holds 0 of is not on the van', (t) async {
    await open(t, const AddSaleScreen(vehicleId: 'V', locationId: 'L'), shop, van: ['P2'], emptied: ['P1']);
    await scan(t, '8901234567894');
    expect(find.text('Not on your van'), findsOneWidget);
    expect(find.textContaining('Add to basket'), findsNothing);
  });

  // What the phone saved, with the server out of reach.
  Future<void> saveVan(AppDatabase db) => db.into(db.inventoryLocations).insert(inventoryLocationFromServer(
      {'id': 'L', 'tenant_id': tenant, 'name': 'Van', 'type': 'VEHICLE', 'reference_id': 'V'}));

  for (final (what, seed, said) in <(String, Future<void> Function(AppDatabase), String)>[
    ('saved van stock of 0', (db) async {
      await saveVan(db);
      await db.into(db.inventoryBalances).insert(inventoryBalanceFromServer(
          {'id': 'B1', 'tenant_id': tenant, 'product_id': 'P1', 'location_id': 'L', 'quantity': 0}));
    }, 'No stock on your van'),
    ('no van saved', (db) async {}, 'No van is set for you'),
  ]) {
    testWidgets('van sale scan, $what: says so', (t) async {
      await open(t, const AddSaleScreen(vehicleId: 'V', locationId: 'L'), shop, seed: seed);
      await scan(t, '8901234567894');
      expect(find.text(said), findsOneWidget);
      expect(find.textContaining('Add to basket'), findsNothing);
    });
  }

  test('the code lookup is kept until the product list changes', () async {
    var list = [const Product(id: 'P1', tenantId: tenant, name: 'Soap', barcode: '1', costPrice: 0, sellingPrice: 1, stock: 1, taxRate: 0, cessRate: 0)];
    final c = ProviderContainer(overrides: [productsProvider.overrideWith((ref) async => list)]);
    addTearDown(c.dispose);
    final sub = c.listen(productCodesProvider, (_, _) {});
    await c.read(productsProvider.future);
    final first = c.read(productCodesProvider);
    c.read(searchQueryProvider.notifier).state = 'so';
    expect(identical(c.read(productCodesProvider), first), isTrue);
    list = [...list];
    c.invalidate(productsProvider);
    await c.read(productsProvider.future);
    expect(identical(c.read(productCodesProvider), first), isFalse);
    sub.close();
  });

  testWidgets('an Inventory scan of a code two products carry shows both', (t) async {
    await open(t, const Scaffold(body: InventoryScreen()), twins);
    t.takeException(); // the test font overflows the stock card by 4 px
    await scan(t, '8901234567894');
    expectBothToChooseFrom();
  });

  testWidgets('a purchase scan of a code two products carry lets the person choose', (t) async {
    productRows = twins;
    await open(t, const PurchasesScreen(), twins);
    await openProductPicker(t);
    await scan(t, '8901234567894');
    // The picker stays open with both; nothing is on the line yet.
    expect(find.text('Soap 40'), findsOneWidget);
    expect(find.text('Soap 55'), findsOneWidget);
    expect(find.text('Rice'), findsNothing);
    await t.tap(find.text('Soap 55'));
    await pumps(t);
    expect(find.text('Soap 55'), findsOneWidget);
    expect(find.text('Soap 40'), findsNothing);
  });

  testWidgets('the purchase search shows every product on a typed code', (t) async {
    productRows = twins;
    await open(t, const PurchasesScreen(), twins);
    await openProductPicker(t);
    await t.enterText(find.byType(TextField).last, '08901234567894');
    await pumps(t);
    expect(find.text('Soap 40'), findsOneWidget);
    expect(find.text('Soap 55'), findsOneWidget);
    expect(find.text('Rice'), findsNothing);
  });

  // Last in this file: the letter shapes below stay loaded.
  group('the GST line on a 320 x 568 phone', () {
    setUpAll(() async {
      final root = Platform.environment['FLUTTER_ROOT'];
      final f = File('$root/bin/cache/artifacts/material_fonts/Roboto-Medium.ttf');
      for (final w in ['regular', '500', '600', '700']) {
        for (final family in ['Inter', 'InterTight']) {
          final l = FontLoader('${family}_$w')..addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
          await l.load();
        }
      }
    });

    /// What New sale loses to its own layout, and what can be reached.
    Future<({Set<String> overflow, bool checkout, bool slide})> look(WidgetTester t,
        {required double scale, required double keyboard, required void Function(ProfileMemory)? line}) async {
      await open(t, const AddSaleScreen(), shop);
      await holdUnderCamera(t, '8901234567894');
      await t.tap(find.textContaining('Add to basket · ₹40'));
      await pumps(t);
      final overflow = <String>{};
      final report = FlutterError.onError;
      FlutterError.onError = (d) => overflow.add(d.exceptionAsString().split('\n').first);
      try {
        t.view.physicalSize = const Size(320, 568);
        t.platformDispatcher.textScaleFactorTestValue = scale;
        t.view.viewInsets = FakeViewPadding(bottom: keyboard);
        final memory = ProviderScope.containerOf(t.element(find.byType(AddSaleScreen))).read(profileMemoryProvider);
        line?.call(memory);
        await pumps(t);
        if (line != null && keyboard == 0) {
          final text = find.text(memory.notice(tenant)!);
          expect(text.hitTestable(), findsOneWidget);
          final drawn = t.renderObject<RenderParagraph>(find.descendant(of: text, matching: find.byType(RichText)));
          expect(drawn.didExceedMaxLines, isFalse, reason: 'cut off at $scale');
          expect(find.text('Retry').hitTestable(), findsOneWidget);
          expect(t.getTopLeft(find.byType(AddSaleScreen)).dy, lessThanOrEqualTo(52));
        }
        final bar = find.bySemanticsLabel(RegExp('^Checkout, 1 item,')).hitTestable();
        final checkout = bar.evaluate().isNotEmpty;
        var slide = false;
        if (checkout) {
          await t.tap(bar);
          await pumps(t);
          slide = find.textContaining('Slide to').hitTestable().evaluate().isNotEmpty;
        }
        return (overflow: overflow, checkout: checkout, slide: slide);
      } finally {
        FlutterError.onError = report;
        t.platformDispatcher.clearTextScaleFactorTestValue();
        t.view.resetViewInsets();
      }
    }

    for (final scale in [1.0, 1.3, 2.0]) {
      for (final keyboard in [0.0, 260.0]) {
        for (final (name, line) in [
          ('changed', (ProfileMemory m) => m.unsure(tenant)),
          ('not loaded', (ProfileMemory m) => m.noProfile(tenant)),
        ]) {
          testWidgets('"$name", text $scale, keyboard $keyboard: nothing is lost to the line', (t) async {
            final without = await look(t, scale: scale, keyboard: keyboard, line: null);
            await t.pumpWidget(const SizedBox());
            final with_ = await look(t, scale: scale, keyboard: keyboard, line: line);
            expect(with_.overflow, without.overflow);
            expect((with_.checkout, with_.slide), (without.checkout, without.slide));
            if (keyboard == 0) expect(with_.checkout, isTrue);
            if (keyboard == 0 && scale < 2) expect((with_.slide, with_.overflow.length), (true, 0));
          });
        }
      }
    }

    testWidgets('the line is back when the keyboard closes', (t) async {
      await open(t, const AddSaleScreen(), shop);
      t.view.physicalSize = const Size(320, 568);
      ProviderScope.containerOf(t.element(find.byType(AddSaleScreen))).read(profileMemoryProvider).noProfile(tenant);
      t.view.viewInsets = const FakeViewPadding(bottom: 260);
      addTearDown(t.view.resetViewInsets);
      await pumps(t);
      expect(find.text('Retry'), findsNothing);
      t.view.resetViewInsets();
      await pumps(t);
      expect(find.text('Retry').hitTestable(), findsOneWidget);
    });
  });
}

/// A Random that hands out [digits] in turn.
class _Digits implements Random {
  _Digits(this.digits);
  final List<int> digits;
  var _i = 0;
  @override
  int nextInt(int max) => digits[_i++];
  @override
  bool nextBool() => false;
  @override
  double nextDouble() => 0;
}
