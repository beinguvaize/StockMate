import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_detail_sheet.dart';
import 'package:mobile_app/features/invoices/data/invoice_names.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

Invoice inv(String id, String? number, {String? sale}) => Invoice.fromJson(
    {'id': id, 'tenant_id': 't', 'invoice_number': number, 'sale_id': sale});

Sale bill(String id, String? invoiceId) => Sale.fromJson({
      'id': id,
      'tenant_id': 't',
      'shopId': 'C1',
      'invoice_id': invoiceId,
      'totalAmount': 100,
      'paid_amount': 0,
      'paymentStatus': 'UNPAID',
      'date': '2026-11-24',
    });

void main() {
  test('a PDF is named after the invoice number, / as -', () {
    expect(invoicePdfName('invoice', inv('INV-SAL-1700000000001', 'INV/2026-27/0001')),
        'invoice-INV-2026-27-0001.pdf');
    expect(invoicePdfName('receipt', inv('x', ' C1/26-27/7 ')), 'receipt-C1-26-27-7.pdf');
  });

  test('no number: the whole id, so that two never share a name', () {
    final a = invoicePdfName('invoice', inv('INV-SAL-1700000000001', null));
    final b = invoicePdfName('invoice', inv('INV-SAL-1700000000002', ''));
    expect(a, 'invoice-INV-SAL-1700000000001.pdf');
    expect(b, isNot(a));
    expect(invoicePdfName('invoice', inv('ab', null)), 'invoice-ab.pdf'); // shorter than 8
  });

  testWidgets('a customer\'s open bills show the invoice number, never the row\'s id', (t) async {
    t.view.physicalSize = const Size(1080, 4000);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => null),
        recentSalesProvider.overrideWith((ref) async => []),
        clientSalesProvider.overrideWith((ref, id) async => [
              bill('SAL-1111', 'INV-row-one'),
              bill('SAL-2222', null),
              bill('SAL-3333', 'INV-row-gone'),
            ]),
        invoicesProvider.overrideWith((ref) async => [
              inv('INV-row-one', 'INV/2026-27/0001', sale: 'SAL-1111'),
              inv('INV-SAL-2222', 'INV/2026-27/0002', sale: 'SAL-2222'),
            ]),
      ],
      child: MaterialApp(
          home: Scaffold(
              body: ClientDetailSheet(
                  client: Client(id: 'C1', name: 'One', outstandingBalance: 300)))),
    ));
    await t.pumpAndSettle();
    expect(find.text('INV/2026-27/0001'), findsOneWidget);
    expect(find.text('INV/2026-27/0002'), findsOneWidget);
    expect(find.text('SAL-3333'), findsOneWidget);
    expect(find.textContaining('INV-row'), findsNothing);
  });
}
