// A payment taken from a client whose answer was lost, and what the next press is.
//
// The stand-in server saves the payment and then loses the reply, and counts one
// number once, as settle_client_payment does. The number used to live in the open
// screen's memory: closing the screen, another client in between, a changed amount
// or midnight made the next press a second payment, and a real second payment of
// the same amount was taken for the first. Now the number is kept on the phone by
// client and the person says which payment it is.
//
// The real screens and sync service; only the network is faked.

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
import 'package:mobile_app/core/database/offline_sales_ui.dart' show syncOnlineProvider;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:mobile_app/features/cash_collection/data/open_collections.dart';
import 'package:mobile_app/features/cash_collection/presentation/cash_collection_screen.dart';
import 'package:mobile_app/features/cash_collection/presentation/providers/cash_collection_provider.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_settlement_screen.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart' show invoicesProvider;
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

/// The books, and how the server answers. One number is counted once.
class _Books {
  final rows = <String, Map<String, dynamic>>{};
  final sent = <Map<String, dynamic>>[];

  /// Saves, then the reply is lost: this many times.
  int lose = 1;
  bool saves = true;
  PostgrestException? refuse;

  dynamic settle(Map<String, dynamic> p) {
    sent.add(p);
    if (refuse != null) throw refuse!;
    final id = p['p_id'] as String;
    final dup = rows.containsKey(id);
    if (saves) rows[id] ??= p;
    if (lose > 0) {
      lose--;
      throw const PostgrestException(message: 'connection failure', code: '08007');
    }
    return dup
        ? {'duplicate': true, 'payment_id': id}
        : {'payment_id': id, 'cash_sale_portion': 0, 'payment_row_amount': p['p_amount']};
  }
}

late _Books books;

class _Net extends FakeSyncTransport {
  _Net() : super(online: true);
  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async =>
      name == 'settle_client_payment' ? books.settle(params) : super.rpc(name, params);
}

