// The client statement names the bill a payment was taken with, not its id, and
// lists one day's bills in the order they were made. Payment History names the
// bill the same way.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart';
import 'package:mobile_app/features/clients_suppliers/data/statement_credits.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_payments_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_statement_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';

import 'support/report_server.dart' show owner;

final _today = DateTime.now().toIso8601String().substring(0, 10);

Map<String, dynamic> _sale(String id, int hour, num total, {int? madeAt}) => {
      'id': id,
      'shopId': 'C1',
      'date': _today,
      'created_at': '${_today}T0$hour:00:00Z',
      if (madeAt != null) 'sold_at': '${_today}T0$madeAt:00:00Z',
      'totalAmount': total,
      'paidAmount': 0,
      'paymentMethod': 'CREDIT',
      'status': 'COMPLETED',
      'items': const [],
    };

Map<String, dynamic> _invoice(String saleId, String number, int hour, num total) => {
      'id': 'INV-$saleId',
      'sale_id': saleId,
      'client_id': 'C1',
      'invoice_number': number,
      'invoice_date': _today,
      'created_at': '${_today}T0$hour:00:00Z',
      'grand_total': total,
      'paid_amount': 0,
      'items': const [],
    };

Map<String, dynamic> _payment(String note, {List<Map<String, dynamic>>? on}) => {
      'id': 'P1',
      'client_id': 'C1',
      'tenant_id': 'T1',
      'date': _today,
      'created_at': '${_today}T03:00:00Z',
      'amount': 40,
      'payment_method': 'CASH',
      'notes': note,
      'allocated_to': on,
    };

Future<void> _show(WidgetTester t, Widget screen,
    {required Map<String, dynamic> payment, bool invoices = true, bool offline = false}) async {
  t.view.physicalSize = const Size(700, 3000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: 260);
  final p = ClientPayment.fromJson(payment);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => owner),
      clientsProvider.overrideWith((ref) async => [client]),
      // Newest first, as the server sends them.
      invoicesProvider.overrideWith((ref) async => [
            if (invoices) ...[
              Invoice.fromJson(_invoice('SAL-bbb2', '12', 2, 200)),
              Invoice.fromJson(_invoice('SAL-aaa1', '11', offline ? 5 : 1, 100)),
            ],
          ]),
      recentSalesProvider.overrideWith((ref) async => []),
      clientSalesProvider.overrideWith((ref, _) async => [
            Sale.fromJson(_sale('SAL-bbb2', 2, 200)),
            offline
                ? Sale.fromJson(_sale('SAL-aaa1', 5, 100, madeAt: 1))
                : Sale.fromJson(_sale('SAL-aaa1', 1, 100)),
          ]),
      clientPaymentsProvider.overrideWith((ref) async => [p]),
      clientPaymentsForClientProvider.overrideWith((ref, _) async => [p]),
      saleReceiptsForClientProvider.overrideWith((ref, _) async => []),
      clientMoneyBackProvider.overrideWith((ref, _) async => (returns: <Map<String, dynamic>>[], refunds: const <Never>[])),
      productsProvider.overrideWith((ref) async => []),
      businessProfileProvider.overrideWith((ref) async => null),
    ],
    child: MaterialApp(home: screen),
  ));
  await t.pumpAndSettle();
}

ClientStatementSheet _statement() => ClientStatementSheet(
    client: Client(id: 'C1', name: 'Test Client', outstandingBalance: 260));

void main() {
  for (final (what, invoices, first, second) in [
    ('invoices', true, 'Bill 11', 'Bill 12'),
    ('bills without an invoice', false, 'Bill #aaa1', 'Bill #bbb2'),
  ]) {
    testWidgets('two $what of one day stand in the order they were made', (t) async {
      await _show(t, _statement(), payment: _payment(''), invoices: invoices);
      final a = t.getTopLeft(find.textContaining(first).first).dy;
      final b = t.getTopLeft(find.textContaining(second).first).dy;
      expect(b, lessThan(a)); // the screen has the newest on top, the PDF the oldest
    });
  }

  for (final invoices in [true, false]) {
    testWidgets(
        'a bill made offline and sent later stands where it was made'
        '${invoices ? '' : ', without an invoice'}', (t) async {
      await _show(t, _statement(), payment: _payment(''), invoices: invoices, offline: true);
      final early = find.textContaining(invoices ? 'Bill 11' : 'Bill #aaa1').first;
      final noon = find.textContaining(invoices ? 'Bill 12' : 'Bill #bbb2').first;
      expect(t.getTopLeft(noon).dy, lessThan(t.getTopLeft(early).dy));
    });
  }

  testWidgets('the statement names the bill a payment was taken with', (t) async {
    await _show(t, _statement(), payment: _payment('Paid on bill SAL-aaa1'));
    expect(find.textContaining('Paid on Bill 11'), findsOneWidget);
    expect(find.textContaining('SAL-aaa1'), findsNothing);
  });

  testWidgets('and not twice when the receipt names it itself', (t) async {
    await _show(t, _statement(),
        payment: _payment('Paid on bill SAL-aaa1', on: [
          {'sale_id': 'SAL-aaa1', 'amount': 40}
        ]));
    expect(find.textContaining('on Bill 11'), findsOneWidget);
    expect(find.textContaining('Paid on'), findsNothing);
    expect(find.textContaining('SAL-aaa1'), findsNothing);
  });

  testWidgets('Payment History names the bill too', (t) async {
    await _show(t, const ClientPaymentsScreen(), payment: _payment('Paid on bill SAL-aaa1'));
    expect(find.textContaining('Paid on Bill 11'), findsOneWidget);
    expect(find.textContaining('SAL-aaa1'), findsNothing);
  });

  test("a person's own note stays as typed", () {
    expect(receiptNote(' Paid on bill day two ', (id) => 'X'), 'Paid on bill day two');
    expect(receiptNote('Paid on bill SAL-1', (id) => 'Bill 7'), 'Paid on Bill 7');
    expect(receiptNote(null, (id) => 'X'), '');
  });
}
