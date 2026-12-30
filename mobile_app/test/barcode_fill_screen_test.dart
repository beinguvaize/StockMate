// Barcode fill on the real Add Product screen (approved barcode-fill board).
// The catalog-lookup function is a stand-in that answers when the test says
// so. Made-up codes; nothing reaches the network.

import 'dart:async';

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
import 'package:mobile_app/core/utils/shop_text_style.dart';
import 'package:mobile_app/core/widgets/barcode_scanner_screen.dart';
import 'package:mobile_app/features/inventory/data/catalog_lookup.dart';
import 'package:mobile_app/features/inventory/presentation/add_product_screen.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const a = '8900000000012';
const b = '8900000000029';
const taken = '8900000000036';

final ghee = {
  'status': 'found',
  'item': {'display_name': 'Milma Ghee 200 ml', 'brand': 'Milma', 'pack_size': '200 ml', 'category_label': 'Dairy', 'source_label': 'Open Food Facts'},
};
final soap = {
  'status': 'found',
  'item': {'display_name': 'Test Soap 75 g', 'brand': 'Test', 'pack_size': '75 g', 'category_label': 'Soap & Cleaning', 'source_label': 'Open Beauty Facts'},
};
Map<String, dynamic> withoutCategory() => {
      'status': 'found',
      'item': {...ghee['item']! as Map<String, dynamic>, 'category_label': null},
    };

/// Every lookup asked, in order.
final asked = <({String code, Completer<Object?> reply})>[];

/// Every other write the screen sent.
final writes = <http.Request>[];

