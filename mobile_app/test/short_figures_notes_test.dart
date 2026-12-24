// Figures that stand in for a read that failed say so on the screen.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/supplier.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_aging_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_payments_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/crm_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

const offlineBills = 'Offline: older bills may be missing.';
const failedBills = 'Could not read all bills: older ones may be missing.';

void main() {
  final client = Client.fromJson(const {
    'id': 'C1',
    'tenant_id': 'T1',
    'name': 'Asha',
    'outstanding_balance': 500,
  });

  // Owes nothing: the Clients list's swipe rows cannot be torn down in a test.
  final settled = Client.fromJson(const {'id': 'C2', 'tenant_id': 'T1', 'name': 'Binu', 'outstanding_balance': 0});

  Future<void> show(WidgetTester t, Widget screen, List<Override> overrides) async {
    t.view.physicalSize = const Size(1200, 2600);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        clientsProvider.overrideWith((ref) async => [screen is CRMScreen ? settled : client]),
        suppliersProvider.overrideWith((ref) async => <Supplier>[]),
        supplierAgingProvider.overrideWith((ref) async => null),
        ...overrides,
      ],
      child: MaterialApp(home: screen),
    ));
    await t.pumpAndSettle();
    t.takeException(); // the test font overflows by a few px
  }

  for (final (offline, note) in [(true, offlineBills), (false, failedBills)]) {
    for (final (name, screen) in [
      ('Overdue Report', const ClientAgingScreen() as Widget),
      ('Clients list', const CRMScreen() as Widget),
    ]) {
      testWidgets('$name, ${offline ? 'offline' : 'server error'}', (t) async {
        await show(t, screen, [
          openBillsProvider.overrideWith((ref) async => PartialBills([], offline: offline)),
          supplierOutstandingProvider.overrideWith((ref) async => <String, double>{}),
        ]);
        expect(find.text(note), findsOneWidget);
      });
    }

    testWidgets('payments received, ${offline ? 'offline' : 'server error'}', (t) async {
      await show(t, const ClientPaymentsScreen(), [
        clientPaymentsProvider.overrideWith(
            (ref) async => PartialPayments(<ClientPayment>[], offline: offline)),
      ]);
      expect(
          find.text(offline
              ? 'Offline: some payments may be missing.'
              : 'Could not read all payments: some may be missing.'),
          findsOneWidget);
    });
  }

  testWidgets('nothing is said when every bill was read', (t) async {
    await show(t, const ClientAgingScreen(), [openBillsProvider.overrideWith((ref) async => [])]);
    expect(find.textContaining('may be missing'), findsNothing);
  });

  test('a request that never left is "offline"; a server refusal is not', () async {
    for (final (error, offline) in [
      (http.ClientException('SocketException: Failed host lookup'), true),
      (const PostgrestException(message: 'down', code: '500'), false),
    ]) {
      expect(requestNeverLeft(error), offline, reason: '$error');
    }
  });

  test('a stored supplier figure is used, and said to be', () {
    final s = Supplier.fromJson(const {'id': 'S1', 'tenant_id': 'T1', 'name': 'Mill', 'balance': 70});
    final stored = StoredSupplierOwed(offline: false);
    expect(supplierOutstanding(s, stored), 70);
    expect(supplierOwedNote(stored), 'Could not read all bills: what you owe is the last saved figure.');
    expect(supplierOwedNote(<String, double>{}), isNull);
  });
}
