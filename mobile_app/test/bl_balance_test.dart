import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart' show owedWithThisBill;

// Approved mockups client-balance 1-5: one figure, three words, one colour
// rule, the same half-rupee threshold as the clients list.
Future<void> _pump(WidgetTester t, Widget w) => t.pumpWidget(
    MaterialApp(home: Scaffold(body: Center(child: SizedBox(width: 340, child: w)))));

String _text(WidgetTester t, Key k) => t.widget<Text>(find.byKey(k)).data!;
Color? _colour(WidgetTester t, Key k) => t.widget<Text>(find.byKey(k)).style?.color;

void main() {
  test('state and words: owes / advance / settled within half a rupee', () {
    expect(blBalanceState(18450), BlBalanceState.owes);
    expect(blBalanceState(-2000), BlBalanceState.advance);
    expect(blBalanceState(0.5), BlBalanceState.settled);
    expect(blBalanceState(-0.4), BlBalanceState.settled);
    expect(blBalanceAbs(-2000), 2000);
    expect(blBalanceWord(BlBalanceState.owes), 'Owes you');
    expect(blBalanceWord(BlBalanceState.advance), 'Advance');
    expect(blBalanceWord(BlBalanceState.settled), 'Settled');
    expect(blBalanceLabel(-2000), 'Advance 2,000 rupees');
  });

  testWidgets('BlBalance: red figure + Owes you; green + Advance; Settled has no figure', (t) async {
    await _pump(t, const BlBalance(18450));
    expect(_text(t, const Key('bl-balance-figure')), '₹18,450');
    expect(_text(t, const Key('bl-balance-word')), 'Owes you');
    expect(_colour(t, const Key('bl-balance-figure')), Bl.redDeep);
    await _pump(t, const BlBalance(-2000));
    expect(_text(t, const Key('bl-balance-figure')), '₹2,000');
    expect(_text(t, const Key('bl-balance-word')), 'Advance');
    expect(_colour(t, const Key('bl-balance-figure')), blAdvanceGreen);
    await _pump(t, const BlBalance(0.3));
    expect(find.byKey(const Key('bl-balance-figure')), findsNothing);
    expect(_text(t, const Key('bl-balance-word')), 'Settled');
  });

  testWidgets('BlBalanceCard: the word as a label, the figure, never a minus', (t) async {
    await _pump(t, const BlBalanceCard(-2000));
    expect(find.text('ADVANCE'), findsOneWidget);
    expect(find.text('₹2,000'), findsOneWidget);
    expect(find.textContaining('-'), findsNothing);
    await _pump(t, const BlBalanceCard(18450, caption: '3 unpaid bills'));
    expect(find.text('OWES YOU'), findsOneWidget);
    expect(find.text('3 unpaid bills'), findsOneWidget);
  });

  testWidgets('BlBalanceStrip: owes now and after this bill (balance + bill)', (t) async {
    await _pump(t, const BlBalanceStrip(balance: 18450, billTotal: 3240));
    expect(find.text('OWES YOU'), findsOneWidget);
    expect(find.text('₹18,450'), findsOneWidget);
    expect(find.text('AFTER THIS BILL'), findsOneWidget);
    expect(find.text('₹21,690'), findsOneWidget);
    await _pump(t, const BlBalanceStrip(balance: -2000, billTotal: 1500));
    expect(find.text('ADVANCE AFTER'), findsOneWidget);
    expect(find.text('₹500'), findsOneWidget);
  });

  // Checkout, variants as drawn. "After" is owedWithThisBill, as the sheet passes it.
  Future<void> account(WidgetTester t, double owes, double bill, double? typed, bool credit) {
    final paying = (typed == null ? (credit ? 0.0 : bill) : typed).clamp(0.0, bill).toDouble();
    return _pump(t, BlClientAccount(
        owes: owes, bill: bill, paying: paying,
        after: owedWithThisBill(owes, bill, typed, credit: credit)));
  }

  testWidgets('Client account: the drawing (owes 18,450, bill 3,240, 1,000 now)', (t) async {
    await account(t, 18450, 3240, 1000, true);
    expect(_text(t, const Key('ca-now')), '₹18,450');
    expect(_text(t, const Key('ca-bill')), '+ ₹3,240');
    expect(_text(t, const Key('ca-paying')), '− ₹1,000');
    expect(_text(t, const Key('ca-after-label')), 'WILL OWE YOU AFTER');
    expect(_text(t, const Key('ca-after')), '₹20,690');
    expect(_text(t, const Key('ca-note')), '₹2,240 more than now');
  });

  testWidgets('A paid in full: no change · B nothing paid: all on account', (t) async {
    await account(t, 18450, 3240, null, false);
    expect(_text(t, const Key('ca-after')), '₹18,450');
    expect(_text(t, const Key('ca-note')), 'No change');
    await account(t, 18450, 3240, null, true);
    expect(_text(t, const Key('ca-paying')), '− ₹0');
    expect(_text(t, const Key('ca-after')), '₹21,690');
    expect(_text(t, const Key('ca-note')), '₹3,240 more than now');
  });

  testWidgets('C advance covers the bill · D advance runs out', (t) async {
    await account(t, -2000, 1500, null, true);
    expect(_text(t, const Key('ca-after-label')), 'ADVANCE LEFT AFTER');
    expect(_text(t, const Key('ca-after')), '₹500');
    expect(_text(t, const Key('ca-note')), '₹1,500 used');
    expect(_colour(t, const Key('ca-after')), blAdvanceGreen);
    await account(t, -2000, 3240, null, true);
    expect(_text(t, const Key('ca-after-label')), 'WILL OWE YOU AFTER');
    expect(_text(t, const Key('ca-after')), '₹1,240');
    expect(_text(t, const Key('ca-note')), 'Advance used up');
    expect(_colour(t, const Key('ca-after')), Bl.redDeep);
  });

  testWidgets('cash over the bill: paying now counts at most the bill', (t) async {
    await account(t, 18450, 3240, 5000, false);
    expect(_text(t, const Key('ca-paying')), '− ₹3,240');
    expect(_text(t, const Key('ca-after')), '₹18,450');
  });

  testWidgets('advance untouched: grey footer', (t) async {
    await account(t, -2000, 3240, null, false);
    expect(_text(t, const Key('ca-after-label')), 'ADVANCE LEFT AFTER');
    expect(_colour(t, const Key('ca-after')), blSettledGrey);
  });

  test('the five screens use the shared widgets; walk-in gets none', () {
    String src(String p) => File(p).readAsStringSync();
    final sale = src('lib/features/sales/presentation/add_sale_screen.dart');
    expect(sale, contains('if (_selectedClient != null)\n                  Padding('));
    expect(sale, contains('BlBalanceStrip('));
    expect(sale, contains('if (client != null) ...[\n          const SizedBox(height: 10),\n          BlClientAccount('));
    expect(sale, contains('after: owedWithThisBill(owes, _netTotal, _effectivePaid, credit: credit)'));
    expect(sale, isNot(contains('already owes')));
    expect(src('lib/features/clients_suppliers/presentation/crm_screen.dart'), contains('BlBalance(owed'));
    expect(src('lib/features/clients_suppliers/presentation/client_detail_sheet.dart'), contains('BlBalanceCard('));
    expect(src('lib/features/cash_collection/presentation/cash_collection_screen.dart'), contains('BlBalanceCard(owed)'));
  });

  // 360 wide, text scale 1.0 / 1.3 / 2.0, 8-digit amounts, a long name: no
  // overflow (flutter_test fails the test on any RenderFlex overflow).
  for (final scale in [1.0, 1.3, 2.0]) {
    testWidgets('no overflow at 360 wide, text x$scale, 8-digit amounts', (t) async {
      t.view.physicalSize = const Size(360, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 1600), textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(children: [
                  const Text('Sri Venkateshwara Wholesale Provision and General Stores Pvt Ltd'),
                  const BlBalanceStrip(balance: 98765432, billTotal: 12345678),
                  const SizedBox(height: 8),
                  const BlBalanceCard(-98765432,
                      caption: '128 bills · limit ₹99,00,000 · ₹12,34,568 left'),
                  const SizedBox(height: 8),
                  BlClientAccount(
                      owes: 98765432,
                      bill: 12345678,
                      paying: 1234567,
                      after: owedWithThisBill(98765432, 12345678, 1234567, credit: false)),
                ]),
              ),
            ),
          ),
        ),
      ));
      expect(t.takeException(), isNull);
      expect(_text(t, const Key('ca-after')), '₹10,98,76,543');
    });
  }

  test('New-sale strip uses the checkout total (saleTotals), not the line subtotal', () {
    final sale = File('lib/features/sales/presentation/add_sale_screen.dart').readAsStringSync();
    expect(sale, contains('billTotal: _billTotal,'));
    expect(sale, contains('double get _billTotal => saleTotals('));
    // Watched (rebuilds when the profile loads), and only ever read in build.
    expect(sale, contains("_cart, ref.watch(tenantProfileProvider).valueOrNull?['tax_mode'] as String?, 0)"));
    expect('_billTotal'.allMatches(sale).length, 2);
  });
}
