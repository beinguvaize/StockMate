// The A4 invoice the phone draws itself, read back from the PDF: the bill row
// is read from the server, the facts reach the paper, and a long bill loses
// nothing.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
  Future<List<int>> drawnPdf(WidgetTester tester, Invoice inv, String mode) async {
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
      return InvoiceDetailScreen(invoice: inv).buildA4Pdf(shop(mode), facts, theme: theme);
    }))!;
  }

  Future<List<String>> paper(WidgetTester tester, Invoice inv, String mode) async =>
      printed(await drawnPdf(tester, inv, mode));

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
    // This invoice holds no taxable or GST of its own: TOTAL is the rows.
    expect(after(w, 'TOTAL', 4), ['3291.31', '322.86', '322.86', '3937.03']);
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

  // With and without the discount and fee rows.
  for (final extra in [true, false]) {
    testWidgets('1 to 62 items${extra ? ', discount and fee' : ''}: every page with column names has items, TOTAL has two', (tester) async {
      bill = extra
          ? {'fulfillment_status': 'DISPATCHED', 'discount': 10, 'gst_after_discount': false, 'delivery_method': 'DELIVERY'}
          : {'fulfillment_status': 'FULFILLED', 'discount': 0, 'gst_after_discount': false, 'delivery_method': 'PICKUP'};
      final counts = <int>{};
      for (var n = 1; n <= 62; n++) {
        final items = [for (var i = 1; i <= n; i++) {'name': 'Item$i', 'quantity': 1, 'rate': 100, 'taxRate': 0}];
        final pages = printedPages(await drawnPdf(tester, invoice(items, n * 100 + (extra ? 30 : 0)), 'EXCLUSIVE'));
        counts.add(pages.length);
        final seen = <String>[];
        for (final (p, w) in pages.indexed) {
          final here = [for (final x in w) if (RegExp(r'^Item\d+$').hasMatch(x)) x];
          seen.addAll(here);
          final names = w.where((x) => x == 'Description').length;
          expect(names, here.isEmpty ? 0 : 1, reason: '$n items, page ${p + 1}');
          // The table's TOTAL is followed by its figures, GRAND TOTAL by Rs.
          final i = w.indexOf('TOTAL');
          if (i >= 0 && w[i - 1] != 'GRAND') {
            expect(here.length, greaterThanOrEqualTo(n < 2 ? n : 2), reason: '$n items, page ${p + 1}');
          }
          expect(w.join(' '), pages.length == 1 ? isNot(contains('Page')) : contains('Page ${p + 1} of ${pages.length}'));
        }
        expect(seen, [for (var i = 1; i <= n; i++) 'Item$i']);
      }
      expect(counts, {1, 2, 3});
    });
  }

  testWidgets('items with names of many lines still print, each once', (tester) async {
    bill = {'fulfillment_status': 'FULFILLED', 'discount': 0, 'gst_after_discount': false, 'delivery_method': 'PICKUP'};
    final items = [for (var i = 1; i <= 9; i++) {'name': 'Item$i ${'word ' * 150}', 'quantity': 1, 'rate': 100, 'taxRate': 0}];
    final w = await paper(tester, invoice(items, 900), 'EXCLUSIVE');
    for (var i = 1; i <= 9; i++) {
      expect(w.where((x) => x == 'Item$i'), hasLength(1));
    }
    expect(w, containsAll(['GRAND', 'Signatory']));
  });

  testWidgets('very long terms do not stop the print', (tester) async {
    bill = {'fulfillment_status': 'FULFILLED', 'discount': 0, 'gst_after_discount': false, 'delivery_method': 'PICKUP'};
    final biz = BusinessProfile.fromJson({'tenant_id': 't', 'name': 'S', 'invoice_terms': List.filled(200, 'No returns.').join('\n')});
    final w = printed((await tester.runAsync(() => InvoiceDetailScreen(invoice: invoice(two, 100)).buildA4Pdf(biz, null, theme: theme)))!);
    expect(w, containsAll(['GRAND', 'Signatory']));
  });
}
