// A report reads its figures again when it is opened, on a pull down and once
// after Sync now. The old figures stay until all the new ones are in, and when
// they cannot be read.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/sync/sync_control.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/inventory_report_screen.dart';
import 'package:mobile_app/features/reports/presentation/reports_screen.dart';
import 'package:mobile_app/features/reports/presentation/sales_summary_screen.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_reads.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/report_server.dart';

final _today = DateTime.now()
    .toUtc()
    .add(const Duration(hours: 5, minutes: 30))
    .toIso8601String()
    .split('T')
    .first;

Map<String, dynamic> _bill(num amount) => {
      'id': 'S$amount',
      'date': _today,
      'totalAmount': amount,
      'totalCogs': 0,
      'items': const [],
    };

/// The table reads made, by table.
final _made = <String, int>{};
final _failing = <String>{};

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 15; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// A page with a button that opens [screen], as the app does.
Future<ProviderContainer> _app(WidgetTester t, Widget screen,
    {List<Override> overrides = const []}) async {
  t.view.physicalSize = const Size(600, 2600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => owner),
      ...overrides,
    ],
    child: MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () => Navigator.push(
              c, MaterialPageRoute(builder: (_) => screen)),
          child: const Text('open'),
        ),
      ),
    ),
  ));
  return ProviderScope.containerOf(t.element(find.text('open')));
}

Future<void> _open(WidgetTester t) async {
  await t.tap(find.text('open'));
  await _settle(t);
}

Future<void> _back(WidgetTester t) async {
  t.state<NavigatorState>(find.byType(Navigator)).pop();
  await _settle(t);
}

final _before = find.byKey(const Key('report-from-before'));
final _again = find.byKey(const Key('report-read-again'));
final _refreshing = find.byKey(const Key('report-refreshing'));

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await initReportServer();
  });
  setUp(() {
    _made.clear();
    _failing.clear();
    failRead = (u) {
      final table = u.pathSegments.last;
      _made[table] = (_made[table] ?? 0) + 1;
      return _failing.contains(table);
    };
    tables
      ..clear()
      ..['sales'] = [_bill(100)];
  });

  testWidgets('opened a second time, it shows the bill made meanwhile', (t) async {
    await _app(t, const SalesSummaryScreen());
    await _open(t);
    expect(find.textContaining('₹100'), findsWidgets);
    expect(_made['sales'], 1);
    await _back(t);
    tables['sales']!.add(_bill(250));
    await _open(t);
    expect(find.textContaining('₹350'), findsWidgets);
    expect(_made['sales'], 2);
  });

  testWidgets('a pull down reads once', (t) async {
    await _app(t, const SalesSummaryScreen());
    await _open(t);
    tables['sales']!.add(_bill(250));
    await t.fling(find.byType(ListView).first, const Offset(0, 1500), 3000);
    await _settle(t);
    expect(find.textContaining('₹350'), findsWidgets);
    expect(_made['sales'], 2);
  });

  testWidgets('Sync now reads the open report once', (t) async {
    final c = await _app(t, const SalesSummaryScreen());
    await _open(t);
    tables['sales']!.add(_bill(250));
    c.read(syncNowDoneProvider.notifier).state++;
    await _settle(t);
    expect(find.textContaining('₹350'), findsWidgets);
    expect(_made['sales'], 2);
  });

  testWidgets('a failed read keeps the old figures, says so, and tries again', (t) async {
    await _app(t, const SalesSummaryScreen());
    await _open(t);
    await _back(t);
    _failing.add('sales');
    tables['sales']!.add(_bill(250));
    await _open(t);
    expect(find.textContaining('₹100'), findsWidgets);
    expect(_before, findsOneWidget);
    _failing.clear();
    await t.tap(_again);
    await _settle(t);
    expect(find.textContaining('₹350'), findsWidgets);
    expect(_before, findsNothing);
  });

  testWidgets('a first read that failed is tried again by its button, and when opened again', (t) async {
    await _app(t, const SalesSummaryScreen());
    _failing.add('sales');
    await _open(t);
    expect(find.textContaining('Could not load this report'), findsOneWidget);
    await t.tap(_again);
    await _settle(t);
    expect(_made['sales'], 2);
    await _back(t);
    _failing.clear();
    await _open(t);
    expect(find.textContaining('₹100'), findsWidgets);
    expect(_before, findsNothing);
  });

  testWidgets('the Reports page: one open is one round of its five reads', (t) async {
    await _app(t, const ReportsScreen());
    await _open(t);
    const own = ['sales', 'expenses', 'purchases', 'sales_returns', 'products'];
    final first = {for (final k in own) k: _made[k]};
    await _back(t);
    tables['sales']!.add(_bill(250));
    await _open(t);
    expect(find.textContaining('₹350'), findsWidgets);
    for (final k in own) {
      expect(_made[k]! - first[k]!, 1, reason: k);
    }
  });

  testWidgets('while it reads again a line says the figures are from before', (t) async {
    Completer<List<Map<String, dynamic>>>? slow = Completer();
    await _app(t, const SalesSummaryScreen(), overrides: [
      reportSalesProvider.overrideWith((ref, p) => slow?.future ?? Future.value([_bill(350)])),
    ]);
    await _open(t);
    expect(_refreshing, findsNothing); // a first read has no figures from before
    slow.complete([_bill(100)]);
    await _settle(t);
    expect(_refreshing, findsNothing);
    await _back(t);
    slow = Completer();
    await _open(t);
    expect(find.textContaining('₹100'), findsWidgets);
    expect(_refreshing, findsOneWidget);
    slow.completeError('no answer');
    await _settle(t);
    expect([_refreshing.evaluate().length, _before.evaluate().length], [0, 1]);
    slow = Completer();
    await t.tap(_again);
    await _settle(t);
    expect([_refreshing.evaluate().length, _before.evaluate().length], [0, 1]); // its own button says Reading…
    slow.complete([_bill(350)]);
    await _settle(t);
    expect(find.textContaining('₹350'), findsWidgets);
    expect([_refreshing.evaluate().length, _before.evaluate().length], [0, 0]);
  });

  testWidgets('two reads: the figures change together, and one failure keeps both', (t) async {
    var stock = 1;
    Completer<List<Map<String, dynamic>>>? slow;
    final c = await _app(t, const InventoryReportScreen(), overrides: [
      reportProductsProvider.overrideWith((ref, p) async => [
            {'id': 'P1', 'name': 'Rice', 'stock': stock, 'costPrice': 10, 'sellingPrice': 12}
          ]),
      reportSalesProvider.overrideWith((ref, p) => slow?.future ?? Future.value(const [])),
    ]);
    await _open(t);
    expect(find.textContaining('₹10'), findsWidgets);
    slow = Completer();
    stock = 7;
    c.read(syncNowDoneProvider.notifier).state++;
    await _settle(t);
    expect(find.textContaining('₹70'), findsNothing); // the bills are not in yet
    expect(find.textContaining('₹10'), findsWidgets);
    expect(_refreshing, findsOneWidget);
    slow.completeError('no answer');
    await _settle(t);
    expect(find.textContaining('₹70'), findsNothing);
    expect(_before, findsOneWidget);
    slow = null;
    await t.tap(_again);
    await _settle(t);
    expect(find.textContaining('₹70'), findsWidgets);
    expect(_before, findsNothing);
    expect(find.byType(ReportReads), findsOneWidget);
  });
}