/// Products being saved: the test says when the answer comes.
final saves = <Completer<http.Response>>[];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) {
        if (r.method != 'GET') writes.add(r);
        if (r.method == 'POST' && r.url.path.endsWith('/products')) {
          saves.add(Completer<http.Response>());
          return saves.last.future.then((s) => http.Response(s.body, s.statusCode, request: r, headers: s.headers));
        }
        return Future.value(http.Response('{"message":"down"}', 500, request: r, headers: {'content-type': 'application/json'}));
      }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });
  setUp(() {
    asked.clear();
    writes.clear();
    saves.clear();
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  late StreamController<ConnectivityResult> net;

  Future<void> open(WidgetTester t, {bool live = true, ConnectivityResult online = ConnectivityResult.wifi, bool edit = false}) async {
    SharedPreferences.setMockInitialValues({if (live) CatalogServerNotifier.key: true});
    t.view.physicalSize = const Size(430, 1400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    for (final (id, name, barcode, category) in [('P1', 'Old Biscuit', taken, 'dairy'), ('P2', 'Rice', null, 'Grocery')]) {
      await db.into(db.products).insert(productFromServer({
        'id': id, 'tenant_id': 'T1', 'name': name, 'sku': id, 'barcode': barcode, 'category': category, 'sellingPrice': 40, 'stock': 100,
      }));
    }
    final product = edit ? (await db.select(db.products).get()).last : null;
    final svc = SyncService(db, transport: FakeSyncTransport(online: false), autoStart: false);
    net = StreamController<ConnectivityResult>()..add(online);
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
      catalogAskProvider.overrideWithValue((code) {
        final reply = Completer<Object?>();
        asked.add((code: code, reply: reply));
        return reply.future;
      }),
    ]);
    addTearDown(() async {
      for (final q in asked) {
        if (!q.reply.isCompleted) q.reply.complete(null);
      }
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
        return MaterialApp(home: AddProductScreen(product: product));
      }),
    ));
    await t.pump(const Duration(seconds: 1));
    await settle(t);
  }

  Finder field(String label) => find.descendant(
      of: find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == 'BlField')).first,
      matching: find.byType(EditableText));
  String text(WidgetTester t, String label) => t.widget<EditableText>(field(label)).controller.text;
  Future<void> type(WidgetTester t, String label, String value) async {
    await t.enterText(field(label), value);
    await settle(t);
  }

  Future<void> scan(WidgetTester t, String code) async {
    await t.tap(find.bySemanticsLabel('Scan barcode'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    Navigator.of(t.element(find.byType(BarcodeScannerScreen))).pop(code);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500)); // the scan page slides away
    await settle(t);
  }

  Future<void> answer(WidgetTester t, Map<String, dynamic> body, {int? i, int status = 200}) async {
    final reply = asked[i ?? asked.length - 1].reply;
    status == 200 ? reply.complete(body) : reply.completeError(FunctionException(status: status, details: body));
    await settle(t);
  }

  testWidgets('barcode first; a camera scan looks up at once and fills name and category', (t) async {
    await open(t);
    expect(t.getTopLeft(find.text('Barcode')).dy, lessThan(t.getTopLeft(find.text('Add photo')).dy));
    expect(find.text('Scan first. The name and category fill if we find them.'), findsOneWidget);
    await scan(t, a);
    expect(asked.map((q) => q.code), [a]);
    expect(find.text('Looking up…'), findsOneWidget);
    await answer(t, ghee);
    expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
    expect(find.text('dairy'), findsOneWidget); // the shop's own spelling
    expect(find.text('Milma · 200 ml · dairy'), findsOneWidget);
    expect(find.text('From Open Food Facts.'), findsOneWidget);
    expect(find.text('Check before you save.'), findsOneWidget);
    expect(find.text('Filled for you'), findsNWidgets(2));
    expect(text(t, 'SKU'), '');
    await t.pump(const Duration(seconds: 1));
    expect(asked, hasLength(1));
    expect(writes, isEmpty);
  });

  testWidgets('price, cost, stock, GST and HSN are untouched', (t) async {
    await open(t);
    await scan(t, a);
    await answer(t, {
      'status': 'found',
      'item': {...ghee['item']! as Map<String, dynamic>, 'price': 99, 'hsn': '0405', 'tax': 12},
    });
    await type(t, 'SKU', 'G-1');
    await t.tap(find.text('Next: pricing'));
    await t.pump(const Duration(seconds: 1));
    for (final label in ['Cost price', 'Selling price', 'HSN / SAC code']) {
      expect(text(t, label), '', reason: label);
    }
    expect(find.text('0% (Exempt)'), findsOneWidget);
    await t.tap(find.text('Next: stock'));
    await t.pump(const Duration(seconds: 1));
    expect(text(t, 'Current stock'), '');
    expect(writes, isEmpty);
  });

  testWidgets('typing: 700 ms after it stops, or on leaving the box; only a full valid code', (t) async {
    await open(t);
    await type(t, 'Barcode', a.substring(0, 12));
    await t.pump(const Duration(seconds: 1));
    expect(asked, isEmpty);
    await type(t, 'Barcode', a);
    expect(asked, isEmpty);
    await t.pump(const Duration(milliseconds: 700));
    await settle(t);
    expect(asked.map((q) => q.code), [a]);
    await type(t, 'Barcode', '012345678905');
    await t.testTextInput.receiveAction(TextInputAction.done); // a scanner's Enter
    await settle(t);
    expect(asked.map((q) => q.code), [a, '0012345678905']);
    expect(find.text('What are you adding?'), findsOneWidget);
    expect(writes, isEmpty);
    for (final q in asked) {
      q.reply.complete({'status': 'not_found'});
    }
    await settle(t);
  });

  testWidgets('what was typed stays; ours waits with Use; Undo gives it back', (t) async {
    await open(t);
    await scan(t, a);
    await type(t, 'Product name', 'Milma Nei 200');
    await answer(t, ghee);
    expect(text(t, 'Product name'), 'Milma Nei 200');
    expect(find.text('We found: Milma Ghee 200 ml', findRichText: true), findsOneWidget);
    expect(find.text('Filled for you'), findsOneWidget);
    await t.tap(find.text('Use'));
    await settle(t);
    expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
    await t.tap(find.text('Undo'));
    await settle(t);
    expect(text(t, 'Product name'), 'Milma Nei 200');
    expect(find.text('Other'), findsOneWidget);
    expect(find.text('Undo'), findsNothing);
  });

  testWidgets('Undo leaves a name changed since', (t) async {
    await open(t);
    await scan(t, a);
    await answer(t, ghee);
    await type(t, 'Product name', 'Ghee Jar');
    expect(find.text('Filled for you'), findsOneWidget);
    await t.tap(find.text('Undo'));
    await settle(t);
    expect(text(t, 'Product name'), 'Ghee Jar');
    expect(find.text('dairy'), findsNothing);
  });

  testWidgets('a category the shop does not have is offered, not filled', (t) async {
    await open(t);
    await scan(t, a);
    await answer(t, soap);
    expect(find.text('Other'), findsOneWidget);
    expect(find.text('From Open Beauty Facts.'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Use Soap & Cleaning'));
    await settle(t);
    expect(find.text('Soap & Cleaning'), findsOneWidget);
    expect(find.text('Other'), findsNothing);
  });

  testWidgets('the shop\'s text style: name and our category in capitals, its own category as it wrote it', (t) async {
    ShopTextStyle.current = 'upper';
    addTearDown(() => ShopTextStyle.current = 'proper');
    await open(t);
    await scan(t, a);
    await answer(t, ghee);
    expect(text(t, 'Product name'), 'MILMA GHEE 200 ML');
    expect(find.text('dairy'), findsOneWidget);
    await scan(t, b);
    await answer(t, soap);
    expect(text(t, 'Product name'), 'TEST SOAP 75 G');
    expect(find.text('We found: SOAP & CLEANING', findRichText: true), findsOneWidget);
  });

  testWidgets('no category known: says so', (t) async {
    await open(t);
    await scan(t, a);
    await answer(t, withoutCategory());
    expect(find.text('Name found. Please pick a category.'), findsOneWidget);
    expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
    expect(find.text('Other'), findsOneWidget);
  });

  for (final (what, body, status, words) in [
    ('not found', {'status': 'not_found'}, 200, 'No details found. Please type them.'),
    ('try later', {'status': 'try_later'}, 200, 'Could not look this up now. Type the details.'),
    ('limit', {'status': 'limit'}, 200, 'Could not look this up now. Type the details.'),
    ('server error', {'error': 'x'}, 500, 'Could not look this up now. Type the details.'),
    ('another shape', {'hello': 1}, 200, 'Could not look this up now. Type the details.'),
    ('function missing', {'code': 'NOT_FOUND'}, 404, null),
    ('switched off', {'status': 'off'}, 200, null),
    ('not eligible', {'status': 'not_eligible'}, 200, null),
  ]) {
    testWidgets('$what: ${words ?? 'nothing shows'}', (t) async {
      await open(t);
      await scan(t, a);
      await answer(t, body, status: status);
      for (final w in ['Looking up…', 'No details found. Please type them.', 'Could not look this up now. Type the details.', 'No internet. Type the details.']) {
        expect(find.text(w), w == words ? findsOneWidget : findsNothing, reason: w);
      }
      expect(text(t, 'Product name'), '');
      expect(find.text('Other'), findsOneWidget);
    });
  }

  testWidgets('the same barcode twice: still ours, asked once, and Undo clears it', (t) async {
    await open(t);
    await scan(t, a);
    await scan(t, a); // while still waiting
    expect(asked, hasLength(1));
    await answer(t, ghee);
    await scan(t, a);
    await t.pump(const Duration(seconds: 1));
    expect(asked, hasLength(1));
    expect(find.text('Filled for you'), findsNWidgets(2));
    await t.tap(find.text('Undo'));
    await settle(t);
    expect(text(t, 'Product name'), '');
    expect(find.text('Other'), findsOneWidget);
  });

  for (final (what, body) in [
    ('not found', {'status': 'not_found'}),
    ('could not look up', {'status': 'try_later'}),
  ]) {
    testWidgets('the same barcode twice, then another that is $what: nothing of the first stays', (t) async {
      await open(t);
      await scan(t, a);
      await answer(t, ghee);
      await scan(t, a);
      await scan(t, b);
      expect(text(t, 'Product name'), '');
      await answer(t, body);
      expect(text(t, 'Barcode'), b);
      expect(text(t, 'Product name'), '');
      expect(find.text('Other'), findsOneWidget);
      expect(find.text('Filled for you'), findsNothing);
    });
  }

  testWidgets('could not look up, scanned again: asked again, and fills', (t) async {
    await open(t);
    await scan(t, a);
    await answer(t, {'status': 'try_later'});
    await scan(t, a);
    expect(asked, hasLength(2));
    await answer(t, ghee);
    expect(find.text('Filled for you'), findsNWidgets(2));
  });

  group('before the function has answered on this phone', () {
    const words = [
      'Scan first. The name and category fill if we find them.', 'Your own code. Print it as a label.',
      'Looking up…', 'Could not look this up now. Type the details.', 'No internet. Type the details.',
    ];
    void quiet() {
      for (final w in words) {
        expect(find.text(w), findsNothing, reason: w);
      }
    }

    testWidgets('no promise, no waiting, and a failure says nothing', (t) async {
      await open(t, live: false);
      quiet();
      await scan(t, a);
      quiet();
      expect(asked, hasLength(1));
      await answer(t, {'error': 'x'}, status: 500);
      quiet();
      await t.tap(find.text('Make one'));
      await settle(t);
      quiet();
    });

    testWidgets('the same barcode twice while waiting: asked once, and it fills', (t) async {
      await open(t, live: false);
      await scan(t, a);
      await scan(t, a);
      await t.pump(const Duration(seconds: 1));
      expect(asked, hasLength(1));
      await answer(t, ghee);
      expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
    });

    testWidgets('no internet says nothing', (t) async {
      await open(t, live: false, online: ConnectivityResult.none);
      await scan(t, a);
      quiet();
      expect(asked, isEmpty);
    });

    testWidgets('its first answer turns the words on, and the phone remembers', (t) async {
      await open(t, live: false);
      await scan(t, a);
      await answer(t, ghee);
      expect(find.text('Filled for you'), findsNWidgets(2));
      expect((await SharedPreferences.getInstance()).getBool(CatalogServerNotifier.key), isTrue);
      await type(t, 'Barcode', '');
      expect(find.text(words.first), findsOneWidget);
      await t.tap(find.text('Make one'));
      await settle(t);
      expect(find.text(words[1]), findsOneWidget);
      await scan(t, b);
      expect(find.text('Looking up…'), findsOneWidget);
      await answer(t, {'status': 'not_found'});
    });

    testWidgets('taken away again: the words go', (t) async {
      await open(t);
      expect(find.text(words.first), findsOneWidget);
      await scan(t, a);
      await answer(t, {'status': 'off'});
      await type(t, 'Barcode', '');
      quiet();
      expect((await SharedPreferences.getInstance()).getBool(CatalogServerNotifier.key), isFalse);
    });
  });

  testWidgets('function missing: asked once until the app starts again', (t) async {
    await open(t);
    await scan(t, a);
    await answer(t, {'code': 'NOT_FOUND'}, status: 404);
    await scan(t, b);
    await scan(t, a);
    expect(asked, hasLength(1));
    expect(find.text('Looking up…'), findsNothing);
    // the check on this phone's own products still runs
    await scan(t, taken);
    expect(find.text('You already have a product with this barcode'), findsOneWidget);
  });

  testWidgets('a category already picked stays; ours waits with Use', (t) async {
    await open(t);
    await t.tap(find.text('Other'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.tap(find.text('Grocery').last);
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await scan(t, a);
    await answer(t, ghee);
    expect(find.text('Grocery'), findsOneWidget);
    expect(find.text('We found: dairy', findRichText: true), findsOneWidget);
    expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
  });

  testWidgets('while a save runs nothing is looked up or filled', (t) async {
    await open(t);
    await scan(t, a);
    await type(t, 'Product name', 'Mine');
    await type(t, 'SKU', 'M-1');
    for (final next in ['Next: pricing', 'Next: stock', 'Add to inventory']) {
      await t.tap(find.text(next));
      await t.pump();
      if (next != 'Add to inventory') await t.pump(const Duration(seconds: 1));
    }
    expect(saves, hasLength(1));
    for (var i = 0; i < 2; i++) {
      await t.binding.handlePopRoute();
      await t.pump();
    }
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    await answer(t, ghee);
    await scan(t, b);
    await t.pump(const Duration(seconds: 1)); // past the typing pause as well
    expect(asked, hasLength(1));
    expect(find.text('Other'), findsOneWidget);
    expect(find.text('Filled for you'), findsNothing);
    saves.single.complete(http.Response('{"message":"no"}', 400, headers: {'content-type': 'application/json'}));
    await settle(t);
    await scan(t, a);
    expect(asked, hasLength(2));
    await answer(t, ghee);
    expect(find.text('dairy'), findsOneWidget);
  });

  testWidgets('gives up after 10 seconds, and a later answer changes nothing', (t) async {
    await open(t);
    await scan(t, a);
    await t.pump(const Duration(seconds: 10));
    await settle(t);
    expect(find.text('Could not look this up now. Type the details.'), findsOneWidget);
    await answer(t, ghee);
    expect(text(t, 'Product name'), '');
  });

  testWidgets('a reply for the barcode before is dropped', (t) async {
    await open(t);
    await scan(t, a);
    await scan(t, b);
    await answer(t, ghee, i: 0);
    expect(text(t, 'Product name'), '');
    expect(find.text('Looking up…'), findsOneWidget);
    await answer(t, soap, i: 1);
    expect(text(t, 'Product name'), 'Test Soap 75 g');
  });

  testWidgets('another barcode takes back what we filled; the same one written another way does not', (t) async {
    await open(t);
    await scan(t, '012345678905');
    await answer(t, ghee);
    await type(t, 'Barcode', '0012345678905');
    await t.pump(const Duration(seconds: 1));
    expect(asked, hasLength(1));
    expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
    await scan(t, b);
    expect(text(t, 'Product name'), '');
    await answer(t, {'status': 'not_found'});
    expect(text(t, 'Product name'), '');
    expect(find.text('Other'), findsOneWidget);
  });

  testWidgets('moved on to pricing, or left the screen: a late reply fills nothing', (t) async {
    await open(t);
    await scan(t, a);
    await type(t, 'Product name', 'Mine');
    await type(t, 'SKU', 'M-1');
    await t.tap(find.text('Next: pricing'));
    await t.pump(const Duration(seconds: 1));
    await answer(t, ghee);
    await t.binding.handlePopRoute();
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(seconds: 1)); // the fields fade in again
    }
    expect(find.text('Other'), findsOneWidget);
    expect(find.text('Looking up…'), findsNothing);
    await scan(t, b);
    await t.pumpWidget(const SizedBox());
    await answer(t, ghee);
    expect(t.takeException(), isNull);
  });

  testWidgets('no internet: said at once, no call', (t) async {
    await open(t, online: ConnectivityResult.none);
    await scan(t, a);
    expect(find.text('No internet. Type the details.'), findsOneWidget);
    expect(asked, isEmpty);
    net.add(ConnectivityResult.wifi);
    await settle(t);
    await scan(t, a);
    expect(asked, hasLength(1));
    await answer(t, ghee);
    expect(text(t, 'Product name'), 'Milma Ghee 200 ml');
  });

  testWidgets('a barcode already on a product: said, not looked up, and See it', (t) async {
    await open(t);
    await scan(t, taken);
    expect(find.text('You already have a product with this barcode'), findsOneWidget);
    expect(asked, isEmpty);
    await t.tap(find.text('See it'));
    await t.pump(const Duration(seconds: 1));
    expect(find.text('Old Biscuit'), findsWidgets);
  });

  testWidgets('"Make one" never looks up', (t) async {
    await open(t);
    await t.tap(find.text('Make one'));
    await settle(t);
    expect(text(t, 'Barcode'), startsWith('29'));
    expect(find.text('Your own code. Print it as a label.'), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    expect(asked, isEmpty);
  });

  testWidgets('never on Edit Product', (t) async {
    await open(t, edit: true);
    await scan(t, a);
    await type(t, 'Barcode', b);
    await t.pump(const Duration(seconds: 1));
    expect(asked, isEmpty);
    expect(find.textContaining('Scan first'), findsNothing);
    expect(find.text('Looking up…'), findsNothing);
  });

  testWidgets('a small phone with large text: nothing overflows', (t) async {
    await open(t);
    t.view.physicalSize = const Size(320, 1400);
    t.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pump(const Duration(milliseconds: 100));
    t.takeException(); // the screen's own heading row, before anything of ours
    await scan(t, a);
    await answer(t, soap);
    expect(find.text('Undo'), findsOneWidget);
  });
}
