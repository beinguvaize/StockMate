import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/features/accounts/presentation/providers/accounts_provider.dart';
import 'package:mobile_app/features/hr/data/models/employee.dart';
import 'package:mobile_app/features/hr/data/staff_advances.dart';
import 'package:mobile_app/features/hr/presentation/advances_screen.dart';
import 'package:mobile_app/features/hr/presentation/providers/hr_provider.dart';

/// The advance screens at real phone widths, with the server's rows as they
/// come back. Fails on any layout exception.
final _emp = Employee(id: 'e1', name: 'Test Person', role: 'Driver', status: 'ACTIVE', salary: 9000);

const _accounts = [
  AccountModel(id: 'acc1', name: 'Company Cash', type: 'CASH', balance: 14980, isDefault: true),
  AccountModel(id: 'acc2', name: 'Shop Bank', type: 'BANK', balance: 96200, isDefault: false),
];

EmployeeAdvances _data() => EmployeeAdvances(
      balance: AdvanceBalance.fromJson({
        'employee_id': 'e1', 'open_advances': 2, 'given': 5000, 'recovered': 1500,
        'outstanding': 3500, 'due_per_run': 1500, 'oldest_open_on': '2026-11-02',
      }),
      advances: [
        StaffAdvance.fromJson({
          'advance_id': 'a1', 'employee_id': 'e1', 'given_on': '2026-11-02', 'amount': 2000,
          'recovery_per_run': 500, 'account_id': 'acc2', 'note': 'Festival advance',
          'recovered': 500, 'outstanding': 1500, 'taken_back': 500, 'status': 'OPEN',
          'runs_to_clear': 3, 'editable': false, 'cancellable': false,
        }),
        StaffAdvance.fromJson({
          'advance_id': 'a2', 'employee_id': 'e1', 'given_on': '2026-11-18', 'amount': 3000,
          'recovery_per_run': 1000, 'account_id': 'acc1', 'note': 'Bike repair',
          'recovered': 0, 'outstanding': 3000, 'taken_back': 0, 'status': 'OPEN',
          'runs_to_clear': 3, 'editable': true, 'cancellable': true,
        }),
      ],
      history: newestFirst([
        AdvanceEvent.fromJson({'event_id': 'g1', 'advance_id': 'a1', 'employee_id': 'e1', 'event': 'GIVEN',
          'amount': 2000, 'on_date': '2026-11-02', 'recorded_at': '2026-11-02T05:00:00Z', 'account_id': 'acc2'}),
        AdvanceEvent.fromJson({'event_id': 'g2', 'advance_id': 'a2', 'employee_id': 'e1', 'event': 'GIVEN',
          'amount': 3000, 'on_date': '2026-11-18', 'recorded_at': '2026-11-18T12:45:00Z', 'account_id': 'acc1'}),
        AdvanceEvent.fromJson({'event_id': 'r1', 'advance_id': 'a1', 'employee_id': 'e1', 'event': 'RECOVERY',
          'amount': 500, 'on_date': '2026-11-30', 'recorded_at': '2026-11-23T10:40:00Z', 'payroll_id': 'run1',
          'run_period': '2026-11', 'advance_given_on': '2026-11-02'}),
      ]),
    );

Future<void> _pump(WidgetTester t, Widget home, {double width = 360, EmployeeAdvances? data}) async {
  t.view.physicalSize = Size(width, 800);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => null),
      accountsProvider.overrideWith((ref) async => _accounts),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      employeeAdvancesProvider.overrideWith((ref, id) async => data ?? _data()),
      monthPayRunProvider.overrideWith((ref) async => null),
    ],
    child: MaterialApp(home: home),
  ));
  await t.pump();
  await t.pump();
}

void main() {
  for (final w in [320.0, 360.0, 412.0]) {
    testWidgets('Advances lays out at ${w.toInt()}dp', (t) async {
      await _pump(t, AdvancesScreen(employee: _emp), width: w);
      expect(t.takeException(), isNull);
      expect(find.text('Festival advance'), findsOneWidget);
      expect(find.text('OPEN ADVANCES'), findsOneWidget);
      expect(find.text('Taken back in November run'), findsOneWidget);
    });
  }

  testWidgets('no advances yet', (t) async {
    await _pump(t, AdvancesScreen(employee: _emp), data: const EmployeeAdvances());
    expect(t.takeException(), isNull);
    expect(find.text('No advances'), findsOneWidget);
  });

  testWidgets('advance detail: recovery started is locked, not cancellable', (t) async {
    await _pump(t, AdvanceDetailScreen(employee: _emp, advanceId: 'a1'), width: 320);
    expect(t.takeException(), isNull);
    expect(find.text('Being taken back'), findsOneWidget);
    expect(find.text('Cancel advance'), findsNothing);
    await t.scrollUntilVisible(find.textContaining('locked because'), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.textContaining('locked because'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('advance detail: nothing taken back can be cancelled', (t) async {
    await _pump(t, AdvanceDetailScreen(employee: _emp, advanceId: 'a2'));
    expect(t.takeException(), isNull);
    expect(find.text('Pending'), findsOneWidget);
    expect(find.text('Cancel advance'), findsOneWidget);
  });

  testWidgets('give advance sheet lays out and needs an amount', (t) async {
    await _pump(t, Builder(builder: (c) => Scaffold(
          body: Center(child: TextButton(
              onPressed: () => showGiveAdvanceSheet(c, employee: _emp, current: _data()),
              child: const Text('open'))))), width: 320);
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('Give Advance'), findsOneWidget);
    expect(find.textContaining('already owes'), findsOneWidget);
    expect(find.text('Type an amount'), findsOneWidget);
    expect(find.text('Company Cash'), findsOneWidget);
  });
}
