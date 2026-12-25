// Every made-up customer of the web report's test, on the phone's statement:
// its rows must add up to the balance the server keeps, so nothing is left to
// carry in an opening balance. All dates are moved to today, inside the period
// the statement opens with.

import 'dart:convert';
import 'dart:io';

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
import 'package:mobile_app/features/refunds/data/client_refund.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';

typedef _Row = Map<String, dynamic>;

final _file = jsonDecode(
    File('test/fixtures/customer_accounts.json').readAsStringSync()) as _Row;
final _today = DateTime.now().toIso8601String().substring(0, 10);

List<_Row> _rows(String table, bool Function(_Row) keep) => [
      for (final r in (_file[table] as List).cast<_Row>())
        if (keep(r))
          {
            ...r,
            if (r['date'] != null) 'date': _today,
            if (r['invoice_date'] != null) 'invoice_date': _today,
          },
    ];

String _owed(double v) =>
    v < -0.5 ? '${Money.inr(-v)} advance' : Money.inr(v < 0 ? 0 : v);

/// The figure beside [label] in the statement's summary.
String _beside(WidgetTester t, String label) {
  final row = find
      .ancestor(of: find.textContaining(label), matching: find.byType(Row))
      .first;
  return t
      .widgetList<Text>(find.descendant(of: row, matching: find.byType(Text)))
      .last
      .data!;
}

void main() {
  for (final c in (_file['customers'] as List).cast<_Row>()) {
    final id = c['id'] as String;
    final balance = (c['balance'] as num).toDouble();
    testWidgets('$id: ${c['what']}', (t) async {
      t.view.physicalSize = const Size(400, 3000);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final sales = [
        for (final r in _rows('sales', (r) => r['shopId'] == id)) Sale.fromJson(r)
      ];
      final saleIds = {for (final s in sales) s.id};
      bool mine(_Row r) => r['client_id'] == id;
      final client =
          Client(id: id, name: 'Test Client', outstandingBalance: balance);
      await t.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => const TenantContext(
                userProfile: UserProfile(
                    id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
                tenant: Tenant(
                    id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
              )),
          clientsProvider.overrideWith((ref) async => [client]),
          invoicesProvider.overrideWith((ref) async =>
              [for (final r in _rows('invoices', mine)) Invoice.fromJson(r)]),
          recentSalesProvider.overrideWith((ref) async => sales),
          clientSalesProvider.overrideWith((ref, _) async => sales),
          clientPaymentsForClientProvider.overrideWith((ref, _) async =>
              [for (final r in _rows('client_payments', mine)) ClientPayment.fromJson(r)]),
          saleReceiptsForClientProvider.overrideWith((ref, _) async => _rows(
              'account_transactions', (r) => saleIds.contains(r['ref_id']))),
          clientMoneyBackProvider.overrideWith((ref, _) async => (
                returns: _rows('sales_returns', mine),
                refunds: [
                  for (final r in _rows('client_refunds', mine)) ClientRefund.fromMap(r)
                ],
              )),
          productsProvider.overrideWith((ref) async => []),
          businessProfileProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(home: ClientStatementSheet(client: client)),
      ));
      await t.pumpAndSettle();
      expect(_beside(t, 'Opening balance'), Money.inr(0));
      expect(_beside(t, 'Closing balance'), _owed(balance));
    });
  }
}
