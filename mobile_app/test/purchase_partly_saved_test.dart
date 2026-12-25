// A purchase bill of which one line is saved and the next one is not:
// Save again sends no line twice, whatever was changed on the form.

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
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_sync_transport.dart';

const tenant = 'T1';

/// process_purchase as the server has it: an id is booked once.
class _Shop extends FakeSyncTransport {
  _Shop() : super(online: true);

  /// product id -> the next answer for it: 'refuse', or 'lost' (booked, and
  /// the gateway answers), or 'unbooked' (the gateway answers, nothing booked).
  final next = <String, String>{};
  final sent = <Map<String, dynamic>>[];
  final booked = <String, Map<String, dynamic>>{};

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    expect(name, 'process_purchase');
    final p = Map<String, dynamic>.from(params);
    sent.add(p);
    final how = next.remove(p['p_product_id']);
    const gateway = PostgrestException(message: 'upstream request timeout', code: '504');
    if (how == 'refuse') throw const PostgrestException(message: 'No such product here', code: 'P0001');
    if (how == 'unbooked') throw gateway;
    final id = p['p_id'] as String;
    if (booked.containsKey(id)) {
      throw const PostgrestException(
          message: 'duplicate key value violates unique constraint "purchases_pkey"', code: '23505');
    }
    booked[id] = p;
    if (how == 'lost') throw gateway;
    return null;
  }

  /// The expiry rows as they arrive; [refuseExpiry] refuses them.
  bool refuseExpiry = false;
  final dated = <Map<String, dynamic>>[];

  @override
  Future<void> upsert(String table, Map<String, dynamic> values) async {
    expect(table, 'product_batches');
    if (refuseExpiry) throw const PostgrestException(message: 'this date cannot be used', code: 'P0001');
    dated.add(values);
  }

  @override
  Future<String?> rowTenant(String table, String id) async =>
      booked[id]?['p_tenant_id'] as String?;
}

