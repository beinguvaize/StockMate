import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/shop_text_style.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/add_supplier_screen.dart';

/// The shop's Text style on screen: a `cased` BlField puts its text in the
/// style when the user leaves it (never while typing), and a NEVER field
/// (GSTIN, email, phone, barcode) is left exactly as typed.
void main() {
  tearDown(() => ShopTextStyle.current = 'proper');

  TextField fieldIn(WidgetTester t, String label) => t.widget<TextField>(find.descendant(
      of: find.ancestor(of: find.text(label), matching: find.byType(BlField)),
      matching: find.byType(TextField)));

  Future<void> typeThenLeave(WidgetTester t, String label, String text, String next) async {
    await t.enterText(find.descendant(
        of: find.ancestor(of: find.text(label), matching: find.byType(BlField)),
        matching: find.byType(TextField)), text);
    await t.pump();
    // Still focused: nothing changes while typing.
    expect(fieldIn(t, label).controller!.text, text);
    await t.tap(find.descendant(
        of: find.ancestor(of: find.text(next), matching: find.byType(BlField)),
        matching: find.byType(TextField)));
    await t.pump();
  }

  group('BlField', () {
    Future<Map<String, TextEditingController>> pump(WidgetTester t) async {
      final c = {
        'Name': TextEditingController(),
        'GSTIN': TextEditingController(),
        'Barcode': TextEditingController(),
      };
      final seen = <String>[];
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(children: [
            BlField(label: 'Name', controller: c['Name'], cased: true, onChanged: seen.add),
            BlField(label: 'GSTIN', controller: c['GSTIN']),
            BlField(label: 'Barcode', controller: c['Barcode']),
          ]),
        ),
      ));
      return c;
    }

    testWidgets('a cased field is put in Proper Case on leaving it', (t) async {
      final c = await pump(t);
      await typeThenLeave(t, 'Name', '  PARLE G BISCUIT 500 ML ', 'GSTIN');
      expect(c['Name']!.text, 'Parle G Biscuit 500 ml');
    });

    testWidgets('it follows the shop style: UPPER CASE and As typed', (t) async {
      final c = await pump(t);
      ShopTextStyle.current = 'upper';
      await typeThenLeave(t, 'Name', 'ravi kumar', 'GSTIN');
      expect(c['Name']!.text, 'RAVI KUMAR');
      ShopTextStyle.current = 'as_typed';
      await typeThenLeave(t, 'Name', 'rAVI', 'GSTIN');
      expect(c['Name']!.text, 'rAVI');
    });

    testWidgets('GSTIN and barcode are never touched', (t) async {
      final c = await pump(t);
      await typeThenLeave(t, 'GSTIN', '29abcde1234f1z5', 'Barcode');
      await typeThenLeave(t, 'Barcode', '8901262010016 ab', 'Name');
      expect(c['GSTIN']!.text, '29abcde1234f1z5');
      expect(c['Barcode']!.text, '8901262010016 ab');
    });
  });

  group('Add supplier screen', () {
    testWidgets('name is cased; phone and email are left as typed', (t) async {
      t.view.physicalSize = const Size(412, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [tenantContextProvider.overrideWith((ref) async => null)],
        child: const MaterialApp(home: AddSupplierScreen()),
      ));
      await t.pump();
      await typeThenLeave(t, 'Supplier / company name', 'SHREE GANESH TRADERS PVT LTD', 'Email');
      await typeThenLeave(t, 'Email', 'Orders@GaneshTraders.IN', 'Phone');
      await typeThenLeave(t, 'Phone', '98450 12345', 'Supplier / company name');
      expect(fieldIn(t, 'Supplier / company name').controller!.text, 'Shree Ganesh Traders Pvt Ltd');
      expect(fieldIn(t, 'Email').controller!.text, 'Orders@GaneshTraders.IN');
      expect(fieldIn(t, 'Phone').controller!.text, '98450 12345');
    });
  });
}
