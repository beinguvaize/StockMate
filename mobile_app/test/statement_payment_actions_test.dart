// The statement's row actions: a real payment row has a ⋮ with Edit payment /
// Delete payment; a bill row and a credit worked out from a sale have none.
// Delete goes through ONE confirmation sheet, which makes the single
// delete_client_payment call and shows the server's reason when it fails.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/design/bl_widgets.dart' show BlSlide;
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_statement_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

class _FakeSync extends Fake implements SyncService {
  final calls = <(String, Map<String, dynamic>)>[];
  Object? fail;

  @override
  Future<bool> rpcOnlineOrQueue(String name, Map<String, dynamic> params,
      {void Function(dynamic result)? onResult}) async {
    calls.add((name, params));
    if (fail != null) throw fail!;
    return false;
  }
}

String _today() {
  final d = DateTime.now();
  return '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}

void main() {
  late _FakeSync sync;
  late int paymentLoads;

  setUp(() {
    sync = _FakeSync();
    paymentLoads = 0;
  });

  Future<void> pump(WidgetTester t, {double? owed = 350}) async {
    // The narrowest phone the app supports: the amount column must still fit
    // next to the trailing slot.
    t.view.physicalSize = const Size(360, 1200);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final today = _today();
    final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: owed);
    await t.pumpWidget(ProviderScope(
      overrides: [
        syncServiceProvider.overrideWithValue(sync),
        tenantContextProvider.overrideWith((ref) async => const TenantContext(
              userProfile: UserProfile(
                  id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
              tenant: Tenant(
                  id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
            )),
        clientsProvider.overrideWith((ref) async => [client]),
        invoicesProvider.overrideWith((ref) async => [
              Invoice(
                  id: 'I1',
                  invoiceNumber: 'INV-1',
                  clientId: 'C1',
                  invoiceDate: today,
                  grandTotal: 500,
                  saleId: 'S1'),
            ]),
        recentSalesProvider.overrideWith((ref) async => [
              Sale(
                  id: 'S1',
                  shopId: 'C1',
                  paymentMethod: 'CASH',
                  totalAmount: 500,
                  paidAmount: 200,
                  date: today),
            ]),
        clientPaymentsForClientProvider.overrideWith((ref, id) async {
          paymentLoads++;
          return [
            ClientPayment(
                id: 'P1',
                clientId: 'C1',
                tenantId: 'T1',
                date: today,
                amount: 150,
                paymentMethod: 'CASH'),
          ];
        }),
        saleReceiptsForClientProvider.overrideWith((ref, id) async => []),
        productsProvider.overrideWith((ref) async => []),
        businessProfileProvider.overrideWith((ref) async => null),
      ],
      child: MaterialApp(home: ClientStatementSheet(client: client)),
    ));
    await t.pumpAndSettle();
  }

  Finder kebab() => find.bySemanticsLabel('Payment actions');
  final p1Kebab = find.byKey(const ValueKey('payment-actions-P1'));

  Future<void> openDeleteFromMenu(WidgetTester t) async {
    await t.tap(p1Kebab);
    await t.pumpAndSettle();
    await t.tap(find.text('Delete payment'));
    await t.pumpAndSettle();
  }

  testWidgets('a payment row has a ⋮ whose menu has edit and delete', (t) async {
    await pump(t);
    expect(p1Kebab, findsOneWidget);
    await t.tap(p1Kebab);
    await t.pumpAndSettle();
    expect(find.text('Edit payment'), findsOneWidget);
    expect(find.text('Delete payment'), findsOneWidget);
  });

  testWidgets('a sale-credit row has no ⋮; the bill row has bill actions',
      (t) async {
    final semantics = t.ensureSemantics();
    await pump(t);
    // Three rows: the bill, the credit from its sale, the payment record.
    expect(find.text('Bill INV-1'), findsOneWidget);
    expect(find.text('Payment received'), findsNWidgets(2));
    expect(find.textContaining('· paid at sale'), findsOneWidget);
    // Only the payment record gets the payment actions; the bill has its own.
    expect(kebab(), findsOneWidget);
    expect(p1Kebab, findsOneWidget);
    expect(find.bySemanticsLabel('Bill actions'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('menu Delete opens the confirmation; Keep it calls nothing',
      (t) async {
    await pump(t);
    await openDeleteFromMenu(t);
    expect(find.text('Delete this payment?'), findsOneWidget);
    expect(find.textContaining('entry in your cash book'), findsOneWidget);
    expect(find.text('To bring it back, record the payment again.'),
        findsOneWidget);
    await t.tap(find.text('Keep it'));
    await t.pumpAndSettle();
    expect(find.text('Delete this payment?'), findsNothing);
    expect(sync.calls, isEmpty);
  });

  testWidgets('owes after is the balance now plus this payment', (t) async {
    await pump(t);
    await openDeleteFromMenu(t);
    expect(find.text('Test owes after'), findsOneWidget);
    expect(
        find.textContaining('${Money.inr(500)} now ${Money.inr(350)}',
            findRichText: true),
        findsOneWidget);
  });

  testWidgets('owes after is left out when the balance is not known',
      (t) async {
    await pump(t, owed: null);
    await openDeleteFromMenu(t);
    expect(find.text('Delete this payment?'), findsOneWidget);
    expect(find.textContaining('owes after'), findsNothing);
  });

  testWidgets('confirming calls delete once and refreshes the statement',
      (t) async {
    await pump(t);
    final loadsBefore = paymentLoads;
    await openDeleteFromMenu(t);
    await t.drag(find.widgetWithText(BlSlide, 'Slide to delete payment'),
        const Offset(400, 0));
    await t.pumpAndSettle();
    expect(sync.calls, hasLength(1));
    expect(sync.calls.single.$1, 'delete_client_payment');
    expect(sync.calls.single.$2,
        {'p_tenant_id': 'T1', 'p_payment_id': 'P1'});
    expect(find.text('Delete this payment?'), findsNothing);
    expect(find.text('Payment deleted.'), findsOneWidget);
    expect(paymentLoads, greaterThan(loadsBefore));
  });

  testWidgets('a failed delete shows the reason and keeps the sheet open',
      (t) async {
    sync.fail = 'server refused: test reason';
    await pump(t);
    await openDeleteFromMenu(t);
    await t.drag(find.widgetWithText(BlSlide, 'Slide to delete payment'),
        const Offset(400, 0));
    await t.pumpAndSettle();
    expect(sync.calls, hasLength(1));
    expect(find.text('Delete this payment?'), findsOneWidget);
    // The server's own reason, as it gave it; never "Not saved".
    expect(find.textContaining('server refused: test reason'), findsOneWidget);
    expect(find.textContaining('Not saved'), findsNothing);
  });

  testWidgets("the editor's Delete opens the same confirmation", (t) async {
    await pump(t);
    // The row itself, away from the ⋮.
    await t.tapAt(t.getCenter(p1Kebab) - const Offset(150, 0));
    await t.pumpAndSettle();
    expect(find.text('Edit payment'), findsOneWidget);
    await t.tap(find.text('Delete'));
    await t.pumpAndSettle();
    expect(find.text('Delete this payment?'), findsOneWidget);
    await t.drag(find.widgetWithText(BlSlide, 'Slide to delete payment'),
        const Offset(400, 0));
    await t.pumpAndSettle();
    expect(sync.calls, hasLength(1));
    // Both sheets close once it is done.
    expect(find.text('Delete this payment?'), findsNothing);
    expect(find.text('Edit payment'), findsNothing);
  });
}