http.Response _json(http.Request r, Object? body, [int status = 200]) => http.Response(
    jsonEncode(body), status, request: r, headers: {'content-type': 'application/json'});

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
      httpClient: MockClient((r) async {
        if (r.url.path.endsWith('/rpc/settle_client_payment')) {
          try {
            return _json(r, books.settle(jsonDecode(r.body) as Map<String, dynamic>));
          } on PostgrestException catch (e) {
            return _json(r, {'message': e.message, 'code': e.code}, 400);
          }
        }
        if (r.url.path.endsWith('/clients')) {
          return _json(r, [{'id': 'C1', 'name': 'Ramesh', 'phone': '9', 'outstanding_balance': 500}]);
        }
        return _json(r, {'message': 'down'}, 500);
      }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
    // A sale needs a signed-in user.
    String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
    await Supabase.instance.client.auth.recoverSession(jsonEncode({
      'access_token': '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part({'sub': 'U1', 'exp': 4102444800})}.sig',
      'token_type': 'bearer',
      'refresh_token': 'r',
      'user': {'id': 'U1', 'app_metadata': {}, 'user_metadata': {}, 'aud': 'authenticated', 'created_at': '2026-01-01T00:00:00Z'},
    }));
  });

  Future<void> pumps(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.tap(f);
    await pumps(t);
  }

  Future<void> slide(WidgetTester t) async {
    t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
    await pumps(t);
  }

  Future<void> run(WidgetTester t, Widget Function() screen,
      Future<void> Function(Future<void> Function({bool restart}) reopen) steps) async {
    books = _Books();
    SharedPreferences.setMockInitialValues({});
    PendingBillPayments.instance.forgetMemory();
    ErrorReporter.instance = ErrorReporter(
        store: MemoryErrorQueueStore(), sink: (_) async => throw Exception('kept on the phone'));
    t.view.physicalSize = const Size(900, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    final svc = SyncService(db, transport: _Net(), autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
            tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      syncOnlineProvider.overrideWith((ref) => Stream.value(true)),
      clientSalesProvider.overrideWith((ref, id) async => const []),
      invoicesProvider.overrideWith((ref) async => const []),
      recentSalesProvider.overrideWith((ref) async => const []),
      productsProvider.overrideWith((ref) async => const [
            Product(id: 'P', tenantId: tenant, name: 'Soap', costPrice: 0, sellingPrice: 40, stock: 100, taxRate: 0, cessRate: 0),
          ]),
      tenantProfileProvider.overrideWith((ref) async => {'tax_mode': 'NONE'}),
      posStoresProvider.overrideWith((ref) async => const []),
      topSellingQtyProvider.overrideWith((ref) async => const {}),
      collectableClientsProvider.overrideWith((ref) async => const [
            CollectableClient(id: 'C1', name: 'Ramesh', outstandingBalance: 500),
            CollectableClient(id: 'C2', name: 'Suma', outstandingBalance: 300),
          ]),
    ]);
    Future<void> open() async {
      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: Consumer(builder: (context, ref, _) {
          ref.watch(tenantContextProvider);
          ref.watch(tenantProfileProvider);
          return MaterialApp(home: screen());
        }),
      ));
      await pumps(t);
    }

    await open();
    await steps(({bool restart = false}) async {
      await t.pumpWidget(const SizedBox());
      await pumps(t);
      if (restart) PendingBillPayments.instance.forgetMemory();
      await open();
    });
    await t.pumpWidget(const SizedBox());
    c.dispose();
    svc.dispose();
    await t.pump(const Duration(seconds: 10));
  }

  Finder choice(String which) => find.byKey(Key('open-payment-$which'));

  // One test for every case: the app version is read once per run and kept, and
  // a second test's clock would wait for the first one's for ever.
  testWidgets('a payment with no answer is asked about, never guessed', (t) async {
    Future<void> record() async {
      await tap(t, find.text('Record payment'));
      await slide(t);
    }

    Future<void> gotIt() => tap(t, find.text('Got it').last);
    Future<List<PendingBillPayment>> open() => openCollections(tenant, 'C1');

    Future<void> midnight() async {
      final prefs = await SharedPreferences.getInstance();
      final list = jsonDecode(prefs.getString('pending_bill_payments_v1')!) as List;
      for (final p in list) {
        (p as Map)['date'] = '2026-01-31';
      }
      await prefs.setString('pending_bill_payments_v1', jsonEncode(list));
      PendingBillPayments.instance.forgetMemory();
    }

    // The reply is lost, then [between], then Record payment and [says].
    for (final (name, between, says, inBooks) in <(String, Future<void> Function(Future<void> Function({bool restart})), String, int)>[
      ('again at once', (_) async {}, 'same', 1),
      ('after midnight', (_) => midnight(), 'same', 1),
      ('another client in between', (_) async {
        await tap(t, find.text('Skip'));
        await record();
        await tap(t, find.text('Next client').hitTestable().evaluate().isEmpty
            ? find.text('Ramesh').first
            : find.text('Next client'));
      }, 'same', 2),
      ('amount changed and changed back', (_) async {
        await t.enterText(find.byType(TextField).first, '200');
        await pumps(t);
        await t.enterText(find.byType(TextField).first, '500');
        await pumps(t);
      }, 'same', 1),
      ('screen closed and opened', (reopen) => reopen(), 'same', 1),
      ('app started again', (reopen) => reopen(restart: true), 'same', 1),
      ('a real second payment', (_) async {}, 'another', 2),
      ('a real second payment, app started again', (reopen) => reopen(restart: true), 'another', 2),
    ]) {
      await run(t, () => const CashCollectionScreen(), (reopen) async {
        await record();
        expect(books.rows, hasLength(1), reason: name);
        await gotIt();
        final first = books.sent.single;
        await between(reopen);
        // Said on a card that stays, with both choices.
        expect(find.textContaining('the reply did not come back'), findsOneWidget, reason: name);
        await t.pump(const Duration(seconds: 30));
        await pumps(t);
        expect(find.textContaining('the reply did not come back'), findsOneWidget, reason: name);
        final before = books.sent.length;
        await tap(t, find.text('Record payment'));
        // Asked first: nothing has gone.
        expect(books.sent, hasLength(before), reason: name);
        expect(choice('same'), findsNWidgets(2), reason: name);
        await tap(t, choice(says).last);
        if (says == 'another') {
          await slide(t);
          expect(books.sent.last['p_id'], isNot(first['p_id']), reason: name);
          expect(await open(), hasLength(1), reason: '$name: the first is still open');
        } else {
          expect(books.sent.last['p_id'], first['p_id'], reason: name);
          expect(books.sent.last['p_amount'], first['p_amount'], reason: name);
          expect(books.sent.last['p_date'], name == 'after midnight' ? '2026-01-31' : first['p_date'], reason: name);
          // On a card that stays, not a snackbar.
          await t.pump(const Duration(seconds: 30));
          await pumps(t);
          expect(find.textContaining('Already recorded'), findsOneWidget, reason: name);
          expect(find.byType(SnackBar), findsNothing, reason: name);
          expect(await open(), isEmpty, reason: name);
          await gotIt();
        }
        expect(books.rows, hasLength(inBooks), reason: name);
      });
    }

    // The question closed without an answer: nothing is sent.
    await run(t, () => const CashCollectionScreen(), (_) async {
      await record();
      await gotIt();
      await tap(t, find.text('Record payment'));
      await t.binding.handlePopRoute();
      await pumps(t);
      expect(books.sent, hasLength(1));
      expect(await open(), hasLength(1));
    });

    // A different amount on the screen: "Same payment" sends the first one, and
    // the round stays here, for the other money is not recorded.
    await run(t, () => const CashCollectionScreen(), (_) async {
      await record();
      await gotIt();
      await t.enterText(find.byType(TextField).first, '200');
      await pumps(t);
      await tap(t, choice('same'));
      expect(books.sent.last['p_amount'], 500);
      expect(books.rows, hasLength(1));
      await gotIt();
      expect(find.text('Record payment'), findsOneWidget);
      expect(find.text('Ramesh'), findsWidgets);
    });

    // Lost before it was saved: "Same payment" records it, once.
    await run(t, () => const CashCollectionScreen(), (_) async {
      books.saves = false;
      await record();
      await gotIt();
      books.saves = true;
      await tap(t, choice('same'));
      expect(books.rows, hasLength(1));
      expect(find.textContaining('Already recorded'), findsNothing);
      expect(await open(), isEmpty);
    });

    // The reply is lost again: the number stays.
    await run(t, () => const CashCollectionScreen(), (_) async {
      books.lose = 2;
      await record();
      await gotIt();
      await tap(t, choice('same'));
      await gotIt();
      expect(await open(), hasLength(1));
      await tap(t, choice('same'));
      expect(books.sent.map((p) => p['p_id']).toSet(), hasLength(1));
      expect(books.rows, hasLength(1));
      await gotIt();
    });

    // Refused at once: nothing is open. Refused when sent again: the first try is
    // not in the books, so nothing is open either; "Access denied" proves nothing.
    await run(t, () => const CashCollectionScreen(), (_) async {
      books.refuse = const PostgrestException(message: 'closed day', code: 'P0001');
      await record();
      expect(await open(), isEmpty);
      await gotIt();
      books.refuse = null;
      books.saves = false;
      await record();
      await gotIt();
      books.refuse = const PostgrestException(message: 'Access denied', code: '42501');
      await tap(t, choice('same'));
      expect(await open(), hasLength(1));
      expect(find.textContaining('Nothing was added'), findsNothing);
      await gotIt();
      books.refuse = const PostgrestException(message: 'closed day', code: 'P0001');
      await tap(t, choice('same'));
      expect(await open(), isEmpty);
      expect(books.rows, isEmpty);
      await gotIt();
    });

    // The Collect Payment page: the same number, and a payment begun on the
    // round is known here too.
    for (final says in ['same', 'another']) {
      await run(t, () => ClientSettlementScreen(client: Client(id: 'C1', name: 'Ramesh')), (reopen) async {
        Future<void> pay() async {
          await t.enterText(find.byType(TextField).first, '500');
          await pumps(t);
          await slide(t);
        }

        await pay();
        expect(books.rows, hasLength(1));
        await reopen(restart: true);
        expect(find.textContaining('the reply did not come back'), findsOneWidget);
        await pay();
        expect(books.sent, hasLength(1));
        await tap(t, choice(says).last);
        expect(books.rows, hasLength(says == 'same' ? 1 : 2));
        if (says == 'same') {
          expect(find.textContaining('Already recorded'), findsOneWidget);
          await gotIt();
          expect(await open(), isEmpty);
        }
      });
    }

    // Collect now on the sheet after a sale: the same number too.
    for (final says in ['same', 'another']) {
      await run(t, () => const AddSaleScreen(), (reopen) async {
        Future<void> sellAndCollect() async {
          await tap(t, find.bySemanticsLabel(RegExp('^Customer: ')));
          await tap(t, find.text('Ramesh').last);
          await tap(t, find.text('Soap'));
          await tap(t, find.textContaining('Add to basket'));
          await tap(t, find.bySemanticsLabel(RegExp('^Checkout,')));
          await slide(t);
          await t.pump(const Duration(seconds: 5));
          await tap(t, find.text('Collect'));
          await tap(t, find.text('Confirm'));
        }

        await sellAndCollect();
        expect(books.rows, hasLength(1));
        await gotIt();
        await reopen(restart: true);
        await sellAndCollect();
        expect(books.sent, hasLength(1), reason: 'asked first');
        await tap(t, choice(says));
        expect(books.rows, hasLength(says == 'same' ? 1 : 2));
        if (says == 'same') {
          expect(find.textContaining('Already recorded'), findsOneWidget);
          await gotIt();
          expect(await open(), isEmpty);
        }
        await t.pump(const Duration(seconds: 5));
      });
    }
  });
}
