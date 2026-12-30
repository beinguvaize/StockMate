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
import 'package:pdf/pdf.dart' show TtfParser;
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

    // Offline after a restart the A4 has only the PDF's built-in font.
    testWidgets('with the built-in font, typed signs get a plain spelling and the line prints', (tester) async {
      expect(await drawn(tester, 'Goods once sold can\u2019t be returned.\nLate fee \u20B950 \u2013 per week.\n$ml'),
          "1. Goods once sold can't be returned. Late fee Rs.50 - per week.");
    });

    testWidgets('pasted signs and emojis never take a line with them', (tester) async {
      expect(await drawn(tester, '\u25CF Goods once sold not returned.\n\u25CF Late payment 18% interest.\nThank you \u{1F60A} visit again'),
          '- Goods once sold not returned. - Late payment 18% interest. Thank you visit again');
      expect(await drawn(tester, '\u2713 Goods checked before sale\nNo returns'), '- Goods checked before sale No returns');
      expect(await drawn(tester, '\u2460 No returns \u2265 7 days\n\u2461 Brand\u2122 \u22125\u2009C'), '1. No returns >= 7 days 2. BrandTM -5 C');
      expect(await drawn(tester, '\u2612 Returns\n1\uFE0F\u20E30\uFE0F\u20E3 days to pay\nO\u0336l\u0336d\u0336 rule\n\u{1F17D}\u{1F17E} credit'),
          'x Returns 10 days to pay NO credit');
      expect(await drawn(tester, '1\uFE0F\u20E3 No returns\n2\uFE0F\u20E3 No credit'), '1. No returns 2. No credit');
      expect(await drawn(tester, 'No returns \u{1F64F}\n\u{1F64F}\n$ml'), '1. No returns');
    });

    test('the shop\'s own numbers stay and none is added', () {
      String? terms(String t) => a4Terms(t, null);
      expect(terms('1. No returns.\n2. $ml\n3. Keep bill.'), '1. No returns.\n3. Keep bill.');
      expect(terms('1. $ml\n2. Keep bill.'), '2. Keep bill.');
      expect(terms('Please note:\n1) No returns.'), 'Please note:\n1) No returns.');
      expect(terms('(a) No returns.\n(b) Keep bill.'), '(a) No returns.\n(b) Keep bill.');
      expect(terms('- No returns.\n- Keep bill.'), '- No returns.\n- Keep bill.');
      // No numbers typed: "1." before the first line only, as always. A figure
      // in the sentence is not a number of the shop's own.
      expect(terms('No returns.\nKeep bill.'), '1. No returns.\nKeep bill.');
      expect(terms('2.5% late fee.\n30 days to pay.'), '1. 2.5% late fee.\n30 days to pay.');
    });

    testWidgets('nothing to print: no heading and no bare number', (tester) async {
      for (final none in ['', '  \n\t', ml, '$ml\n$hi']) {
        expect(await drawn(tester, none), isNull);
      }
    });

    group('a downloaded font', () {
      final file = File('${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf');

      test('a line it has prints as typed', () {
        final font = pw.Font.ttf(ByteData.sublistView(file.readAsBytesSync()));
        expect(a4Terms('Late fee \u20B950 \u2013 no \u201Creturns\u201D.\n$ml\n$hi\n\u4E2D\u6587\nKeep\tit.', font),
            '1. Late fee \u20B950 \u2013 no \u201Creturns\u201D.\nKeep it.');
      });

      testWidgets('it prints pasted signs and emojis the same way', (tester) async {
        final font = pw.Font.ttf(ByteData.sublistView(file.readAsBytesSync()));
        final has = TtfParser(ByteData.sublistView(file.readAsBytesSync())).charToGlyphIndexMap;
        String? terms(String t) => a4Terms(t, font);
        expect([0x2122, 0x20AC, 0x2265, 0x2212].every(has.containsKey), isTrue);
        expect(terms('Brand\u2122 \u2265 \u20AC5 \u22125'), '1. Brand\u2122 \u2265 \u20AC5 \u22125');
        expect([0x25CF, 0x2713, 0x2460, 0x1F60A].any(has.containsKey), isFalse);
        expect(terms('\u25CF Goods\n\u2713 Checked\nThank you \u{1F60A} visit again'), '- Goods\n- Checked\nThank you visit again');
        expect(terms('\u2460 Goods\n\u2461 \u0160koda'), '1. Goods\n2. \u0160koda');
        expect(terms('\u{1F60A}\n$ml'), isNull);
      });

      test('a line in an Indian script is left out even when the font has the letters', () {
        final font = withIndianLetters(file.readAsBytesSync());
        final has = TtfParser(font.data).charToGlyphIndexMap;
        expect('A$ml$hi'.replaceAll(' ', '').runes.every(has.containsKey), isTrue);
        expect(a4Terms('No returns.\n$ml\n$hi\nKeep $hi it.\nKeep it.', font), '1. No returns.\nKeep it.');
      });
    });
  });
}

/// The same font, with a letter table that also lists the Indian scripts.
pw.TtfFont withIndianLetters(Uint8List ttf) {
  final had = TtfParser(ByteData.sublistView(ttf)).charToGlyphIndexMap;
  final all = {
    for (final e in had.entries)
      if (e.key > 0 && e.key < 0x0900) e.key: e.value,
    for (var r = 0x0900; r <= 0x0DFF; r++) r: 5,
  };
  final keys = all.keys.toList()..sort();
  // One table (Windows, full Unicode), format 12, one group a letter.
  final cmap = ByteData(28 + keys.length * 12)
    ..setUint16(2, 1)
    ..setUint16(4, 3)
    ..setUint16(6, 10)
    ..setUint32(8, 12)
    ..setUint16(12, 12)
    ..setUint32(16, 16 + keys.length * 12)
    ..setUint32(24, keys.length);
  for (final (i, r) in keys.indexed) {
    cmap
      ..setUint32(28 + i * 12, r)
      ..setUint32(32 + i * 12, r)
      ..setUint32(36 + i * 12, all[r]!);
  }
  final out = Uint8List.fromList([...ttf, ...List.filled(-ttf.length % 4, 0), ...cmap.buffer.asUint8List()]);
  final head = ByteData.sublistView(out);
  for (var i = 12; i < 12 + head.getUint16(4) * 16; i += 16) {
    if (String.fromCharCodes(out, i, i + 4) != 'cmap') continue;
    head
      ..setUint32(i + 8, out.length - cmap.lengthInBytes)
      ..setUint32(i + 12, cmap.lengthInBytes);
  }
  return pw.TtfFont(head);
}
