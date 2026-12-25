// A payment on Cash Collection that fails is said on a card that stays until it is
// closed, with a reference; the server's own words go to the error log under it.
// "Not saved" only when the server refused; when it may be in, the card says to look
// at the client's payments first. It used to be a snackbar with the raw error.
//
// The real screen and sync service; only the network is faked.

import 'dart:convert';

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
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:mobile_app/features/cash_collection/presentation/cash_collection_screen.dart';
import 'package:mobile_app/features/cash_collection/presentation/providers/cash_collection_provider.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const tenant = 'T1';

/// Answers settle_client_payment with [answer]: an error is thrown.
class _Answers extends FakeSyncTransport {
  final Object answer;
  final ids = <String>[];
  _Answers(this.answer) : super(online: true);

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    if (name != 'settle_client_payment') return super.rpc(name, params);
    ids.add(params['p_id'] as String);
    if (answer is Map) return answer;
    throw answer;
  }
}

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
      httpClient: MockClient((r) async => http.Response('{"message":"down"}', 500,
          request: r, headers: {'content-type': 'application/json'})),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  late MemoryErrorQueueStore log;

  Future<void> collect(WidgetTester t, Object answer,
      Future<void> Function(_Answers net, Future<void> Function() press) check) async {
    log = MemoryErrorQueueStore();
    SharedPreferences.setMockInitialValues({});
    PendingBillPayments.instance.forgetMemory();
    ErrorReporter.instance = ErrorReporter(
        store: log, sink: (_) async => throw Exception('kept on the phone'));
    final net = _Answers(answer);
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    final svc = SyncService(db, transport: net, autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
            tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      collectableClientsProvider.overrideWith((ref) async => const [
            CollectableClient(id: 'C1', name: 'Ramesh', outstandingBalance: 500),
            CollectableClient(id: 'C2', name: 'Suma', outstandingBalance: 300),
          ]),
    ]);

    Future<void> pumps() async {
      for (var i = 0; i < 12; i++) {
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> press() async {
      await t.tap(find.text('Record payment'));
      await pumps();
      t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
      await pumps();
    }

    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: Consumer(builder: (context, ref, _) {
        ref.watch(tenantContextProvider);
        return const MaterialApp(home: CashCollectionScreen());
      }),
    ));
    await pumps();
    await press();
    // Well past any snackbar: whatever is said must still be there.
    await t.pump(const Duration(seconds: 30));
    await pumps();
    expect(find.byType(SnackBar), findsNothing);
    await check(net, press);

    await t.pumpWidget(const SizedBox());
    c.dispose();
    svc.dispose();
    await t.pump(const Duration(seconds: 10));
  }

  Map<String, dynamic> logged() {
    final row = jsonDecode(log.rows.single) as Map<String, dynamic>;
    expect(row['action'], 'Record payment');
    expect(row['tenant_id'], tenant);
    return row;
  }

  Future<void> gotIt(WidgetTester t) async {
    await t.tap(find.text('Got it'));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  // One test for every case: the app version is read once per run and kept, and
  // a second test's clock would wait for the first one's for ever.
  testWidgets('a payment that failed is said on a card until it is closed', (t) async {
    // Refused: nothing saved, and the server's reason.
    await collect(t, const PostgrestException(message: 'closed day 2026-03-10', code: 'P0001'),
        (net, press) async {
      expect(find.text('Not saved'), findsOneWidget);
      expect(find.textContaining('closed day 2026-03-10. Nothing was added to the books'), findsOneWidget);
      expect(logged()['outcome'], 'NOT_SAVED');
      // Still on this client, with the amount.
      expect(find.text('Ramesh'), findsWidgets);
      expect(find.text('Try again'), findsNothing);
      await gotIt(t);
      expect(find.byKey(const Key('bl-error-card')), findsNothing);
      expect(find.textContaining('0 collected'), findsOneWidget);
    });

    // It may be in: look first, and nothing is sent again by itself.
    for (final e in <Object>[
      const PostgrestException(message: '', code: '404'),
      const PostgrestException(message: 'connection failure', code: '08007'),
    ]) {
      await collect(t, e, (net, press) async {
        // The answer to this press, and the card that stays under it.
        expect(find.text('May have saved'), findsNWidgets(2), reason: '$e');
        expect(find.textContaining("may already be in the books. Check Ramesh's payments before trying again"),
            findsOneWidget, reason: '$e');
        expect(find.textContaining('Not saved'), findsNothing);
        expect(find.text('Try again'), findsNothing);
        expect(logged()['outcome'], 'MAY_HAVE_SAVED');
        expect(net.ids, hasLength(1));
        await gotIt(t);
        // The person says it is the same payment: the same number, so the server can tell.
        await t.tap(find.byKey(const Key('open-payment-same')));
        for (var i = 0; i < 12; i++) {
          await t.pump(const Duration(milliseconds: 200));
        }
        expect(net.ids, hasLength(2));
        expect(net.ids.toSet(), hasLength(1));
      });
    }

    // Another payment has this number: not recorded, and the next press gets its own.
    await collect(t, const {'duplicate': true}, (net, press) async {
      expect(find.text('Not saved'), findsOneWidget);
      expect(find.textContaining('did not save this one. Nothing was added'), findsOneWidget);
      expect(logged()['outcome'], 'NOT_SAVED');
      await gotIt(t);
      await press();
      expect(net.ids.toSet(), hasLength(2));
    });
  });
}
