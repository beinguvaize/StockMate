// The server answers 1,000 rows a request. The phone's reports read every row,
// or say they could not: never a total of part of them.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/reports/data/read_all_rows.dart';
import 'package:mobile_app/features/reports/data/reports_data_service.dart';
import 'package:mobile_app/features/reports/presentation/reports_screen.dart';
import 'package:mobile_app/features/reports/presentation/sales_summary_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/report_server.dart';

final _today = DateTime.now()
    .toUtc()
    .add(const Duration(hours: 5, minutes: 30))
    .toIso8601String()
    .split('T')
    .first;

List<Map<String, dynamic>> _rows(int n) => [
  for (var i = 0; i < n; i++)
    {
      'id': 'r${i.toString().padLeft(5, '0')}',
      'date': _today,
      'invoice_date': _today,
      'totalAmount': 100,
      'totalCogs': 0,
      'total_amount': 1,
      'amount': 1,
      'items': const [],
    },
];

bool _thirdSalesPage(Uri u) =>
    u.pathSegments.last == 'sales' &&
    u.queryParameters['offset'] == '${2 * reportPageSize}';

Future<void> _pump(WidgetTester t, Widget screen) async {
  t.view.physicalSize = const Size(600, 2600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    ProviderScope(
      overrides: [tenantContextProvider.overrideWith((ref) async => owner)],
      child: MaterialApp(home: screen),
    ),
  );
  for (var i = 0; i < 40; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await initReportServer();
  });
  setUp(() {
    failRead = null;
    tables
      ..clear()
      ..addAll({
        for (final t in [
          'sales',
          'invoices',
          'purchases',
          'expenses',
          'clients',
          'suppliers',
          'products',
          'sales_returns',
        ])
          t: _rows(2300),
      });
  });

  test('every report list is read to the end', () async {
    final s = ReportsDataService();
    const t = 'T1';
    final reads = <String, Future<List>>{
      'sales': s.fetchSales(tenantId: t, from: _today, to: _today),
      'invoices': s.fetchInvoices(tenantId: t, from: _today, to: _today),
      'purchases': s.fetchPurchases(tenantId: t, from: _today, to: _today),
      'expenses': s.fetchExpenses(tenantId: t, from: _today, to: _today),
      'clients': s.fetchClients(tenantId: t),
      'suppliers': s.fetchSuppliers(tenantId: t),
      'products': s.fetchProducts(tenantId: t),
    };
    for (final e in reads.entries) {
      expect((await e.value).length, 2300, reason: e.key);
    }
  });

  test('a failed third page is an error, not 2,000 bills', () async {
    failRead = _thirdSalesPage;
    await expectLater(
      ReportsDataService().fetchSales(tenantId: 'T1', from: _today, to: _today),
      throwsA(
        predicate((e) => '$e'.contains('Could not read all bills: 2000 read')),
      ),
    );
  });

  // Whole screens: 2 rows an answer, 5 rows a table, so 500 in all of bills.
  // (Real pages are decoded off the widget test's clock.)
  group('on screen', () {
    setUp(() {
      reportPageSize = serverCap = 2;
      for (final rows in tables.values) {
        rows.removeRange(5, rows.length);
      }
    });
    tearDown(() => reportPageSize = serverCap = 1000);

    testWidgets('the reports summary adds up every bill', (t) async {
      await _pump(t, const ReportsScreen());
      expect(find.textContaining('₹500'), findsWidgets);
    });

    testWidgets('the summary says it could not read, and shows no total', (
      t,
    ) async {
      failRead = _thirdSalesPage;
      await _pump(t, const ReportsScreen());
      expect(find.textContaining('Could not read all bills'), findsOneWidget);
      expect(find.textContaining('₹400'), findsNothing);
      expect(find.textContaining('Revenue'), findsNothing);
    });

    testWidgets('returns that could not be read are said, not left out', (
      t,
    ) async {
      failRead = (u) => u.pathSegments.last == 'sales_returns';
      await _pump(t, const ReportsScreen());
      expect(
        find.textContaining('Returns · could not be read'),
        findsOneWidget,
      );
    });

    testWidgets('a report screen says it could not read all bills', (t) async {
      failRead = _thirdSalesPage;
      await _pump(t, const SalesSummaryScreen());
      expect(find.textContaining('Could not read all bills'), findsOneWidget);
      expect(find.textContaining('₹400'), findsNothing);
    });
  });
}
