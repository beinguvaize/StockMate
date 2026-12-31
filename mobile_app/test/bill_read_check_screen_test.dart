// Boards pgst-07 / 08: the bill reader's check screen.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/purchases/data/bill_read.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:mobile_app/features/purchases/presentation/bill_read_check_screen.dart';

ReadBill _bill(double biscuitRate) => ReadBill.fromJson({
      'supplier_name': 'Test Wholesale',
      'gstin': '32AAKFM4821C1ZQ',
      'invoice_no': 'TW/0418',
      'date': '2026-12-04',
      'items': [
        {'name': 'Rice 5 kg', 'qty': 20, 'rate': 450, 'tax_rate': 5, 'amount': 9000},
        {'name': 'Oil 1 L', 'qty': 24, 'rate': 135, 'tax_rate': 5, 'amount': 3240},
        {'name': 'Toothpaste', 'qty': 36, 'rate': 85, 'tax_rate': 18, 'amount': 3060},
        {'name': 'Biscuits', 'qty': 10, 'rate': 120, 'tax_rate': biscuitRate, 'amount': 1200},
      ],
      'taxable': 16500,
      'cgst': 689.40,
      'sgst': 689.40,
      'igst': 0,
      'total': 17878.80,
    });

const _shop = PurchaseGstShop(
    taxMode: 'EXCLUSIVE', registration: GstRegistration.regular, homeState: '32');

void main() {
  Future<List<double?>?> pump(WidgetTester t, ReadBill bill,
      {Future<void> Function()? act}) async {
    t.view.physicalSize = const Size(390, 1400);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    List<double?>? popped;
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () async {
                popped = await Navigator.push<List<double?>>(
                    ctx,
                    MaterialPageRoute(
                        builder: (_) => BillReadCheckScreen(
                            bill: bill,
                            shop: _shop,
                            supplierName: 'Test Wholesale',
                            matchedByGstin: true)));
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    if (act != null) await act();
    return popped;
  }

  testWidgets('matches: bill no read, verdict green, "Looks right: next" returns the rates',
      (t) async {
    await pump(t, _bill(18));
    expect(find.text('Check what was read'), findsOneWidget);
    expect(find.text('TW/0418'), findsOneWidget);
    expect(find.text('matched by GSTIN'), findsOneWidget);
    expect(find.text('Matches the bill. The GST rates are used as read.'), findsOneWidget);
    await t.tap(find.text('Looks right: next'));
    await t.pumpAndSettle();
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('differs: "Fix a rate first"; fixing the misread rate makes it match',
      (t) async {
    await pump(t, _bill(12));
    expect(find.text('Fix a rate first'), findsOneWidget);
    expect(find.textContaining('GST is ₹72.00 less than the bill'), findsOneWidget);
    // The misread line's chip.
    await t.tap(find.text('GST 12%'));
    await t.pumpAndSettle();
    expect(find.text('GST on Biscuits'), findsOneWidget);
    await t.tap(find.text('18%'));
    await t.pump();
    await t.tap(find.text('Use 18%'));
    await t.pumpAndSettle();
    expect(find.text('Looks right: next'), findsOneWidget);
    expect(find.text('Matches the bill. The GST rates are used as read.'), findsOneWidget);
  });

  testWidgets('differs: "Use as read" still goes on, after asking', (t) async {
    await pump(t, _bill(12));
    await t.tap(find.text('Fix a rate first'));
    await t.pumpAndSettle();
    expect(find.text('Totals do not match the bill'), findsOneWidget);
    await t.tap(find.text('Use as read'));
    await t.pumpAndSettle();
    expect(find.text('open'), findsOneWidget);
  });
}
