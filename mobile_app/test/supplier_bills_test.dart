import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/supplier.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/supplier_detail_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// A supplier's page lists that supplier's bills: by supplier id, and by name
// only for a bill with no supplier id whose name one supplier alone has (the
// web's rule, lib/supplierMatch.js). Made-up rows.
final _bills = <Map<String, dynamic>>[
  {'id': 'bill-of-s2', 'supplier_id': 'S2', 'supplier_name': 'Asha Traders', 'date': '2026-12-03'},
  {'id': 'old-no-id-asha', 'supplier_id': null, 'supplier_name': 'Asha Traders', 'date': '2026-12-02'},
  {'id': 'bill-of-s3', 'supplier_id': 'S3', 'supplier_name': 'Bala Stores', 'date': '2026-12-05'},
  {'id': 'old-no-id-bala', 'supplier_id': null, 'supplier_name': 'Bala Stores', 'date': '2026-12-01'},
];

/// Answers a purchases read by its filters, as the server would.
http.Response _answer(http.Request r) {
  bool matches(Map<String, dynamic> row, String col) {
    final want = r.url.queryParameters[col];
    if (want == null) return true;
    if (want == 'is.null') return row[col] == null;
    return '${row[col]}' == want.substring(3);
  }

  final rows = [
    for (final b in _bills)
      if (matches(b, 'supplier_id') && matches(b, 'supplier_name'))
        {...b, 'total_amount': 100, 'payment_type': 'CREDIT'},
  ]..sort((a, b) => '${b['date']}'.compareTo('${a['date']}'));
  return http.Response(jsonEncode(rows), 200,
      request: r, headers: {'content-type': 'application/json'});
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async => _answer(r)),
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  Future<List<String>> listed(Supplier s, List<Supplier> all) async {
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(
                id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
            tenant: Tenant(
                id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      suppliersProvider.overrideWith((ref) async => all),
    ]);
    addTearDown(c.dispose);
    final rows = await c
        .read(supplierTransactionsProvider('${s.id}|${s.name}').future);
    return [for (final dynamic t in rows) t.id as String];
  }

  final asha1 = Supplier(id: 'S1', name: 'Asha Traders');
  final asha2 = Supplier(id: 'S2', name: 'Asha Traders');
  final bala = Supplier(id: 'S3', name: 'Bala Stores');

  test('a supplier with no bills does not show a namesake\'s', () async {
    expect(await listed(asha1, [asha1, asha2, bala]), isEmpty);
  });

  test('a shared name is put under neither when the bill has no id', () async {
    expect(await listed(asha2, [asha1, asha2, bala]), ['bill-of-s2']);
  });

  test('an old bill with no id goes to the only supplier of that name', () async {
    expect(await listed(bala, [asha1, asha2, bala]),
        ['bill-of-s3', 'old-no-id-bala']);
  });
}
