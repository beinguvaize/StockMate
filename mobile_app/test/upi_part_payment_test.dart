// A UPI bill with "Amount received" typed ends as the same cash bill does: the
// QR asks for what is paid now, only that is saved as paid, once, and the rest
// stays due. Real New sale screen; the server is the fake one, which keeps what
// it was sent. process_sale works out the paid figure and the status from
// p_paid_amount, so a second write of either would be a second figure.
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
import 'package:mobile_app/core/design/bl_widgets.dart' show BlSlide;
import 'package:mobile_app/core/sync/sync_modes.dart' show SendBillsMode;
import 'package:mobile_app/core/widgets/upi_qr_sheet.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const items = [
  {'id': 'P1', 'tenant_id': 'T1', 'name': 'Soap', 'sku': 'S-1', 'sellingPrice': 99.99, 'stock': 100, 'taxRate': 18},
  {'id': 'P2', 'tenant_id': 'T1', 'name': 'Rice', 'sku': 'R-1', 'sellingPrice': 33.35, 'stock': 100, 'taxRate': 5},
];

/// Saves the sale, but the answer is lost and the line stays down.
class LostAnswer extends FakeSyncTransport {
  LostAnswer() : super(online: true);
  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    if (name != 'process_sale' || recorded.isNotEmpty) return super.rpc(name, params);
    commitThenTimeout.add('${params['p_id']}');
    try {
      return await super.rpc(name, params);
    } finally {
      goOffline();
    }
  }
}

/// A server that takes the sale and then loses or refuses one later step.
class OddServer extends FakeSyncTransport {
  OddServer() : super(online: true);
  bool loseVoid = false, refuseVoid = false, refuseUpdate = false, refuseConfirm = false;

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) {
    if (name == 'confirm_upi_sale' && params['p_id'] != '' && refuseConfirm) throw const PostgrestException(message: 'Access denied', code: '42501');
    if (name == 'void_sale' && loseVoid) throw TimeoutException('no answer');
    if (name == 'void_sale' && refuseVoid) throw const PostgrestException(message: 'Access denied', code: 'P0001');
    return super.rpc(name, params);
  }

  @override
  Future<void> update(String table, String id, Map<String, dynamic> fields) {
    if (refuseUpdate) throw const PostgrestException(message: 'Access denied', code: '42501');
    return super.update(table, id, fields);
  }
}

/// Answers each try of the sale as told: 'lost' saves it and loses the answer,
/// 'open' loses the answer while the server is still at it ([commit] saves it
/// later), 'refused' is the clash with a try that is still open. After the last
/// one, saved. void_sale and the amount know only a bill that is saved.
class ScriptedServer extends FakeSyncTransport {
  ScriptedServer(this.tries) : super(online: true);
  final List<String> tries;
  bool dropAfterFirst = false; // the line goes down with the first answer
  Map<String, dynamic>? _open;
  void commit() => recorded['${_open!['p_id']}'] = _open!;

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    if (!online) return super.rpc(name, params);
    final id = '${params['p_id']}';
    if (name == 'void_sale' && !recorded.containsKey(id)) {
      calls.add('void_sale:$id');
      throw PostgrestException(message: 'Sale $id not found', code: 'P0001');
    }
    if (name != 'process_sale' || tries.isEmpty) return super.rpc(name, params);
    switch (tries.removeAt(0)) {
      case 'lost':
        commitThenTimeout.add(id);
        try {
          return await super.rpc(name, params);
        } finally {
          if (dropAfterFirst) goOffline();
        }
      case 'open':
        calls.add('process_sale:$id');
        _open = Map.of(params);
        throw TimeoutException('no answer');
      default:
        calls.add('process_sale:$id');
        throw const PostgrestException(
            message: 'duplicate key value violates unique constraint "orders_pkey"', code: '23505');
    }
  }
}

const notSent = 'We could not confirm this bill. Check Sales when you are online: if it is there, cancel it.';
const taken = 'The server already has an entry with this number.';

/// Saves the sale, and the answer is lost the first time.
class LostOnce extends FakeSyncTransport {
  LostOnce() : super(online: true);
  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) {
    if (name == 'process_sale' && recorded.isEmpty) commitThenTimeout.add('${params['p_id']}');
    return super.rpc(name, params);
  }
}

