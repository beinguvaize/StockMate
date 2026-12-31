// Report date ranges and their pickers run to the shop's (India) day, not the
// phone's date.
//
// The real report screens, with the phone's clock fixed at instants either
// side of India midnight and of the phone's own midnight, across a month end.
// Run this file with TZ=Asia/Kolkata, America/Halifax and Pacific/Auckland.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/features/reports/presentation/ap_aging_screen.dart';
import 'package:mobile_app/features/reports/presentation/ar_aging_screen.dart';
import 'package:mobile_app/features/reports/presentation/expenses_report_screen.dart';
import 'package:mobile_app/features/reports/presentation/gstr1_screen.dart';
import 'package:mobile_app/features/reports/presentation/gstr3b_screen.dart';
import 'package:mobile_app/features/reports/presentation/inventory_report_screen.dart';
import 'package:mobile_app/features/reports/presentation/purchases_report_screen.dart';
import 'package:mobile_app/features/reports/presentation/reports_screen.dart';
import 'package:mobile_app/features/reports/presentation/sales_summary_screen.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_widgets.dart';
import 'package:mobile_app/features/reports/presentation/widgets/aging_report_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/report_server.dart';

/// (name, the instant, the shop's day then)
final _instants = [
  ('a minute before India midnight', DateTime.utc(2026, 3, 31, 18, 29), DateTime(2026, 3, 31)),
  ('a minute after India midnight', DateTime.utc(2026, 3, 31, 18, 31), DateTime(2026, 4, 1)),
  ('a minute before Halifax midnight', DateTime.utc(2026, 4, 1, 2, 59), DateTime(2026, 4, 1)),
  ('a minute after Halifax midnight', DateTime.utc(2026, 4, 1, 3, 1), DateTime(2026, 4, 1)),
  ('a minute before Auckland midnight', DateTime.utc(2026, 3, 31, 10, 59), DateTime(2026, 3, 31)),
  ('a minute after Auckland midnight', DateTime.utc(2026, 3, 31, 11, 1), DateTime(2026, 3, 31)),
];

String _iso(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

const _months = ['January', 'February', 'March', 'April'];

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 150));
  }
}

Future<void> _pump(WidgetTester t, Widget screen) async {
  t.view.physicalSize = const Size(600, 2600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [tenantContextProvider.overrideWith((ref) async => owner)],
    child: MaterialApp(home: screen),
  ));
  await _settle(t);
}

