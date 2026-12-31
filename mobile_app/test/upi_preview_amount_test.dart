// The UPI QR shown when the cashier picks UPI at checkout asks for the bill's
// real amount: the same as the QR shown once the sale is made, and the total
// that is saved, after any bill discount. Real New sale screen; only the
// server and the accounts are missing.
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

  // Soap 99.99 at 18% and Rice 33.35 at 5%: 133.34 before GST.
  for (final (mode, discount, percent, paidNow, want) in [
    ('NONE', '', false, '', '133.34'),
    ('NONE', '33.34', false, '', '100.00'),
    ('INCLUSIVE', '', false, '', '133.34'),
    ('INCLUSIVE', '33.34', false, '', '100.00'),
    ('INCLUSIVE', '7.5', true, '', '123.34'),
    ('EXCLUSIVE', '', false, '', '153.01'),
    ('EXCLUSIVE', '33.34', false, '', '114.75'),
    ('EXCLUSIVE', '7.5', true, '', '141.53'),
    // Neither QR goes by a smaller "Amount paid".
    ('EXCLUSIVE', '33.34', false, '40', '114.75'),
  ]) {
    testWidgets('$mode shop, discount "$discount"${percent ? '%' : ''}, paid now "$paidNow": both QRs ask for $want', (t) async {
      SharedPreferences.setMockInitialValues({});
      t.view.physicalSize = const Size(900, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final db = AppDatabase.connect(NativeDatabase.memory());
      for (final p in items) {
        await db.into(db.products).insert(productFromServer(p));
      }
      final svc = SyncService(db, transport: FakeSyncTransport(online: false), autoStart: false);
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => const TenantContext(
              userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
              tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
            )),
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.none)),
        productsProvider.overrideWith((ref) => db.select(db.products).get()),
        tenantProfileProvider.overrideWith((ref) async =>
            {'tenant_id': 'T1', 'name': 'Shop', 'businessName': 'Shop', 'tax_mode': mode, 'upi_id': 'shop@upi'}),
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
      if (paidNow.isNotEmpty) await t.enterText(boxes.at(0), paidNow);
      if (percent) await t.tap(find.bySemanticsLabel('Discount in percent'));
      if (discount.isNotEmpty) await t.enterText(boxes.at(1), discount);
      await beat(t);

      String asked() => t.widget<UpiQrSheet>(find.byType(UpiQrSheet)).amount.toStringAsFixed(2);

      await t.tap(find.bySemanticsLabel(RegExp('^UPI')));
      await beat(t);
      expect(t.widget<UpiQrSheet>(find.byType(UpiQrSheet)).confirmable, isFalse);
      final preview = asked();
      Navigator.of(t.element(find.byType(UpiQrSheet))).pop();
      await beat(t);
      expect(find.byType(UpiQrSheet), findsNothing);

      unawaited(Future.sync(t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed));
      await beat(t, 20);
      expect(t.widget<UpiQrSheet>(find.byType(UpiQrSheet)).confirmable, isTrue);
      final real = asked();
      final sent = await (db.select(db.syncMutations)..where((m) => m.rpcName.equals('process_sale'))).get();
      final saved = ((jsonDecode(sent.single.payload) as Map)['p_total_amount'] as num).toStringAsFixed(2);

      expect((preview: preview, real: real, saved: saved), (preview: want, real: want, saved: want));

      await t.pumpWidget(const SizedBox());
      c.dispose();
      svc.dispose();
      await t.pump(const Duration(seconds: 40));
    });
  }
}