void main() {
  late _Shop server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    http.Response json(http.BaseRequest r, Object body, [int code = 200]) =>
        http.Response(jsonEncode(body), code, request: r as http.Request, headers: {'content-type': 'application/json'});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async => switch (r.url.pathSegments.last) {
            'products' => json(r, [
                for (final (id, name) in [('P1', 'Soap'), ('P2', 'Rice')])
                  {'id': id, 'tenant_id': tenant, 'name': name, 'stock': 5},
              ]),
            'suppliers' => json(r, [{'id': 'S1', 'name': 'Acme'}, {'id': 'S2', 'name': 'Bharat'}]),
            _ => json(r, {'message': 'down'}, 500),
          }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  Future<void> pumps(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.tap(f, warnIfMissed: false);
    await pumps(t);
  }

  Finder field(String label, [int at = 0]) => find.descendant(
      of: find.byWidgetPredicate((w) => w is BlField && w.label == label).at(at),
      matching: find.byType(TextField));

  /// Fills "Add purchase" with Soap 2 for 80 and Rice 1 for 50, up to payment.
  Future<void> fill(WidgetTester t, {String? paidNow}) async {
    t.view.physicalSize = const Size(900, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    server = _Shop();
    final db = AppDatabase.connect(NativeDatabase.memory());
    final svc = SyncService(db, transport: server, autoStart: false);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: tenant),
            tenant: Tenant(id: tenant, name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      productsProvider.overrideWith((ref) => db.select(db.products).get()),
      tenantProfileProvider.overrideWith((ref) async => {'tax_mode': 'NONE'}),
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
        return const MaterialApp(home: PurchasesScreen());
      }),
    ));
    await pumps(t);
    await tap(t, find.text('Add purchase').last);
    await tap(t, find.text('Select a supplier'));
    await tap(t, find.text('Acme'));
    await t.enterText(field('Supplier bill no (optional)'), 'B-1');
    await tap(t, find.text('Next: items'));
    await tap(t, find.text('Add another product'));
    for (final (i, name, qty, total) in [(0, 'Soap', '2', '80'), (1, 'Rice', '1', '50')]) {
      await tap(t, find.text('Select product').first);
      await tap(t, find.text(name).last);
      await t.enterText(find.byType(TextField).at(i * 3), qty);
      await t.enterText(find.byType(TextField).at(i * 3 + 2), total);
      await pumps(t);
    }
    await tap(t, find.text('Next: payment'));
    if (paidNow != null) {
      await tap(t, find.text('Credit'));
      await t.enterText(field('Paid now (optional)'), paidNow);
      await pumps(t);
    }
  }

  Future<void> save(WidgetTester t) async {
    final before = server.sent.length;
    await t.tap(find.textContaining('Save 2 item'));
    await pumps(t);
    await pumps(t);
    expect(server.sent.length, greaterThan(before), reason: 'Save sent nothing');
  }

  Map<String, dynamic> one(String product) =>
      server.booked.values.singleWhere((p) => p['p_product_id'] == product);
  Future<void> back(WidgetTester t, int steps) async {
    for (var i = 0; i < steps; i++) {
      await t.binding.handlePopRoute();
      await pumps(t);
    }
  }

  testWidgets('one line saved, the next refused, then the bill number typed again', (t) async {
    await fill(t);
    server.next['P2'] = 'refuse';
    await save(t);
    expect(find.text('1 of 2 items saved'), findsOneWidget);

    await back(t, 2);
    // The number stays as it went: a new one would be on half the bill only.
    expect(find.byWidgetPredicate((w) => w is IgnorePointer && w.ignoring && w.child is Opacity), findsWidgets);
    t.widget<TextField>(field('Supplier bill no (optional)')).controller!.text = 'B-2';
    await tap(t, find.text('Next: items'));
    await tap(t, find.text('Next: payment'));
    await save(t);

    expect(server.booked, hasLength(2));
    expect(one('P1')['p_bill_no'], 'B-1');
    expect(server.sent.where((p) => p['p_product_id'] == 'P1'), hasLength(1), reason: 'saved: not sent again');
    expect(find.text('Add Purchase'), findsNothing);
  });

  for (final (what, how) in [('booked', 'lost'), ('not booked', 'unbooked')]) {
    testWidgets('the answer for the first line is lost ($what), the second is refused: each once', (t) async {
      await fill(t);
      server.next['P1'] = how;
      server.next['P2'] = 'refuse';
      await save(t);
      await pumps(t);
      final ids = {for (final p in server.sent) if (p['p_product_id'] == 'P1') p['p_id']};
      expect(ids, hasLength(1));
      expect(server.booked.values.where((p) => p['p_product_id'] == 'P1'), hasLength(1));
    });
  }

  testWidgets('an item in the queue is not called saved', (t) async {
    await fill(t);
    server.next['P2'] = 'unbooked';
    await save(t);
    expect(find.text('1 item saved · 1 kept on this phone, it will be sent'), findsOneWidget);
  });

  test('part of the bill has gone: a kept item is not counted as saved', () {
    expect(purchasePartSavedText(1, 0, 2), '1 of 2 items saved');
    expect(purchasePartSavedText(0, 1, 2), '1 of 2 items kept on this phone');
    expect(purchasePartSavedText(1, 1, 3), '1 of 3 items saved · 1 kept on this phone');
  });

  testWidgets('without the internet every item is kept, none saved', (t) async {
    await fill(t);
    server.next.addAll({'P1': 'unbooked', 'P2': 'unbooked'});
    await save(t);
    expect(find.text('2 items kept on this phone, they will be sent'), findsOneWidget);
  });

  testWidgets('the refused line is corrected: only it goes, with the rest of the money paid', (t) async {
    await fill(t, paidNow: '100');
    server.next['P2'] = 'refuse';
    await save(t);
    expect(one('P1')['p_paid_amount'], 80);
    await back(t, 1);
    await t.enterText(find.byType(TextField).at(5), '60');
    await pumps(t);
    await tap(t, find.text('Next: payment'));
    await save(t);
    expect(server.booked, hasLength(2));
    expect(one('P2')['p_total_amount'], 60);
    expect(one('P2')['p_paid_amount'], 20);
  });

  testWidgets('refused at the first line: nothing went, everything can be changed', (t) async {
    await fill(t);
    server.next['P1'] = 'refuse';
    await save(t);
    expect(find.textContaining('items saved'), findsNothing);
    await back(t, 2);
    await t.enterText(field('Supplier bill no (optional)'), 'B-2');
    await tap(t, find.text('Acme'));
    await tap(t, find.text('Bharat'));
    await tap(t, find.text('Next: items'));
    await tap(t, find.text('Next: payment'));
    await save(t);
    expect([for (final p in server.booked.values) '${p['p_bill_no']} ${p['p_supplier_id']}'], ['B-2 S2', 'B-2 S2']);
  });

  for (final (what, change) in [('removed', 'Remove date'), ('changed', 'Change date')]) {
    testWidgets('an item is saved, its expiry date refused: the next item goes, and the date can be $what', (t) async {
      await fill(t);
      await back(t, 1);
      await tap(t, find.text('Add expiry date').first);
      await tap(t, find.text('OK'));
      await tap(t, find.text('Next: payment'));
      server.refuseExpiry = true;
      await save(t);
      expect(server.booked, hasLength(2), reason: 'the second item goes too');
      expect(find.textContaining('The expiry date of Soap was not: this date cannot be used'), findsOneWidget);

      await t.pump(const Duration(seconds: 7)); // the message leaves the button
      await back(t, 1);
      server.refuseExpiry = false;
      await tap(t, find.text(change));
      if (what == 'changed') {
        await tap(t, find.byIcon(Icons.chevron_right));
        await tap(t, find.text('15'));
        await tap(t, find.text('OK'));
      }
      await tap(t, find.text('Next: payment'));
      await t.tap(find.textContaining('Save 2 item'));
      await pumps(t);
      await pumps(t);
      expect(server.sent, hasLength(2), reason: 'no item is sent again');
      expect([for (final d in server.dated) '${d['expiry_date']}'.substring(8)], what == 'changed' ? ['15'] : isEmpty);
      expect(find.text('Add Purchase'), findsNothing, reason: 'finished');
    });
  }
}
