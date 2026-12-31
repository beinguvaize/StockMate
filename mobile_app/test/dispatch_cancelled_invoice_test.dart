// Dispatch lists the bills to deliver: not one whose bill was voided.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/logistics/presentation/dispatch_route_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  final invoices = [
    for (final (id, status, payment) in [
      ('Live', 'ISSUED', 'UNPAID'), ('Old', null, 'UNPAID'),
      ('Gone', 'CANCELLED', 'PARTIAL'), ('Void', null, 'VOIDED'),
    ])
      {'id': id, 'client_name': '$id Buyer', 'grand_total': 500, 'delivery_address': null, 'status': status, 'payment_status': payment},
  ];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local', anonKey: 'a', debug: false,
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      // Only the columns asked for come back, as from the real server.
      httpClient: MockClient((r) async {
        final asked = (r.url.queryParameters['select'] ?? '').split(',').map((c) => c.trim());
        final rows = r.url.path.endsWith('/invoices') ? [for (final i in invoices) {for (final c in asked) c: i[c]}] : [];
        return http.Response(jsonEncode(rows), 200, headers: {'content-type': 'application/json'}, request: r);
      }),
    );
  });

  testWidgets('a cancelled invoice cannot be put on a van', (tester) async {
    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
          userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
          tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'))),
    ]);
    addTearDown(c.dispose);
    await c.read(tenantContextProvider.future);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: DispatchRouteScreen(vehicleId: 'v1', vehicleName: 'Van 1'))));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('Live Buyer'), findsOneWidget);
    expect(find.text('Old Buyer'), findsOneWidget);
    expect(find.text('Gone Buyer'), findsNothing);
    expect(find.text('Void Buyer'), findsNothing);
    expect(find.text('DELIVERIES · 0 OF 2'), findsOneWidget);
    await tester.tap(find.text('Select all'));
    await tester.pump();
    expect(find.text('DELIVERIES · 2 OF 2'), findsOneWidget);
  });
}
