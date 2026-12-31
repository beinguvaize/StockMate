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
import 'package:mobile_app/core/auth/offline_guard.dart' show SafeMomentObserver, billingScreensOpen;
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
  late StreamController<ConnectivityResult> connection;
  late int asked; // requests to the server for the profile

  /// Starts the app on [screen]. The main row takes [seconds] (null: no
  /// internet), and the registration type as long again.
  Future<void> start(WidgetTester t, Widget screen,
      {required Map<String, dynamic>? saved, required Map<String, dynamic> server, required int? seconds,
      Future<void> Function()? net, bool online = false, double top = 30}) async {
    SharedPreferences.setMockInitialValues({});
    if (saved != null) await OfflineContextCache.saveBusinessProfile('T1', saved);
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    t.view.padding = FakeViewPadding(top: top); // the clock's bar
    asked = 0;
    connection = StreamController();
    connection.add(online ? ConnectivityResult.wifi : ConnectivityResult.none);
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
      connectivityProvider.overrideWith((ref) => connection.stream),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      saleProfileReaderProvider.overrideWithValue((_) async {
        asked++;
        if (net != null) await net();
        await Future<void>.delayed(Duration(seconds: seconds ?? 0));
        if (seconds == null) throw Exception('Failed host lookup');
        return {...server}..remove('gst_registration_type');
      }),
      registrationTypeReaderProvider.overrideWithValue((_) async {
        asked++;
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
      child: MaterialApp(
          navigatorObservers: [SafeMomentObserver()], // as in main.dart
          builder: (_, child) => GstNotice(child: child!),
          home: screen),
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
    billingScreensOpen.value = 0;
    await t.pump(const Duration(seconds: 40));
  }

  Future<void> addSoap(WidgetTester t) async {
    await t.tap(find.text('Soap').first);
    await beat(t);
    await t.tap(find.textContaining('Add to basket'));
    await beat(t);
  }

  Future<void> openCheckout(WidgetTester t) async {
    await t.tap(find.bySemanticsLabel(RegExp('^Checkout, 1 item')));
    await beat(t, 10);
  }

  /// The total on the sheet, which is drawn one figure at a time.
  String? total(WidgetTester t) {
    final drawn = t.widgetList<RichText>(find.descendant(of: find.byType(BottomSheet), matching: find.byType(RichText)))
        .map((w) => w.text.toPlainText()).join();
    return RegExp(r'Grand Total₹([\d.,]+)').firstMatch(drawn)?[1];
  }

  /// Slides, and returns the total of the bill that was saved.
  Future<num> save(WidgetTester t) async {
    unawaited(Future.sync(t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed));
    await beat(t, 20);
    final sent = await (db.select(db.syncMutations)..where((m) => m.rpcName.equals('process_sale'))).get();
    return (jsonDecode(sent.single.payload) as Map)['p_total_amount'] as num;
  }

  for (final (speed, seconds) in [('1 s', 1), ('3 s', 3), ('8 s', 8), ('no internet', null)]) {
    for (final (mode, want) in [('INCLUSIVE', 100), ('EXCLUSIVE', 118), ('NONE', 100)]) {
      testWidgets('$mode shop, $speed: the untouched sheet shows what is saved', (t) async {
        final row = {'name': 'Shop', 'tax_mode': mode};
        await start(t, const AddSaleScreen(), saved: row, server: row, seconds: seconds);
        await beat(t);
        await addSoap(t);
        await openCheckout(t);
        await beat(t, 150); // whatever is still being read lands under the open sheet
        final shown = total(t);
        expect((shown, await save(t)), ('$want.00', want));
        expect(find.textContaining('GST setting'), findsNothing);
        await stop(t);
      });
    }
  }

  // The app's first read failed, and the copy on the phone is out of date.
  group('after a failed start', () {
    const old = {'name': 'Shop', 'tax_mode': 'EXCLUSIVE'}, now = {'name': 'Shop', 'tax_mode': 'INCLUSIVE'};
    const line = 'GST setting may have changed. Check before billing.';
    late bool down;
    Future<void> noInternet() async {
      if (down) throw Exception('Failed host lookup');
    }
    Future<void> noAnswer() async {
      if (down) await Completer<void>().future.timeout(const Duration(seconds: 8));
    }
    setUp(() => down = true);

    testWidgets('no internet, then it returns before the first bill: read again, the new mode', (t) async {
      await start(t, const AddSaleScreen(), saved: old, server: now, seconds: 0, net: noInternet);
      await beat(t);
      // Offline a saved copy is all there can be: nothing is said, nothing asked.
      expect(find.text(line), findsNothing);
      final before = asked;
      await t.pump(const Duration(minutes: 5));
      expect(asked, before);
      down = false;
      connection.add(ConnectivityResult.mobile);
      await beat(t);
      expect(asked, before + 2);
      await addSoap(t);
      await openCheckout(t);
      final shown = total(t);
      expect((shown, await save(t)), ('100.00', 100));
      expect(find.text(line), findsNothing);
      expect(asked, before + 2); // a read that worked is not repeated
      await stop(t);
    });

    testWidgets('no answer in 8 seconds: said, and read again when New sale opens', (t) async {
      await start(
          t,
          Builder(builder: (context) => TextButton(
              onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const AddSaleScreen())),
              child: const Text('new sale'))),
          saved: old, server: now, seconds: 0, net: noAnswer, online: true);
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(seconds: 1));
      }
      expect(find.text(line), findsOneWidget);
      final before = asked;
      await t.pump(const Duration(minutes: 10));
      expect(asked, before);
      down = false;
      await t.tap(find.text('new sale'));
      await beat(t, 15);
      expect(asked, before + 2);
      expect(find.text(line), findsNothing);
      await addSoap(t);
      await openCheckout(t);
      final shown = total(t);
      expect((shown, await save(t)), ('100.00', 100));
      await stop(t);
    });

    // The read can only be tried again when the checkout opens, so it lands
    // under the open sheet. The line going away redraws the sheet.
    testWidgets('the checkout opens on the old mode: said, read again, and the sheet follows', (t) async {
      await start(t, const AddSaleScreen(), saved: old, server: now, seconds: 1, net: noInternet, online: true);
      await beat(t);
      await addSoap(t);
      await beat(t, 40);
      expect(find.text(line), findsOneWidget);
      down = false;
      await openCheckout(t);
      expect((total(t), find.text(line).evaluate().length), ('118.00', 1));
      await beat(t, 20);
      expect(find.text(line), findsNothing);
      final shown = total(t);
      expect((shown, await save(t)), ('100.00', 100));
      await stop(t);
    });

    testWidgets('a healthy start asks twice, and never again: idle, screens, sheets, connection changes', (t) async {
      down = false;
      await start(t, const AddSaleScreen(), saved: old, server: now, seconds: 0, net: noInternet, online: true);
      await beat(t);
      expect(asked, 2);
      connection.add(ConnectivityResult.none);
      await beat(t);
      connection.add(ConnectivityResult.wifi);
      await beat(t);
      await addSoap(t);
      await openCheckout(t);
      await t.pump(const Duration(hours: 1));
      expect((asked, find.text(line).evaluate().length), (2, 0));
      await stop(t);
    });
  });

  // Nothing else on screen changes when the mode lands: no top inset, so the
  // line cannot redraw the sheet by going away, or no line at all.
  group('the mode lands under an open checkout that nobody touches', () {
    for (final (name, from, to, online) in [
      ('saved copy out of date, line shown', 'EXCLUSIVE', 'INCLUSIVE', true),
      ('saved copy out of date, no line', 'EXCLUSIVE', 'INCLUSIVE', false),
      ('the other way', 'NONE', 'EXCLUSIVE', false),
      ('no saved copy', null, 'INCLUSIVE', false),
    ]) {
      testWidgets(name, (t) async {
        var down = online;
        await start(t, const AddSaleScreen(),
            saved: from == null ? null : {'name': 'Shop', 'tax_mode': from}, server: {'name': 'Shop', 'tax_mode': to},
            seconds: 2, online: online, top: 0,
            net: () async => down ? throw Exception('Failed host lookup') : null);
        await beat(t);
        await addSoap(t);
        if (online) await beat(t, 40);
        down = false;
        await openCheckout(t);
        expect(total(t), from == 'NONE' ? '100.00' : '118.00');
        // Watched frame by frame: from the moment New sale has the mode, the
        // sheet shows it (its figures take a moment to roll).
        final shop = ProviderScope.containerOf(t.element(find.byType(AddSaleScreen)), listen: false);
        var frames = 0;
        while (shop.read(tenantProfileProvider).valueOrNull?['tax_mode'] != to) {
          await t.pump(const Duration(milliseconds: 20));
          expect(++frames, lessThan(400));
        }
        await beat(t, 10);
        final shown = total(t), want = to == 'EXCLUSIVE' ? 118 : 100;
        expect((shown, await save(t)), ('$want.00', want));
        await stop(t);
      });
    }

    testWidgets('what was typed on the sheet stays', (t) async {
      await start(t, const AddSaleScreen(), saved: {'name': 'Shop', 'tax_mode': 'EXCLUSIVE'},
          server: {'name': 'Shop', 'tax_mode': 'INCLUSIVE'}, seconds: 4, top: 0);
      await beat(t);
      await addSoap(t);
      await openCheckout(t);
      final box = find.descendant(of: find.byType(BottomSheet), matching: find.byType(TextField)).first;
      await t.enterText(box, '10');
      await beat(t, 100);
      expect(t.widget<TextField>(box).controller!.text, '10');
      expect(total(t), isNot(contains('118')));
      await stop(t);
    });
  });

  // The wrapper alone, with the mode in the test's hand.
  group('drawing again when the mode changes', () {
    final row = StateProvider<Map<String, dynamic>>((_) => {'name': 'Shop', 'tax_mode': 'EXCLUSIVE'});
    late ProviderContainer c;
    late int draws;

    Future<void> show(WidgetTester t, {required int saleScreens, bool beside = false}) async {
      SharedPreferences.setMockInitialValues({});
      draws = 0;
      billingScreensOpen.value = saleScreens;
      addTearDown(() => billingScreensOpen.value = 0);
      c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => null),
        connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
        tenantProfileProvider.overrideWith((ref) => ref.watch(row)),
      ]);
      addTearDown(c.dispose);
      final app = UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          builder: (_, child) => GstNotice(child: child!),
          home: Builder(builder: (_) {
            draws++;
            return Text('${c.read(row)['tax_mode']}');
          }),
        ),
      );
      await t.pumpWidget(!beside
          ? app
          // The one higher up is built first, and passes the news on.
          : Stack(textDirection: TextDirection.ltr, children: [
              UncontrolledProviderScope(container: c, child: const SizedBox()),
              SizedBox(child: app),
            ]));
      await beat(t);
      // The first mode it is told.
      c.read(row.notifier).state = {'name': 'Shop', 'tax_mode': 'NONE'};
      await beat(t);
      draws = 0;
    }

    testWidgets('once for each change while New sale is open, and not for the same mode', (t) async {
      await show(t, saleScreens: 1);
      c.read(row.notifier).state = {'name': 'Shop', 'tax_mode': 'INCLUSIVE'};
      await beat(t);
      expect((draws, find.text('INCLUSIVE').evaluate().length), (1, 1));
      c.read(row.notifier).state = {'name': 'New name', 'tax_mode': 'INCLUSIVE'};
      await beat(t);
      expect(draws, 1);
    });

    testWidgets('not while New sale is closed', (t) async {
      await show(t, saleScreens: 0);
      c.read(row.notifier).state = {'name': 'Shop', 'tax_mode': 'INCLUSIVE'};
      await beat(t);
      expect(draws, 0);
    });

    // Marking the screens below for drawing is refused then, and the old mode
    // would stay on show.
    testWidgets('a mode told while another part of the screen is being built is drawn too', (t) async {
      await show(t, saleScreens: 1, beside: true);
      c.read(row.notifier).state = {'name': 'Shop', 'tax_mode': 'INCLUSIVE'};
      await beat(t);
      expect(t.takeException(), isNull);
      expect((draws, find.text('INCLUSIVE').evaluate().length), (1, 1));
    });
  });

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