/// The range pill's picker runs to [day].
Future<void> _rangePicker(WidgetTester t, DateTime day) async {
  await t.tap(find.bySemanticsLabel(RegExp('^Dates, ')));
  await _settle(t);
  expect(t.takeException(), isNull);
  final d = t.widget<DateRangePickerDialog>(find.byType(DateRangePickerDialog));
  expect(d.lastDate, day);
  expect(d.currentDate, day);
  expect(d.initialDateRange!.end, day);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initReportServer();
  });
  setUp(() {
    asked.clear();
    tables.clear();
  });
  tearDown(() => phoneNow = DateTime.now);

  // Halifax put its clocks forward on 8 March 2026, Auckland back on 5 April.
  for (final end in [DateTime(2026, 3, 10), DateTime(2026, 4, 7)]) {
    testWidgets('the seven day bars are seven calendar days up to ${_iso(end)}', (t) async {
      final handle = t.ensureSemantics();
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ReportDayBars(
                  byDate: const {},
                  range: DateTimeRange(start: end, end: end)))));
      final label = t.getSemantics(find.byType(ReportDayBars)).label;
      expect([for (final m in RegExp(r'(\d+) [A-Z]').allMatches(label)) int.parse(m[1]!)],
          [for (var i = 6; i >= 0; i--) DateTime(end.year, end.month, end.day - i).day]);
      handle.dispose();
    });
  }

  for (final (name, instant, day) in _instants) {
    String back(int n) => _iso(DateTime(day.year, day.month, day.day - n));
    String range(String table, int days) => '$table gte.${back(days - 1)} lte.${_iso(day)}';

    group(name, () {
      setUp(() => phoneNow = () => instant.toLocal());

      for (final (title, screen, table) in <(String, Widget, String)>[
        ('Reports', const ReportsScreen(), 'sales'),
        ('Sales Summary', const SalesSummaryScreen(), 'sales'),
        ('Expenses', const ExpensesReportScreen(), 'expenses'),
        ('Purchases', const PurchasesReportScreen(), 'purchases'),
      ]) {
        testWidgets('$title: 30 and 7 days end on the shop day', (t) async {
          await _pump(t, screen);
          expect(asked, contains(range(table, 30)));
          await t.tap(find.bySemanticsLabel('Last 7 days'));
          await _settle(t);
          expect(asked, contains(range(table, 7)));
          await _rangePicker(t, day);
        });
      }

      testWidgets('Stock: the last 31 days end on the shop day', (t) async {
        tables['products'] = [
          {'id': 'P1', 'name': 'Rice', 'stock': 5, 'costPrice': 10, 'sellingPrice': 12}
        ];
        await _pump(t, const InventoryReportScreen());
        expect(asked, contains(range('sales', 31)));
      });

      for (final (title, screen, table, row) in <(String, Widget, String, Map<String, dynamic>)>[
        ('Money to collect', const ArAgingScreen(), 'invoices',
          {'id': 'I1', 'client_id': 'C1', 'client_name': 'A', 'grand_total': 100}),
        ('Money to pay', const ApAgingScreen(), 'purchases',
          {'id': 'B1', 'supplier_id': 'S1', 'supplier_name': 'B', 'total_amount': 100, 'payment_type': 'CREDIT'}),
      ]) {
        testWidgets('$title: ages counted to the shop day', (t) async {
          tables[table] = [
            {...row, 'date': _iso(day), 'due_date': back(31)},
          ];
          // A purchase falls due 30 days after its date.
          if (table == 'purchases') tables[table]!.single['date'] = back(61);
          await _pump(t, screen);
          final docs = t.widget<AgingReportView>(find.byType(AgingReportView)).docs;
          expect([for (final d in docs) (d.daysOverdue, d.bucket)], [(31, '31-60')]);
          await _rangePicker(t, day);
        });
      }

      testWidgets('Money to collect: a cancelled invoice is not in it', (t) async {
        final row = {'client_id': 'C1', 'client_name': 'A', 'grand_total': 100,
          'payment_status': 'UNPAID', 'date': _iso(day), 'due_date': back(31)};
        tables['invoices'] = [
          {...row, 'id': 'I1', 'invoice_number': 'N1', 'status': 'CANCELLED'},
          {...row, 'id': 'I2', 'invoice_number': 'N2', 'status': 'ISSUED'},
        ];
        await _pump(t, const ArAgingScreen());
        final docs = t.widget<AgingReportView>(find.byType(AgingReportView)).docs;
        expect([for (final d in docs) d.docNo], ['N2']);
      });

      for (final (title, screen, rpc) in <(String, Widget, String)>[
        ('GSTR-1', const Gstr1Screen(), 'get_gstr1_outward'),
        ('GSTR-3B', const Gstr3bScreen(), 'get_gstr3b_outward'),
      ]) {
        testWidgets('$title opens on the shop month, with no next month', (t) async {
          await _pump(t, screen);
          expect(find.text('${_months[day.month - 1]} ${day.year}'), findsOneWidget);
          final last = _iso(DateTime(day.year, day.month + 1, 0));
          expect(asked, contains('$rpc ${_iso(DateTime(day.year, day.month, 1))} $last'));
          // Next month is off.
          await t.tap(find.bySemanticsLabel('Next month'), warnIfMissed: false);
          await _settle(t);
          expect(find.text('${_months[day.month - 1]} ${day.year}'), findsOneWidget);
        });
      }
    });
  }
}
