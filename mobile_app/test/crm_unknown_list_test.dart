// The Clients screen never shows "₹0 to collect · 0 clients" or "Nobody owes
// you" for a list it could not load.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/supplier.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/crm_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pump(WidgetTester t,
    Future<List<Client>> Function() clients) async {
  SharedPreferences.setMockInitialValues({'crm.swipeHintSeen': true});
  await t.pumpWidget(ProviderScope(
    overrides: [
      clientsProvider.overrideWith((ref) => clients()),
      suppliersProvider.overrideWith((ref) async => const <Supplier>[]),
      recentSalesProvider.overrideWith((ref) async => const <Sale>[]),
      supplierOutstandingProvider.overrideWith((ref) async => null),
      supplierAgingProvider.overrideWith((ref) async => null),
    ],
    child: const MaterialApp(home: CRMScreen()),
  ));
  await t.pump();
  await t.pump();
}

void main() {
  testWidgets('list not loaded: no ₹0, no counts, a retry, not "Nobody owes you"',
      (t) async {
    await _pump(t, () async => throw const ShopNotReady());
    expect(find.text('₹0'), findsNothing);
    expect(find.text('—'), findsOneWidget);
    expect(find.textContaining('0 clients'), findsNothing);
    expect(find.text('Nobody owes you'), findsNothing);
    expect(find.byKey(const Key('crm-load-failed')), findsOneWidget);
  });

  testWidgets('a genuinely empty shop still shows the normal empty state',
      (t) async {
    await _pump(t, () async => const <Client>[]);
    expect(find.text('Nobody owes you'), findsOneWidget);
    expect(find.textContaining('0 clients'), findsOneWidget);
    expect(find.byKey(const Key('crm-load-failed')), findsNothing);
  });
}
