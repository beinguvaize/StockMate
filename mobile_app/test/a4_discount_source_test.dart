// The A4 the phone draws takes the bill discount from what the open invoice
// already has. It must never make a read of its own.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

void main() {
  late int reads;
  late WidgetRef ref;
  setUp(() => reads = 0);

  Future<void> open(WidgetTester tester, {BillFacts? facts, double? listed, bool opened = true, bool list = true}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        billFactsProvider.overrideWith((ref, id) async { reads++; return facts; }),
        recentSalesProvider.overrideWith((ref) async =>
            [Sale.fromJson({'id': 'SAL-1', 'discount': listed, 'gst_after_discount': true, 'delivery_method': 'DELIVERY'})]),
      ],
      child: Consumer(builder: (_, r, _) {
        ref = r;
        if (list) r.watch(recentSalesProvider);
        // The return button's status: the read the screen makes when it opens.
        if (opened) r.watch(billFulfillmentProvider('SAL-1'));
        return const SizedBox();
      }),
    ));
    await tester.pumpAndSettle();
  }

  final invoice = Invoice(id: 'INV-SAL-1', saleId: 'SAL-1', grandTotal: 90);

  testWidgets('from the bill read when the invoice was opened: one read in all', (tester) async {
    await open(tester, facts: (fulfillment: 'FULFILLED', discount: 10, gstAfterDiscount: true, delivery: true));
    expect(await a4FactsOf(ref, invoice), (discount: 10.0, gstAfter: true, delivery: true));
    expect(ref.read(billFulfillmentProvider('SAL-1')).value, 'FULFILLED');
    expect(reads, 1);
  });

  testWidgets('no internet: from the sales list in memory', (tester) async {
    await open(tester, listed: 12);
    expect(await a4FactsOf(ref, invoice), (discount: 12.0, gstAfter: true, delivery: true));
  });

  testWidgets('known nowhere: unknown, and nothing is asked for', (tester) async {
    await open(tester, opened: false, list: false);
    expect(await a4FactsOf(ref, invoice), isNull);
    expect(ref.exists(recentSalesProvider), isFalse);
    expect(reads, 0);
    await open(tester); // listed without a discount figure (the phone's own copy)
    expect(await a4FactsOf(ref, invoice), isNull);
  });

  testWidgets('a sale row carries its own', (tester) async {
    await open(tester, opened: false);
    expect(await a4FactsOf(ref, Invoice(id: 'SAL-9', discount: 5)), (discount: 5.0, gstAfter: null, delivery: false));
  });
}