/// The client's limit has no room for the whole bill, only for what is left.
class OverLimit extends FakeSyncTransport {
  OverLimit() : super(online: true);
  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) {
    if (name == 'process_sale' && params['p_paid_amount'] == null) {
      throw const PostgrestException(message: 'CREDIT_LIMIT_EXCEEDED: over the limit', code: '23514');
    }
    return super.rpc(name, params);
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async => http.Response('{"message":"down"}', 500,
          request: r, headers: {'content-type': 'application/json'})),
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

  Future<void> beat(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  /// Rings Soap and Rice, 33.34 off, EXCLUSIVE: a bill of 114.7487, shown and
  /// saved by the server as 114.75. [free] takes everything off instead.
  Future<(AppDatabase, FakeSyncTransport, SyncService, Future<void> Function())> ring(
      WidgetTester t, {required bool online, required String typed, bool free = false, String? upiId = 'shop@upi', FakeSyncTransport? net}) async {
    SharedPreferences.setMockInitialValues({});
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final db = AppDatabase.connect(NativeDatabase.memory());
    for (final p in items) {
      await db.into(db.products).insert(productFromServer(p));
    }
    net ??= FakeSyncTransport(online: online);
    final svc = SyncService(db, transport: net, autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
            tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(online ? ConnectivityResult.wifi : ConnectivityResult.none)),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      tenantProfileProvider.overrideWith((ref) async =>
          {'tenant_id': 'T1', 'name': 'Shop', 'businessName': 'Shop', 'tax_mode': 'EXCLUSIVE', 'upi_id': upiId}),
      posStoresProvider.overrideWith((ref) async => const []),
      topSellingQtyProvider.overrideWith((ref) async => const {}),
      productsRealtimeSubscriberProvider.overrideWith((ref) {}),
    ]);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: AddSaleScreen())));
    await beat(t);
    for (final name in ['Soap', 'Rice']) {
      await t.tap(find.text(name).first);
      await beat(t);
      await t.tap(find.textContaining('Add to basket'));
      await beat(t);
    }
    await t.tap(find.bySemanticsLabel(RegExp('^Checkout, 2 item')));
    await beat(t);
    final boxes = find.descendant(of: find.byType(BottomSheet), matching: find.byType(TextField));
    if (typed.isNotEmpty) await t.enterText(boxes.at(0), typed);
    if (free) await t.tap(find.bySemanticsLabel('Discount in percent'));
    await t.enterText(boxes.at(1), free ? '100' : '33.34');
    await beat(t);
    return (db, net, svc, () async {
      await t.pumpWidget(const SizedBox());
      c.dispose();
      svc.dispose();
      await t.pump(const Duration(seconds: 40));
    });
  }

  String? asked(WidgetTester t) {
    final qr = find.byType(UpiQrSheet);
    return qr.evaluate().isEmpty ? null : t.widget<UpiQrSheet>(qr).amount.toStringAsFixed(2);
  }

  Future<String?> pickUpi(WidgetTester t) async {
    await t.tap(find.bySemanticsLabel(RegExp('^UPI')));
    await beat(t);
    final amount = asked(t);
    if (amount != null) {
      Navigator.of(t.element(find.byType(UpiQrSheet))).pop();
      await beat(t);
    }
    return amount;
  }

  Future<void> slide(WidgetTester t) async {
    unawaited(Future.sync(t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed));
    await beat(t, 20);
  }

  Future<List<SyncMutation>> owed(AppDatabase db) =>
      (db.select(db.syncMutations)..where((m) => m.status.equals('PENDING'))).get();

  // typed, what both QRs ask (null: no QR), the paid figure sent, the status a
  // waiting bill shows, amount_received
  for (final (typed, ask, paid, status, received) in <(String, String?, num, String, num)>[
    ('40', '40.00', 40, 'PARTIAL', 40),
    ('40.126', '40.13', 40.13, 'PARTIAL', 40.13),
    ('114.74', '114.74', 114.74, 'PARTIAL', 114.74),
    ('0', null, 0, 'UNPAID', 0),
    // The bill as shown, or more: the QR asks for the bill.
    ('114.75', '114.75', 114.75, 'PAID', 114.75),
    ('500', '114.75', 500, 'PAID', 500),
  ]) {
    for (final online in [true, false]) {
      testWidgets('${online ? 'online' : 'offline'}, "$typed" received on 114.75', (t) async {
        final (db, net, svc, close) = await ring(t, online: online, typed: typed);
        expect(await pickUpi(t), ask, reason: 'the preview');
        await slide(t);
        expect(asked(t), ask, reason: 'after the sale');
        if (ask != null) {
          await t.tap(find.text('Payment received'));
          await beat(t, 20);
        }

        if (!online) {
          final jobs = await owed(db);
          final sale = jsonDecode(jobs.first.payload) as Map;
          expect((sale['p_payment_status'], (sale['p_paid_amount'] as num).toStringAsFixed(2)),
              (status, (paid > 114.75 ? 114.75 : paid).toStringAsFixed(2)), reason: 'the waiting bill');
          net.goOnline();
          await svc.sync(force: true);
          await beat(t);
        }
        // The server had the sale once with the paid figure, and nothing after
        // it but what was handed over.
        final sale = net.recorded.values.single;
        expect((sale['p_total_amount'] as num).toStringAsFixed(2), '114.75');
        expect((sale['p_paid_amount'] as num).toStringAsFixed(2),
            (!online && paid > 114.75 ? 114.75 : paid).toStringAsFixed(2));
        expect(net.saleFields.values.single, {'amount_received': received});
        expect(net.calls, ['process_sale:${sale['p_id']}', 'update:${sale['p_id']}']);
        await close();
      });
    }
  }

  for (final online in [true, false]) {
    testWidgets('${online ? 'online' : 'offline'}, a bill of 0: no QR, paid', (t) async {
      final (_, net, svc, close) = await ring(t, online: online, typed: '', free: true);
      expect(await pickUpi(t), isNull);
      await slide(t);
      expect(asked(t), isNull);
      net.goOnline();
      await svc.sync(force: true);
      await beat(t);
      final last = {...net.recorded.values.single, ...?net.saleFields.values.firstOrNull};
      expect(last['paymentStatus'] ?? last['p_payment_status'], 'PAID');
      expect(net.calls.where((c) => c.startsWith('void')), isEmpty);
      await close();
    });

    testWidgets('${online ? 'online' : 'offline'}, 40 received, then Mark failed: the bill does not count', (t) async {
      final (db, net, _, close) = await ring(t, online: online, typed: '40');
      await pickUpi(t);
      await slide(t);
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      if (online) {
        // The server put the 40 in the cash book with the sale and void_sale
        // leaves it there, so it is taken back first.
        expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'update', 'void_sale']);
        expect(net.saleFields.values.single, {'paymentStatus': 'PENDING', 'paidAmount': 0});
      } else {
        expect(await owed(db), isEmpty);
        expect(net.calls, isEmpty);
      }
      expect(find.text('Bill cancelled'), online ? findsOneWidget : findsNothing);
      expect(find.text(notSent), online ? findsNothing : findsOneWidget);
      expect(find.text('Sale recorded!'), findsNothing);
      await close();
    });
  }

  testWidgets('Mark failed, more than the bill typed: taken back too', (t) async {
    final (_, net, _, close) = await ring(t, online: true, typed: '500');
    await pickUpi(t);
    await slide(t);
    await t.tap(find.text('Mark failed'));
    await beat(t, 20);
    expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'update', 'void_sale']);
    expect(net.saleFields.values.single, {'paymentStatus': 'PENDING', 'paidAmount': 0});
    await close();
  });

  testWidgets('Mark failed, blank: nothing was put in, only the void', (t) async {
    final (_, net, _, close) = await ring(t, online: true, typed: '');
    await pickUpi(t);
    await slide(t);
    await t.tap(find.text('Mark failed'));
    await beat(t, 20);
    expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'void_sale']);
    await close();
  });

  testWidgets('internet lost before Mark failed: both wait, in order, and go once', (t) async {
    final (db, net, svc, close) = await ring(t, online: true, typed: '40');
    await pickUpi(t);
    await slide(t);
    net.goOffline();
    await t.tap(find.text('Mark failed'));
    await beat(t, 20);
    expect(net.calls.map((c) => c.split(':').first), ['process_sale']);
    expect((await owed(db)).map((m) => m.rpcName ?? m.action), ['update', 'void_sale']);
    expect(find.text('Bill not cancelled yet'), findsOneWidget);
    net.goOnline();
    await svc.sync(force: true);
    await svc.sync(force: true);
    await beat(t);
    expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'update', 'void_sale']);
    expect(await owed(db), isEmpty);
    await close();
  });

  // The server answers the sale, then something goes wrong with the cancelling.
  for (final (what, spoil, sent, left, said) in <(String, void Function(OddServer), List<String>, List<String>, String)>[
    ('the second step is lost: it waits, and is sent', (n) => n.loseVoid = true, ['process_sale', 'update'], ['void_sale PENDING'], 'Bill not cancelled yet'),
    ('the second step is refused: kept for Retry, and said', (n) => n.refuseVoid = true, ['process_sale', 'update'], ['void_sale FAILED'], 'Bill not cancelled'),
    ('the first step is refused: the cash book is named', (n) => n.refuseUpdate = true, ['process_sale', 'void_sale'], ['update FAILED'], 'Bill cancelled, check the cash book'),
  ]) {
    testWidgets('Mark failed, $what', (t) async {
      final net = OddServer();
      final (db, _, svc, close) = await ring(t, online: true, typed: '40', net: net);
      await pickUpi(t);
      await slide(t);
      spoil(net);
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      expect(net.calls.map((c) => c.split(':').first), sent);
      final kept = await (db.select(db.syncMutations)..where((m) => m.status.isIn(['PENDING', 'FAILED']))).get();
      expect(kept.map((m) => '${m.rpcName ?? m.action} ${m.status}'), left);
      expect(find.text(said), findsOneWidget);
      expect(find.text('Sale recorded!'), findsNothing);
      net.loseVoid = net.refuseVoid = net.refuseUpdate = false;
      await svc.retryFailed();
      await svc.sync(force: true);
      await beat(t);
      expect(net.calls.map((c) => c.split(':').first).toSet(), {'process_sale', 'update', 'void_sale'});
      expect(net.calls.length, 3);
      await close();
    });
  }

  for (final typed in ['40', '']) {
    for (final killed in [false, true]) {
      testWidgets('"$typed" typed, the sale is saved but its answer lost, line down, Mark failed'
          '${killed ? ', app closed' : ''}: cancelled when the line is back', (t) async {
        final (db, net, svc, close) = await ring(t, online: true, typed: typed, net: LostAnswer());
        await pickUpi(t);
        await slide(t);
        expect(net.recorded.length, 1);
        await t.tap(find.text('Mark failed'));
        await beat(t, 20);
        expect(find.text('Bill not cancelled yet'), findsOneWidget);
        expect((await owed(db)).map((m) => m.rpcName ?? m.action),
            ['process_sale', if (typed.isNotEmpty) 'update', 'void_sale']);
        var now = svc;
        if (killed) {
          svc.dispose();
          now = SyncService(db, transport: net, autoStart: false);
        }
        net.goOnline();
        await now.sync(force: true);
        await now.sync(force: true);
        await beat(t);
        expect(net.calls.map((c) => c.split(':').first),
            ['process_sale', 'process_sale', if (typed.isNotEmpty) 'update', 'void_sale']);
        expect(net.recorded.length, 1);
        expect(await owed(db), isEmpty);
        if (killed) now.dispose();
        await close();
      });
    }

    testWidgets('"$typed" typed, no line from the start, Mark failed: nothing is ever sent', (t) async {
      final (db, net, svc, close) = await ring(t, online: false, typed: typed);
      await pickUpi(t);
      await slide(t);
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      expect(find.text(notSent), findsOneWidget);
      expect(find.text('Bill cancelled'), findsNothing);
      net.goOnline();
      await svc.sync(force: true);
      await beat(t);
      expect(net.calls, isEmpty);
      expect(await owed(db), isEmpty);
      await close();
    });

    testWidgets('"$typed" typed, no line, then a resend whose answer is lost, Mark failed: cancelled later', (t) async {
      final net = LostAnswer()..online = false;
      final (db, _, svc, close) = await ring(t, online: true, typed: typed, net: net);
      await pickUpi(t);
      await slide(t);
      net.goOnline();
      await svc.sync(force: true);
      await beat(t);
      expect(net.recorded.length, 1);
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      expect(find.text('Bill not cancelled yet'), findsOneWidget);
      net.goOnline();
      await svc.sync(force: true);
      await svc.sync(force: true);
      await beat(t);
      expect(net.calls.last, startsWith('void_sale'));
      expect(await owed(db), isEmpty);
      await close();
    });
  }

  // Refused after a try whose answer was lost: the bill may be on the server.
  for (final typed in ['40', '']) {
    final off = [if (typed.isNotEmpty) 'update', 'void_sale'];
    // when the resend is refused, relative to the QR and to "Mark failed"
    for (final when in ['before the QR', 'at the QR', 'at Mark failed', 'batch mode', 'no line at first']) {
      testWidgets('"$typed" typed, saved with its answer lost, resend refused ($when): the server is asked', (t) async {
        final net = ScriptedServer(['lost', 'refused']);
        final (db, _, svc, close) = await ring(t, online: true, typed: typed, net: net);
        if (when == 'batch mode') svc.sendBillsMode = SendBillsMode.hour;
        if (when == 'no line at first') net.goOffline();
        await pickUpi(t);
        if (when == 'at the QR' || when == 'at Mark failed') {
          // The line goes with the answer, so the resend waits.
          net.dropAfterFirst = true;
        }
        await slide(t);
        net.dropAfterFirst = false;
        if (when != 'before the QR') net.goOnline();
        if (when == 'batch mode') {
          await svc.flushWaitingBills();
          await svc.flushWaitingBills();
        } else if (when == 'at the QR' || when == 'no line at first') {
          await svc.sync(force: true);
          await svc.sync(force: true);
        }
        await beat(t);
        expect(net.calls.length, when == 'at Mark failed' ? 1 : 2);
        await t.tap(find.text('Mark failed'));
        await beat(t, 20);
        expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'process_sale', ...off]);
        if (typed.isNotEmpty) expect(net.saleFields.values.single, {'paymentStatus': 'PENDING', 'paidAmount': 0});
        expect(find.text('Bill cancelled'), findsOneWidget);
        expect(await owed(db), isEmpty);
        await svc.retryFailed();
        expect(net.calls.length, 2 + off.length, reason: 'nothing goes again');
        await close();
      });
    }

    testWidgets('"$typed" typed, refused while the first try is still open, saved after we asked: never "cancelled"', (t) async {
      final net = ScriptedServer(['open', 'refused']);
      final (db, _, svc, close) = await ring(t, online: true, typed: typed, net: net);
      await pickUpi(t);
      await slide(t);
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      net.commit();
      expect(find.text('Bill cancelled'), findsNothing);
      expect(find.text('$taken\n\n$notSent'), findsOneWidget);
      expect(find.textContaining('orders_pkey'), findsNothing, reason: 'the reason is in plain words');
      expect(find.text('Sale recorded!'), findsNothing);
      // Asked once, and the sale is not sent again.
      final sent = net.calls.length;
      expect(net.calls.where((c) => c.startsWith('void_sale')).length, typed.isEmpty ? 1 : 0);
      await svc.retryFailed();
      expect(net.calls.length, sent);
      expect(await owed(db), isEmpty);
      await close();
    });

    testWidgets('"$typed" typed, refused, then no line at Mark failed: not asked, not called cancelled', (t) async {
      final net = ScriptedServer(['lost', 'refused']);
      final (db, _, svc, close) = await ring(t, online: true, typed: typed, net: net);
      await pickUpi(t);
      await slide(t);
      net.goOffline();
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      expect(find.text('Bill cancelled'), findsNothing);
      expect(find.text('$taken\n\n$notSent'), findsOneWidget);
      net.goOnline();
      await svc.sync(force: true);
      expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'process_sale']);
      expect(await owed(db), isEmpty);
      await close();
    });
  }

  testWidgets('batch mode, never tried, Mark failed: not sent, and nothing goes later', (t) async {
    final (db, net, svc, close) = await ring(t, online: true, typed: '40');
    svc.sendBillsMode = SendBillsMode.hour;
    await pickUpi(t);
    await slide(t);
    await t.tap(find.text('Mark failed'));
    await beat(t, 20);
    expect(find.text(notSent), findsOneWidget);
    await svc.flushWaitingBills();
    expect(net.calls, isEmpty);
    expect(await owed(db), isEmpty);
    await close();
  });

  // ── A server that can book the amount at "Payment received" (20270313) ──
  List<String> sent(FakeSyncTransport n) => [for (final c in n.calls) c.split(':').first];
  FakeSyncTransport newer() => FakeSyncTransport(online: true)..confirmsUpi = true;

  for (final (typed, amount, received) in <(String, String, num)>[
    ('40', '40.00', 40), ('500', '114.75', 500), ('', '114.75', 114.7487)]) {
    testWidgets('newer server, "$typed" typed: no money before the answer, then the amount once', (t) async {
      final (db, net, svc, close) = await ring(t, online: true, typed: typed, net: newer());
      await pickUpi(t);
      await slide(t);
      final sale = net.recorded.values.single;
      expect((sale.containsKey('p_paid_amount'), sale['p_payment_status']), (false, 'PENDING'));
      expect(sent(net), ['process_sale']);
      await t.tap(find.text('Payment received'));
      await beat(t, 20);
      expect(sent(net), ['process_sale', 'confirm_upi_sale', 'update']);
      expect(net.confirmed.values.single!.toStringAsFixed(2), amount);
      expect((net.saleFields.values.single['amount_received'] as num).toStringAsFixed(2), received.toStringAsFixed(2));
      expect(net.saleFields.values.single.keys, ['amount_received']);
      await svc.sync(force: true);
      expect(await owed(db), isEmpty);
      await close();
    });

    testWidgets('newer server, "$typed" typed, Mark failed: only the void', (t) async {
      final (_, net, _, close) = await ring(t, online: true, typed: typed, net: newer());
      await pickUpi(t);
      await slide(t);
      await t.tap(find.text('Mark failed'));
      await beat(t, 20);
      expect(sent(net), ['process_sale', 'void_sale']);
      expect(find.text('Bill cancelled'), findsOneWidget);
      await close();
    });
  }

  testWidgets('newer server, 40 typed, saved with its answer lost, resend refused, Mark failed: asked, only the void', (t) async {
    final net = ScriptedServer(['lost', 'refused'])..confirmsUpi = true;
    final (db, _, _, close) = await ring(t, online: true, typed: '40', net: net);
    await pickUpi(t);
    await slide(t);
    await t.tap(find.text('Mark failed'));
    await beat(t, 20);
    expect(sent(net), ['process_sale', 'process_sale', 'void_sale']);
    expect(find.text('Bill cancelled'), findsOneWidget);
    expect(await owed(db), isEmpty);
    await close();
  });

  testWidgets('newer server, a login that may not confirm: the money goes with the sale, as before', (t) async {
    final (_, net, _, close) = await ring(t, online: true, typed: '40', net: newer()..mayConfirm = false);
    await pickUpi(t);
    await slide(t);
    expect(net.recorded.values.single['p_paid_amount'], 40);
    await t.tap(find.text('Payment received'));
    await beat(t, 20);
    expect(net.confirmed, isEmpty);
    expect(sent(net), ['process_sale', 'update']);
    await close();
  });

  testWidgets('newer server, 0 typed: goes as unpaid, nothing to confirm', (t) async {
    final (_, net, _, close) = await ring(t, online: true, typed: '0', net: newer());
    await pickUpi(t);
    await slide(t);
    expect(net.recorded.values.single['p_paid_amount'], 0);
    expect(net.confirmed, isEmpty);
    await close();
  });

  testWidgets('newer server, internet lost before the answer: the amount waits and goes once', (t) async {
    final (db, net, svc, close) = await ring(t, online: true, typed: '40', net: newer());
    await pickUpi(t);
    await slide(t);
    net.goOffline();
    await t.tap(find.text('Payment received'));
    await beat(t, 20);
    expect((await owed(db)).first.rpcName, 'confirm_upi_sale');
    net.goOnline();
    await svc.sync(force: true);
    await svc.sync(force: true);
    await beat(t);
    expect(sent(net), ['process_sale', 'confirm_upi_sale', 'update']);
    await close();
  });

  for (final received in [true, false]) {
    testWidgets('newer server, the sale is saved but its answer lost, then ${received ? 'received' : 'failed'}', (t) async {
      final net = LostOnce()..confirmsUpi = true;
      final (db, _, svc, close) = await ring(t, online: true, typed: '40', net: net);
      await pickUpi(t);
      await slide(t);
      expect(net.recorded.values.single.containsKey('p_paid_amount'), isFalse);
      await t.tap(find.text(received ? 'Payment received' : 'Mark failed'));
      await beat(t, 20);
      await svc.sync(force: true);
      await svc.sync(force: true);
      await beat(t);
      // The kept copy goes again and is not read: what follows it counts.
      expect(sent(net).skip(2), received ? ['confirm_upi_sale', 'update'] : ['void_sale']);
      expect(await owed(db), isEmpty);
      await close();
    });
  }

  for (final (typed, amount) in [('40', '40.00'), ('', '114.75')]) {
    testWidgets('newer server, "$typed" typed, the whole bill is over the limit: asked again with the amount', (t) async {
      final net = OverLimit()..confirmsUpi = true;
      final (_, _, _, close) = await ring(t, online: true, typed: typed, net: net);
      await pickUpi(t);
      await slide(t);
      expect((net.recorded.values.single['p_paid_amount'] as num).toStringAsFixed(2), amount);
      await t.tap(find.text(typed.isEmpty ? 'Mark failed' : 'Payment received'));
      await beat(t, 20);
      expect(sent(net), typed.isEmpty ? ['process_sale', 'update', 'void_sale'] : ['process_sale', 'update']);
      expect(net.confirmed, isEmpty);
      await close();
    });
  }

  testWidgets('newer server refuses the confirm: said, and kept for Retry', (t) async {
    final net = OddServer()..confirmsUpi = true..refuseConfirm = true;
    final (db, _, _, close) = await ring(t, online: true, typed: '40', net: net);
    await pickUpi(t);
    await slide(t);
    await t.tap(find.text('Payment received'));
    await beat(t, 20);
    expect(find.text('Payment not recorded yet'), findsOneWidget);
    final kept = await (db.select(db.syncMutations)..where((m) => m.status.equals('FAILED'))).get();
    expect(kept.single.rpcName, 'confirm_upi_sale');
    await t.tap(find.text('OK'));
    await beat(t, 20);
    await close();
  });

  testWidgets('a waiting bill sent while the QR is open, then Mark failed: taken back', (t) async {
    final (db, net, svc, close) = await ring(t, online: false, typed: '40');
    await pickUpi(t);
    await slide(t);
    net.goOnline();
    await svc.sync(force: true);
    await beat(t);
    expect(net.recorded.values.single['p_paid_amount'], 40);
    await t.tap(find.text('Mark failed'));
    await beat(t, 20);
    await svc.sync(force: true);
    await beat(t);
    expect(net.calls.map((c) => c.split(':').first), ['process_sale', 'update', 'void_sale']);
    expect(net.saleFields.values.single, {'paymentStatus': 'PENDING', 'paidAmount': 0});
    expect(await owed(db), isEmpty);
    await close();
  });

  testWidgets('no UPI ID in the shop: 40 confirmed by hand is 40', (t) async {
    final (_, net, _, close) = await ring(t, online: true, typed: '40', upiId: null);
    await pickUpi(t);
    await slide(t);
    await t.tap(find.text('Payment received'));
    await beat(t, 20);
    expect(net.recorded.values.single['p_paid_amount'], 40);
    expect(net.saleFields.values.single, {'amount_received': 40});
    await close();
  });

  testWidgets('the field left blank is unchanged: paid in full once confirmed', (t) async {
    final (_, net, _, close) = await ring(t, online: true, typed: '');
    expect(await pickUpi(t), '114.75');
    await slide(t);
    await t.tap(find.text('Payment received'));
    await beat(t, 20);
    expect(net.recorded.values.single.containsKey('p_paid_amount'), isFalse);
    final after = net.saleFields.values.single;
    expect((after['paymentStatus'], (after['paidAmount'] as num).toStringAsFixed(2)), ('PAID', '114.75'));
    await close();
  });
}
