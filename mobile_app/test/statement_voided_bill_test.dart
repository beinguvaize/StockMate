// The phone statement follows the web's rule for voided bills: a voided bill
// is not on it, nor its cancelled invoice; a live bill whose invoice was
// cancelled is listed as a bill without one; money received stays. Made-up
// figures.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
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

String _today() {
  final d = DateTime.now();
  return '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}

Sale _sale(String id, double total,
        {String method = 'CREDIT', String status = 'UNPAID', double paid = 0}) =>
    Sale(
        id: id,
        shopId: 'C1',
        paymentMethod: method,
        paymentStatus: status,
        status: status == 'VOIDED' ? 'VOIDED' : null,
        totalAmount: total,
        paidAmount: paid,
        date: _today());

Invoice _invoice(String no, String saleId, double total, {String? status}) =>
    Invoice.fromJson({
      'id': 'I-$no',
      'invoice_number': no,
      'client_id': 'C1',
      'invoice_date': _today(),
      'grand_total': total,
      'sale_id': saleId,
      'status': status,
    });

Future<void> _pump(WidgetTester t,
    {required double owed,
    required List<Sale> sales,
    List<Invoice> invoices = const [],
    List<ClientPayment> payments = const []}) async {
  t.view.physicalSize = const Size(400, 3000);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: owed);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(
                id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
            tenant: Tenant(
                id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      clientsProvider.overrideWith((ref) async => [client]),
      invoicesProvider.overrideWith((ref) async => invoices),
      recentSalesProvider.overrideWith((ref) async => sales),
      clientPaymentsForClientProvider.overrideWith((ref, id) async => payments),
      saleReceiptsForClientProvider.overrideWith((ref, id) async => []),
      productsProvider.overrideWith((ref) async => []),
      businessProfileProvider.overrideWith((ref) async => null),
    ],
    child: MaterialApp(home: ClientStatementSheet(client: client)),
  ));
  await t.pumpAndSettle();
}

Finder _money(double v) => find.text(Money.inr(v));

void main() {
  testWidgets('a voided bill and its cancelled invoice are not on it', (t) async {
    await _pump(t, owed: 100, sales: [
      _sale('SAL-LIVE', 100),
      _sale('SAL-VOID', 500, status: 'VOIDED'),
      _sale('SAL-VOIDINV', 700, status: 'VOIDED'),
    ], invoices: [
      _invoice('INV-7', 'SAL-VOIDINV', 700, status: 'CANCELLED'),
    ]);
    expect(find.text('Bill #LIVE'), findsOneWidget);
    expect(find.text('Bill #VOID'), findsNothing);
    expect(find.text('Bill #VOIDINV'), findsNothing);
    expect(find.text('Bill INV-7'), findsNothing);
    // Neither is in Billed, in an opening balance or in a running one.
    expect(_money(500), findsNothing);
    expect(_money(700), findsNothing);
    expect(_money(1200), findsNothing);
    expect(find.textContaining(Money.inr(1200)), findsNothing);
    expect(find.textContaining('Adv '), findsNothing);
  });

  testWidgets('a voided counter bill brings no credit from its sale', (t) async {
    await _pump(t, owed: 0, sales: [
      _sale('SAL-CASH', 300, method: 'CASH', status: 'VOIDED', paid: 300),
    ]);
    expect(find.text('Bill #CASH'), findsNothing);
    expect(find.text('Payment received'), findsNothing);
  });

  testWidgets('an invoice of a voided bill goes even if not marked cancelled',
      (t) async {
    await _pump(t, owed: 0, sales: [
      _sale('SAL-V', 250, status: 'VOIDED'),
    ], invoices: [
      _invoice('INV-8', 'SAL-V', 250),
    ]);
    expect(find.text('Bill INV-8'), findsNothing);
  });

  testWidgets('a live bill whose invoice was cancelled is listed as a bill',
      (t) async {
    await _pump(t, owed: 400, sales: [
      _sale('SAL-KEEP', 400),
    ], invoices: [
      _invoice('INV-9', 'SAL-KEEP', 400, status: 'CANCELLED'),
    ]);
    expect(find.text('Bill INV-9'), findsNothing);
    expect(find.text('Bill #KEEP'), findsOneWidget);
  });

  testWidgets('money received for a bill voided later stays as an advance',
      (t) async {
    await _pump(t, owed: -150, sales: [
      _sale('SAL-GONE', 500, status: 'VOIDED', paid: 150),
    ], payments: [
      ClientPayment(
          id: 'P1',
          clientId: 'C1',
          tenantId: 'T1',
          date: _today(),
          amount: 150,
          paymentMethod: 'CASH'),
    ]);
    expect(find.text('Bill #GONE'), findsNothing);
    expect(find.text('Payment received'), findsOneWidget);
    expect(find.textContaining('Adv ${Money.inr(150)}'), findsWidgets);
  });
}
