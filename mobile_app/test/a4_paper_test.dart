// The A4 invoice the phone draws itself, read back from the PDF: the bill row
// is read from the server, the facts reach the paper, and a long bill loses
// nothing.
import 'dart:convert';
import 'dart:io' show File, Platform;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/print/pos_receipt_pdf.dart' show a4Terms;
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/pdf_words.dart';

void main() {
  late Map<String, dynamic> bill;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local', anonKey: 'a', debug: false,
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      // Only the columns asked for come back, as from the real server.
      httpClient: MockClient((r) async {
        final asked = (r.url.queryParameters['select'] ?? '').split(',');
        return http.Response(jsonEncode([{for (final c in asked) c: bill[c]}]), 200,
            headers: {'content-type': 'application/json'}, request: r);
      }),
    );
  });

  BusinessProfile shop(String mode) => BusinessProfile.fromJson(
      {'tenant_id': 't', 'name': 'Sample Traders', 'address': '1 Test Street', 'tax_mode': mode, 'gst_no': '29AAAAA0000A1Z5'});
  final theme = pw.ThemeData.base();

  Invoice invoice(List<Map<String, dynamic>> items, double total) => Invoice(
      id: 'INV-SAL-1', saleId: 'SAL-1', invoiceNumber: 'INV-7', clientName: 'Buyer', invoiceDate: '2026-12-20',
      grandTotal: total, items: items);

  /// Opens the invoice's bill as the screen does, then draws the A4.
  Future<List<String>> paper(WidgetTester tester, Invoice inv, String mode) async {
    late WidgetRef ref;
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      child: Consumer(builder: (_, r, _) {
        ref = r;
        r.watch(billFulfillmentProvider('SAL-1'));
        return const SizedBox();
      }),
    ));
    return (await tester.runAsync(() async {
      final facts = await a4FactsOf(ref, inv);
      return printed(await InvoiceDetailScreen(invoice: inv).buildA4Pdf(shop(mode), facts, theme: theme));
    }))!;
  }

  /// The [n] words after [label].
  List<String> after(List<String> words, String label, int n) {
    final i = words.indexOf(label);
    return i < 0 ? const [] : words.sublist(i + 1, i + 1 + n);
  }

  final two = [
    {'name': 'Rice', 'quantity': 6, 'rate': 547.30, 'taxRate': 18},
    {'name': 'Soap', 'quantity': 1, 'rate': 634.42, 'taxRate': 28},
  ];

  testWidgets('the discount row is on the paper, by the bill\'s own rule', (tester) async {
    bill = {'fulfillment_status': 'FULFILLED', 'discount': 626.92, 'gst_after_discount': true, 'delivery_method': 'PICKUP'};
    final w = await paper(tester, invoice(two, 3937.03), 'EXCLUSIVE');
    expect(after(w, 'Discount', 4), ['-626.91', '-61.50', '-61.50', '-749.91']);
    expect(w, isNot(contains('Delivery')));
    expect(w, contains('Rs.3937.03'));
  });

  testWidgets('an older bill keeps its own GST, and a delivery fee has its row', (tester) async {
    bill = {'fulfillment_status': 'DISPATCHED', 'discount': 100, 'gst_after_discount': false, 'delivery_method': 'DELIVERY'};
    final w = await paper(tester, invoice([{'name': 'Rice', 'quantity': 1, 'rate': 1000, 'taxRate': 5}], 990), 'EXCLUSIVE');
    expect(after(w, 'Discount', 4), ['-100.00', '0.00', '0.00', '-100.00']);
    expect(after(w, 'Delivery', 5), ['fee', '40.00', '0.00', '0.00', '40.00']);
  });

  testWidgets('no discount, no fee: neither row', (tester) async {
    bill = {'fulfillment_status': 'FULFILLED', 'discount': 0, 'gst_after_discount': false, 'delivery_method': 'PICKUP'};
    final w = await paper(tester, invoice([{'name': 'Rice', 'quantity': 1, 'rate': 1000, 'taxRate': 5}], 1050), 'EXCLUSIVE');
    expect(w, isNot(anyOf(contains('Discount'), contains('Delivery'), contains('Other'))));
  });

  for (final n in [1, 12, 13, 18, 19, 30, 60, 700]) {
    testWidgets('$n items: every line, GRAND TOTAL and the signatory print', (tester) async {
      bill = {'fulfillment_status': 'DISPATCHED', 'discount': 10, 'gst_after_discount': false, 'delivery_method': 'DELIVERY'};
      final items = [for (var i = 1; i <= n; i++) {'name': 'Item$i', 'quantity': 1, 'rate': 100, 'taxRate': 0}];
      final w = await paper(tester, invoice(items, n * 100 + 30), 'EXCLUSIVE');
      for (var i = 1; i <= n; i++) {
        expect(w.where((x) => x == 'Item$i'), hasLength(1));
      }
      for (final once in ['GRAND', 'Signatory', 'DECLARATION', 'TERMS', 'Discount', 'Delivery', 'Rs.${n * 100 + 30}.00']) {
        expect(w.where((x) => x == once), hasLength(1), reason: once);
      }
      final pages = w.where((x) => x == 'generated').length;
      expect(w.where((x) => x == 'Description'), hasLength(greaterThanOrEqualTo(1)));
      if (n <= 12) expect(pages, 1);
      if (n >= 30) expect(pages, greaterThan(1));
    });
  }

  testWidgets('very long terms do not stop the print', (tester) async {
    bill = {'fulfillment_status': 'FULFILLED', 'discount': 0, 'gst_after_discount': false, 'delivery_method': 'PICKUP'};
    final biz = BusinessProfile.fromJson({'tenant_id': 't', 'name': 'S', 'invoice_terms': List.filled(200, 'No returns.').join('\n')});
    final w = printed((await tester.runAsync(() => InvoiceDetailScreen(invoice: invoice(two, 100)).buildA4Pdf(biz, null, theme: theme)))!);
    expect(w, containsAll(['GRAND', 'Signatory']));
  });

  group('terms', () {
    const ml = '\u0D35\u0D3F\u0D31\u0D4D\u0D31 \u0D38\u0D3E\u0D27\u0D28\u0D02';
    const hi = '\u092C\u093F\u0915\u093E';

    /// The words between the heading and the declaration; null: no heading.
    Future<String?> drawn(WidgetTester tester, String? terms) async {
      final biz = BusinessProfile.fromJson({'tenant_id': 't', 'name': 'S', 'invoice_terms': terms});
      final w = printed((await tester.runAsync(() => InvoiceDetailScreen(invoice: invoice(two, 100)).buildA4Pdf(biz, null, theme: theme)))!);
      expect(w, containsAll(['GRAND', 'Signatory']));
      final i = w.indexOf('TERMS');
      if (i >= 0) return w.sublist(i + 3, w.indexOf('DECLARATION')).join(' ');
      expect(w, isNot(contains('1.')));
      return null;
    }

    testWidgets('only a line that cannot be drawn is left out', (tester) async {
      expect(await drawn(tester, 'No returns.\n$ml\nKeep the bill.'), '1. No returns. Keep the bill.');
      expect(await drawn(tester, '$ml\rNo returns.\r\n$hi'), '1. No returns.');
      expect(await drawn(tester, null), startsWith('1. Payment due within 30 days.'));
    });

    testWidgets('nothing to print: no heading and no bare number', (tester) async {
      for (final none in ['', '  \n\t', ml, '$ml\n$hi']) {
        expect(await drawn(tester, none), isNull);
      }
    });

    test('the font in use decides, never an Indian script', () {
      final file = File('${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf');
      final font = pw.Font.ttf(ByteData.sublistView(file.readAsBytesSync()));
      expect(a4Terms('Late fee \u20B950 \u2013 no \u201Creturns\u201D.\n$ml\n$hi\n\u4E2D\u6587\n1.\tKeep.', font),
          'Late fee \u20B950 \u2013 no \u201Creturns\u201D.\n1. Keep.');
      // The built-in font has no rupee sign.
      expect(a4Terms('Late fee \u20B950\nKeep.', null), 'Keep.');
    });
  });
}
