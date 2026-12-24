// Owner (Dec 2026): no GST rate is assumed. A new expense's GST rate starts
// at 0% (it was 18%), still visible and changeable; a saved rate reopens as
// itself. Same as the web expense form.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/finance/data/models/expense.dart';
import 'package:mobile_app/features/finance/presentation/add_expense_screen.dart';
import 'package:mobile_app/features/finance/presentation/providers/finance_provider.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart'
    show posStoresProvider;

void main() {
  test('no saved rate starts at 0, never 18', () {
    expect(expenseInitialGstRate(null), '0');
    expect(expenseInitialGstRate(0), '0');
  });

  test('a saved rate reopens as itself', () {
    expect(expenseInitialGstRate(18), '18');
    expect(expenseInitialGstRate(5), '5');
    expect(expenseInitialGstRate(0.25), '0.25');
  });

  testWidgets('the 0% chip is offered and picked, 18% is only an option',
      (t) async {
    t.view.physicalSize = const Size(412, 2400);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => null),
        posStoresProvider.overrideWith((ref) async => const []),
        customExpenseCategoriesProvider.overrideWith((ref) async => const []),
      ],
      // A claimable expense with no saved rate opens the GST section.
      child: MaterialApp(
          home: AddExpenseScreen(
              expense: Expense(
                  id: 'e1', category: 'Food', amount: 100, vendorGstin: '29ABCDE1234F1Z5'))),
    ));
    final handle = t.ensureSemantics();
    await t.pump();
    final zero = find.bySemanticsLabel('0%');
    final eighteen = find.bySemanticsLabel('18%');
    expect(zero, findsOneWidget);
    expect(eighteen, findsOneWidget);
    expect(t.getSemantics(zero), isSemantics(isSelected: true));
    expect(t.getSemantics(eighteen), isSemantics(isSelected: false));
    handle.dispose();
  });
}
