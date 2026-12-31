// The slip the phone draws itself (no network, or the web page failed) shows
// what the shop chose in its receipt settings, and names each GST rate.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/print/bill_settings.dart';
import 'package:mobile_app/core/print/pos_receipt_pdf.dart';
import 'package:mobile_app/core/utils/order_discount.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';

import 'support/pdf_words.dart';

BusinessProfile shop([Map<String, dynamic>? bill, Map<String, dynamic> more = const {}]) =>
    BusinessProfile.fromJson({
      'tenant_id': 't1', 'name': 'Sample Traders', 'address': '1 Test Street', 'phone': '0000000000',
      'gst_no': '29AAAAA0000A1Z5', 'upi_id': 'sample@upi', 'bill_settings': bill, ...more,
    });

double rupees(String s) => double.parse(s.replaceAll('Rs.', ''));

/// Subtotal + taxes - Discount + Adjustment.
double addUp(List<List<String>> rows) => rows.fold(0.0, (s, r) => s + rupees(r[1]));

void main() {
  final mixed = [
    PdfLineItem(name: 'Rice', qty: 1, price: 1000, taxRate: 5),
    PdfLineItem(name: 'Soap', qty: 1, price: 100, taxRate: 18),
    PdfLineItem(name: 'Salt', qty: 1, price: 50, taxRate: 0),
  ];

  group('GST by rate', () {
    test('a mixed-rate bill names each real rate, never a blend', () {
      final rows = receiptSummaryRows(
          ReceiptTotals.compute(mixed, taxMode: 'EXCLUSIVE', recordedTotal: 1218));
      expect(rows, [
        ['Subtotal', 'Rs.1150.00'],
        ['CGST (2.5%)', 'Rs.25.00'], ['SGST (2.5%)', 'Rs.25.00'],
        ['CGST (9%)', 'Rs.9.00'], ['SGST (9%)', 'Rs.9.00'],
      ]);
    });

    test('the rows add up to the total in every mode, with and without a discount', () {
      final odd = [
        PdfLineItem(name: 'A', qty: 3, price: 33.33, taxRate: 5),
        PdfLineItem(name: 'B', qty: 1, price: 77.77, taxRate: 12),
        PdfLineItem(name: 'C', qty: 7, price: 9.99, taxRate: 0.25),
      ];
      for (final mode in ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
        for (final disc in [0.0, 17.35]) {
          for (final after in [false, true]) {
            final bare = ReceiptTotals.compute(odd, taxMode: mode, discount: disc, gstAfterDiscount: after);
            final t = ReceiptTotals.compute(odd,
                taxMode: mode, discount: disc, gstAfterDiscount: after, recordedTotal: bare.total);
            expect(t.byRate.fold(0.0, (s, r) => s + r.tax), closeTo(t.tax, 0.0001));
            for (final s in [
              <String, dynamic>{}, {'show_tax_breakdown': false}, {'show_discount': false},
              {'show_tax_breakdown': false, 'show_discount': false},
            ]) {
              expect(addUp(receiptSummaryRows(t, settings: BillSettings(s))), closeTo(t.total, 0.005),
                  reason: '$mode discount $disc after $after $s');
            }
          }
        }
      }
    });

    test('the A4 summary has one row per rate, adding up to the invoice', () {
      final rows = taxSummaryByRate(mixed, taxable: 1150, cgst: 34, sgst: 34, taxMode: 'EXCLUSIVE');
      expect(rows.map((r) => (r.rate, r.taxable, r.cgst, r.sgst)),
          [(0.0, 50.0, 0.0, 0.0), (5.0, 1000.0, 25.0, 25.0), (18.0, 100.0, 9.0, 9.0)]);
    });

    test('an A4 line finds its GST the shop\'s way', () {
      List<String> money(String? mode) =>
          a4ItemCells(1, PdfLineItem(name: 'Soap', qty: 1, price: 118, taxRate: 18), mode).sublist(5);
      expect(money('INCLUSIVE'), ['100.00', '18%', '9.00', '9.00', '118.00']);
      expect(money('EXCLUSIVE'), ['118.00', '18%', '10.62', '10.62', '139.24']);
      expect(money(null), money('EXCLUSIVE'));
      expect(money('NONE'), ['118.00', '---', '0.00', '0.00', '118.00']);
    });

    test('every A4 line adds up to its own amount', () {
      for (final mode in ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
        for (final rate in [0.0, 0.25, 5.0, 12.0, 18.0, 28.0]) {
          for (final (qty, price) in [(3.0, 33.33), (0.125, 77.77), (7.0, 9.99), (1.0, 0.01)]) {
            final c = a4ItemCells(1, PdfLineItem(name: 'A', qty: qty, price: price, taxRate: rate), mode);
            final sum = double.parse(c[5]) + double.parse(c[7]) + double.parse(c[8]);
            expect(sum, closeTo(double.parse(c[9]), 0.0001), reason: '$mode $rate% $qty x $price');
          }
        }
      }
    });
  });

  group('the A4 discount row', () {
    double at(List<String> c, int i) => double.parse(c[i]);
    List<List<String>> rows(List<PdfLineItem> items, String mode, double total,
            {double off = 10, bool? after = false, bool delivery = false}) =>
        a4BillRows(items, mode, discount: off, gstAfterDiscount: after, delivery: delivery, recordedTotal: total);
    List<String>? row(List<PdfLineItem> items, String mode, double total, {double off = 10, bool after = false}) =>
        rows(items, mode, total, off: off, after: after).firstOrNull;
    final soap = [PdfLineItem(name: 'Soap', qty: 1, price: 100, taxRate: 18)];
    final sold118 = [PdfLineItem(name: 'Soap', qty: 1, price: 118, taxRate: 18)];

    test('its GST follows the rule the bill was made by', () {
      List<String> money(List<String>? c) => c!.sublist(5);
      // 100 - 10, GST on 90.
      expect(money(row(soap, 'EXCLUSIVE', 106.2, after: true)), ['-10.00', '', '-0.90', '-0.90', '-11.80']);
      // Older: GST on the full 100, the discount after it.
      expect(money(row(soap, 'EXCLUSIVE', 108)), ['-10.00', '', '0.00', '0.00', '-10.00']);
      expect(money(row(sold118, 'INCLUSIVE', 106.2, off: 11.8, after: true)), ['-10.00', '', '-0.90', '-0.90', '-11.80']);
      expect(money(row(sold118, 'INCLUSIVE', 106.2, off: 11.8)), ['-11.80', '', '0.00', '0.00', '-11.80']);
      expect(money(row(soap, 'NONE', 90)), ['-10.00', '', '0.00', '0.00', '-10.00']);
    });

    test('no discount, no row', () {
      expect(row(soap, 'EXCLUSIVE', 118, off: 0), isNull);
      expect(row(const [], 'EXCLUSIVE', 118), isNull);
    });

    final plain = [PdfLineItem(name: 'Rice', qty: 1, price: 100, taxRate: 0)];
    test('what else the total holds has its own row, named as the web names it', () {
      List<List<String>> named(double total, {double off = 10, bool delivery = false}) =>
          [for (final r in rows(plain, 'NONE', total, off: off, delivery: delivery)) [r[1], ...r.sublist(5)]];
      const off = ['Discount', '-10.00', '', '0.00', '0.00', '-10.00'];
      expect(named(130, delivery: true), [off, ['Delivery fee', '40.00', '', '0.00', '0.00', '40.00']]);
      expect(named(130), [off, ['Other charges', '40.00', '', '0.00', '0.00', '40.00']]);
      expect(named(90.4), [off, ['Round Off', '0.40', '', '0.00', '0.00', '0.40']]);
      expect(named(90.6).last.first, 'Round Off');
      expect(named(90.61).last.first, 'Other charges');
      expect(named(140, off: 0, delivery: true), [['Delivery fee', '40.00', '', '0.00', '0.00', '40.00']]);
      expect(named(100, off: 0, delivery: true), isEmpty);
      expect(named(140, off: 0), isEmpty); // an ordinary bill prints as it did
    });

    test('a rest that may be GST from before the shop changed is never called a fee', () {
      String? rest(List<PdfLineItem> items, String mode, double total, {double off = 0, bool? after = false}) => [
            for (final r in rows(items, mode, total, off: off, after: after, delivery: true))
              if (r[1] != 'Discount') '${r[1]} ${r[9]}',
          ].join();
      for (final mode in ['NONE', 'INCLUSIVE']) {
        // Sold at 100 + 18 GST, with and without a fee of 40.
        expect(rest(soap, mode, 118), 'Other charges 18.00');
        expect(rest(soap, mode, 158), 'Other charges 58.00');
        // 10 off, GST on 90 or on 100.
        expect(rest(soap, mode, 106.2, off: 10, after: true), 'Other charges 16.20');
        expect(rest(soap, mode, 108, off: 10), 'Other charges 18.00');
        // Too small to hold the GST of these goods, or goods with no GST: a fee.
        expect(rest(soap, mode, 110), 'Delivery fee 10.00');
        expect(rest(plain, mode, 140), 'Delivery fee 40.00');
      }
      // GST on top is in the lines already, so the rest is the fee...
      expect(rest(soap, 'EXCLUSIVE', 158), 'Delivery fee 40.00');
      expect(rest(soap, 'EXCLUSIVE', 146.2, off: 10, after: true), 'Delivery fee 40.00');
      // ...unless the bill does not say which rule its GST followed.
      expect(rest(soap, 'EXCLUSIVE', 146.2, off: 10, after: null), startsWith('Other charges'));
    });

    final paisa = [
      PdfLineItem(name: 'A', qty: 6, price: 547.30, taxRate: 18),
      PdfLineItem(name: 'B', qty: 1, price: 634.42, taxRate: 28),
    ];

    test('TOTAL adds up the rows as printed', () {
      final cells = [a4ItemCells(1, paisa[0], 'EXCLUSIVE'), a4ItemCells(2, paisa[1], 'EXCLUSIVE'),
        ...rows(paisa, 'EXCLUSIVE', 3937.03, off: 626.92, after: true)];
      expect(a4ColumnTotals(cells), (taxable: '3291.31', cgst: '322.86', sgst: '322.86', amount: '3937.03'));
    });

    // 6 x 547.30 at 18% and 634.42 at 28%, 626.92 off: one paisa of rounding
    // used to be enough to lose the bill's own rule.
    test('the bill\'s own rule is used, not guessed from its total', () {
      expect(row(paisa, 'EXCLUSIVE', 3937.03, off: 626.92, after: true)!.last, '-749.91');
      final slip = ReceiptTotals.compute(paisa,
          taxMode: 'EXCLUSIVE', recordedTotal: 3937.03, discount: 626.92, gstAfterDiscount: true);
      expect((slip.tax, slip.adjustment, slip.total), (645.72, 0.0, 3937.03));
      // With a fee in the total too: only the fee is left over.
      final fee = ReceiptTotals.compute(paisa,
          taxMode: 'EXCLUSIVE', recordedTotal: 3977.03, discount: 626.92, gstAfterDiscount: true);
      expect((fee.tax, fee.total), (645.72, 3977.03));
      expect(fee.adjustment, closeTo(40, 0.011));
      // A bill that says it is older is never read as a new one.
      final old = ReceiptTotals.compute(soap, taxMode: 'EXCLUSIVE', recordedTotal: 106.2, discount: 10, gstAfterDiscount: false);
      expect(old.tax, 18);
    });

    test('random bills made with GST on top, printed after the shop changed: no fee is claimed', () {
      final r = Random(907);
      for (var n = 0; n < 6000; n++) {
        final items = [
          for (var i = 0; i <= r.nextInt(6); i++)
            PdfLineItem(name: 'P$i', qty: (1 + r.nextInt(9999)) / 1000, price: (100 + r.nextInt(99900)) / 100,
                taxRate: [5.0, 12.0, 18.0, 28.0][r.nextInt(4)]),
        ];
        final price = [for (final it in items) it.lineTotal], rate = [for (final it in items) it.taxRate];
        final lines = price.fold(0.0, (a, b) => a + b);
        final off = roundPaisa(lines * r.nextInt(60) / 100), after = r.nextBool();
        final gst = gstAfterOrderDiscount(price, rate, after ? off : 0);
        if (gst < 0.1) continue;
        final total = roundPaisa(lines - off + gst + [0.0, 40.0][r.nextInt(2)]);
        final got = rows(items, ['NONE', 'INCLUSIVE'][n % 2], total, off: off, after: after, delivery: true);
        expect([for (final c in got) c[1]], isNot(anyOf(contains('Delivery fee'), contains('Round Off'))), reason: '$n off $off');
      }
    });

    test('random bills: the rows add up to TOTAL, and the fee is the fee', () {
      final r = Random(903);
      for (var n = 0; n < 6000; n++) {
        final mode = ['EXCLUSIVE', 'INCLUSIVE', 'NONE'][n % 3];
        final weighed = r.nextBool(), after = mode != 'NONE' && r.nextBool();
        final items = [
          for (var i = 0; i <= r.nextInt(6); i++)
            PdfLineItem(
                name: 'P$i',
                qty: weighed ? (1 + r.nextInt(9999)) / 1000 : 1.0 + r.nextInt(20),
                price: (100 + r.nextInt(99900)) / 100,
                taxRate: [0.0, 5.0, 12.0, 18.0, 28.0][r.nextInt(5)]),
        ];
        final lines = items.fold(0.0, (s, it) => s + it.lineTotal);
        final off = roundPaisa(lines * r.nextInt(60) / 100), fee = [0.0, 40.0, 25.5][r.nextInt(3)];
        final gst = mode != 'EXCLUSIVE'
            ? 0.0
            : after && off > 0
                ? gstAfterOrderDiscount([for (final it in items) it.lineTotal], [for (final it in items) it.taxRate], off)
                : items.fold(0.0, (s, it) => s + it.taxAmount);
        final total = roundPaisa(lines + gst - off + fee);
        if (total <= 0 || off + fee == 0) continue;
        final extra = rows(items, mode, total, off: off, after: after, delivery: fee > 0);
        final sum = items.fold(0.0, (s, it) => s + at(a4ItemCells(1, it, mode), 9)) + extra.fold(0.0, (s, c) => s + at(c, 9));
        expect(sum, closeTo(total, 0.0001), reason: '$n $mode off $off fee $fee after $after');
        // A shop with no GST on top may have had it before: see above.
        final charged = extra.where((c) => c[1] == 'Delivery fee' || (mode != 'EXCLUSIVE' && c[1] == 'Other charges'));
        expect(charged.length, fee > 0 ? 1 : 0, reason: '$n');
        if (fee > 0) expect(at(charged.single, 9), closeTo(fee, off > 0 ? 0.011 : 0.06), reason: '$n $mode off $off');
        expect(extra.length, (off > 0 ? 1 : 0) + (fee > 0 ? 1 : 0), reason: '$n $mode off $off fee $fee');
      }
    });

    test('lines + discount = TOTAL to the paisa, in every mode and rule', () {
      for (final items in [mixed, soap, [
        PdfLineItem(name: 'A', qty: 3, price: 33.33, taxRate: 5),
        PdfLineItem(name: 'B', qty: 0.125, price: 77.77, taxRate: 12),
        PdfLineItem(name: 'C', qty: 7, price: 9.99, taxRate: 0.25),
      ]]) {
        for (final mode in ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
          for (final off in [0.01, 5.0, 17.35]) {
            for (final after in [false, true]) {
              final lines = items.fold(0.0, (s, it) => s + it.lineTotal);
              final full = items.fold(0.0, (s, it) => s + it.taxAmount);
              final onRest = items.fold(0.0, (s, it) => s + it.taxAmount * (lines - off) / lines);
              final total = double.parse((lines - off + (mode == 'EXCLUSIVE' ? (after ? onRest : full) : 0)).toStringAsFixed(2));
              final d = row(items, mode, total, off: off, after: after)!;
              final sum = items.fold(0.0, (s, it) => s + at(a4ItemCells(1, it, mode), 9)) + at(d, 9);
              expect(sum, closeTo(total, 0.0001), reason: '$mode off $off after $after');
              expect(at(d, 5) + at(d, 7) + at(d, 8), closeTo(at(d, 9), 0.0001));
              expect(d.join(' '), isNot(contains('-0.00')));
            }
          }
        }
      }
    });
  });

  group('bill_settings', () {
    test('nothing saved: every part shows, 80 mm, the words used until now', () {
      for (final raw in [null, <String, dynamic>{}]) {
        final b = shop(raw);
        expect(receiptShopLines(b), ['1 Test Street', 'Ph: 0000000000', 'GSTIN: 29AAAAA0000A1Z5']);
        expect(b.billSettings.narrow, isFalse);
        expect(b.billSettings.footerMessage, 'Thank You for Your Business!');
        expect(receiptTitle(Invoice(id: 'SAL-1'), b), receiptTitle(Invoice(id: 'SAL-1'), null));
      }
    });

    test('each switch hides its own line', () {
      expect(receiptShopLines(shop({'show_address': false})), ['Ph: 0000000000', 'GSTIN: 29AAAAA0000A1Z5']);
      expect(receiptShopLines(shop({'show_phone': false})), ['1 Test Street', 'GSTIN: 29AAAAA0000A1Z5']);
      expect(receiptShopLines(shop({'show_gstin': false})), ['1 Test Street', 'Ph: 0000000000']);
      final inv = Invoice(id: 'SAL-1', clientName: 'Test Buyer', clientPhone: '111', clientGstin: 'GST1');
      expect(receiptCustomerLines(inv, const BillSettings()),
          [['Bill To:', 'Test Buyer'], ['Ph:', '111'], ['GSTIN:', 'GST1']]);
      expect(receiptCustomerLines(inv, const BillSettings({'show_customer_phone': false, 'show_customer_gstin': false})),
          [['Bill To:', 'Test Buyer']]);
      expect(receiptCustomerLines(inv, const BillSettings({'show_customer_name': false})).first.first, 'Ph:');
    });

    test('the shop\'s own title, footer, prefixes and paper are used', () {
      final b = shop({
        'bill_title': 'Order slip', 'footer_message': 'Come again', 'paper_width': '58',
        'labels': {'phone': 'Call', 'subtotal': 'Items', 'gstin': ' '},
      });
      expect(receiptTitle(Invoice(id: 'SAL-1'), b), 'Order slip');
      expect(b.billSettings.footerMessage, 'Come again');
      expect(b.billSettings.narrow, isTrue);
      expect(receiptShopLines(b), containsAll(['Call 0000000000', 'GSTIN: 29AAAAA0000A1Z5']));
      final t = ReceiptTotals.compute(mixed, taxMode: 'NONE');
      expect(receiptSummaryRows(t, settings: b.billSettings).first.first, 'Items');
    });

    test('the number is the invoice number, or the end of the sale id', () {
      expect(receiptNumber(Invoice(id: 'SAL-0a1b2c3d4e5f6071')), '0a1b2c3d4e5f6071');
      expect(receiptNumber(Invoice(id: 'x', invoiceNumber: 'INV-7')), 'INV-7');
    });

    test('terms: two lines, no payment-due sentence once nothing is owed, off by switch', () {
      const terms = {'invoice_terms': 'Payment due within 30 days. No returns.\nSecond.\nThird.'};
      expect(receiptTerms(shop(null, terms), owesNothing: false), 'Payment due within 30 days. No returns.\nSecond.');
      expect(receiptTerms(shop(null, terms), owesNothing: true), isNot(contains('Payment due')));
      expect(receiptTerms(shop({'show_terms': false}, terms), owesNothing: false), isNull);
    });
  });

  test('terms: only a line the font cannot draw is left out, a tab is a space', () {
    String? terms(String t, {bool settled = false}) => receiptTerms(shop(null, {'invoice_terms': t}), owesNothing: settled);
    const ml = '\u0D35\u0D3F\u0D31\u0D4D\u0D31 \u0D38\u0D3E\u0D27\u0D28\u0D02';
    for (final settled in [false, true]) {
      expect(terms('$ml\nNo returns.', settled: settled), 'No returns.');
      expect(terms('No returns.\n$ml', settled: settled), 'No returns.');
      expect(terms('$ml\n$ml', settled: settled), isNull);
    }
    expect(terms('1.\tNo returns.\r\n2.\tKeep the bill.'), '1. No returns.\n2. Keep the bill.');
    // Still only the first two typed lines, as on the web receipt.
    expect(terms('$ml\n$ml\nThird.'), isNull);
    expect(terms('One.\nTwo.\nThird.'), 'One.\nTwo.');
    // A return on its own is a line break too.
    expect(terms('One.\rTwo.\rThird.'), 'One.\nTwo.');
    expect(terms('$ml\rNo returns.'), 'No returns.');
    expect(printableText('Thank you\rCome again'), 'Thank you\nCome again');
    expect(printableText('Come\tagain'), 'Come again');
    expect(terms('\u25CF Goods once sold not returned.\n\u2713 Goods checked'), '- Goods once sold not returned.\n- Goods checked');
    expect(terms('\u{1F64F}\u{1F64F}\nNo returns \u{1F514}'), 'No returns');
    expect(terms('S\u0336a\u0336l\u0336e\u0336 bills\nNo returns'), 'No returns');
  });

  group('a line in the built-in font', () {
    String? line(String l) => drawableLine(l, inBuiltInFont);

    test('bullets, ticks and arrows', () {
      for (final b in bulletSigns.runes.map(String.fromCharCode)) {
        for (final typed in ['${b}Goods', '$b Goods', ' $b  Goods', '$b\uFE0F Goods']) {
          expect(line(typed)!.trim(), matches(RegExp('^[-*\u00B7] *Goods\$')), reason: typed);
        }
      }
      expect(line('Office \u2192 shop'), 'Office -> shop');
      expect(line('9 to 5 \u25CF Sunday closed'), '9 to 5 - Sunday closed');
    });

    test('plain spellings', () {
      for (final (typed, want) in [
        ('Brand\u2122 only', 'BrandTM only'), ('Late fee \u20AC5', 'Late fee EUR 5'), ('Late fee \u20B9 50', 'Late fee Rs.50'), ('Rs. 5  or \u20AC 5', 'Rs. 5  or EUR 5'),
        ('Bills \u2265 500 or \u2264 5', 'Bills >= 500 or <= 5'), ('\u22125 C, 6\u2033 pipe', '-5 C, 6" pipe'),
        ('Pay\u2009in\u2003cash\u3000only', 'Pay in cash only'), ('Bill \u2116 5', 'Bill No. 5'), ('Re\uFB01ll', 'Refill'),
        ('\u2460 No returns', '1. No returns'), ('\u2469No returns', '10. No returns'), ('\u2474 No returns', '1. No returns'),
        ('2\uFE0F\u20E3 No returns', '2. No returns'), ('\u278B No returns', '2. No returns'), ('See rule \u2461', 'See rule 2'),
        ('\u{1D413}\u{1D421}\u{1D41A}\u{1D427}\u{1D424} \u{1D7CF}\u{1D7CE}', 'Thank 10'), ('\uFF2F\uFF2B', 'OK'),
        ('cafe\u0301', 'cafe'), ('caf\u00E9 \u00BD \u00A35', 'caf\u00E9 \u00BD \u00A35'), ('No returns\u0964', 'No returns.'),
      ]) {
        expect(line(typed), want);
      }
    });

    test('an unknown sign goes, its line stays', () {
      for (final (typed, want) in [
        ('Thank you \u{1F60A} visit again', 'Thank you visit again'), ('Thank you\u{1F60A}visit again', 'Thank you visit again'),
        ('Thank you \u{1F60A}.', 'Thank you.'), ('\u260E 0000000000', '0000000000'), ('\u{1F468}\u200D\u{1F469}\u200D\u{1F467} Family shop', 'Family shop'),
        ('\u{1F1EE}\u{1F1F3} Made here', 'Made here'),
        // India, Oman: I N O M. Flags side by side spell nothing.
        ('\u{1F1EE}\u{1F1F3}\u{1F1F4}\u{1F1F2} delivery', 'delivery'), ('Delivery to \u{1F1EE}\u{1F1F3}\u{1F1F4}\u{1F1F2}', 'Delivery to'),
        ('We ship \u{1F1E6}\u{1F1EA}\u{1F1EE}\u{1F1F3}\u{1F1F4}\u{1F1F2}', 'We ship'), ('\u{1F1F3}\u{1F1F4} returns', 'returns'),
        ('\u270B Returns', 'Returns'), ('\u{1F514} \u25CF Goods', '- Goods'), ('\u26A0\uFE0F 1. Goods', '1. Goods'),
      ]) {
        expect(line(typed), want);
      }
    });

    test('digits on keys are one number', () {
      for (final (typed, want) in [
        ('1\uFE0F\u20E30\uFE0F\u20E3 days', '10 days'), ('7\uFE0F\u20E3 days return', '7 days return'), ('\u{1F51F} days', '10 days'),
        ('Within 1\uFE0F\u20E35\uFE0F\u20E3 days', 'Within 15 days'), ('Dial #\uFE0F\u20E31\uFE0F\u20E3', 'Dial #1'), ('*\uFE0F\u20E3 Goods', '* Goods'),
        ('0\uFE0F\u20E3 Returns', '0 Returns'),
        // A list: a number, then a capital.
        ('3\uFE0F\u20E3 No returns', '3. No returns'), ('3\uFE0F\u20E3No returns', '3. No returns'),
        ('1\uFE0F\u20E32\uFE0F\u20E3 No returns', '12. No returns'), ('\u{1F51F} No returns', '10. No returns'),
      ]) {
        expect(line(typed), want);
      }
      for (var d = 0; d <= 9; d++) {
        expect(line('$d\u20E3 days'), '$d days');
      }
    });

    test('letters in boxes and circles, and boxed words', () {
      for (final (typed, want) in [
        ('\u{1F17D}\u{1F17E}\uFE0F returns', 'NO returns'), ('\u{1F13D}\u{1F13E} returns', 'NO returns'), ('\u{1F15D}\u{1F15E} returns', 'NO returns'),
        ('\u24C3\u24DE returns', 'No returns'), ('\u{1F193} delivery', 'FREE delivery'), ('\u{1F193}delivery', 'FREE delivery'),
        ('Delivery \u{1F193}.', 'Delivery FREE.'), ('\u{1F195} stock', 'NEW stock'),
        ('\u{1F4AF}% cotton', '100% cotton'), ('5\u{1F4AF}', '5 100'), ('\u{1F4AF}5', '100 5'), ('1\u{1F51F}', '1 10'),
        ('\u{1F51F}\u{1F51F}', '10 10'), ('Get \u{1F51F}% off', 'Get 10% off'), ('Pay \u{1F4AF}.', 'Pay 100.'),
        ('(\u{1F51F} days)', '(10 days)'), ('(\u{1F193} delivery)', '(FREE delivery)'),
      ]) {
        expect(line(typed), want);
      }
    });

    test('up and down stay', () {
      expect(line('Price \u2191 5%'), 'Price up 5%');
      expect(line('Price\u2193'), 'Price down');
      expect(line('\u2B06\uFE0F This side'), 'up This side');
    });

    test('a struck line, or a "not" with no spelling, goes whole', () {
      for (final l in ['N\u0336o\u0336 returns', 'Old r\u0335ule', 'Old r\u0337ule', 'Price =\u0338 MRP', 'Price \u226E MRP', 'Price \u226F MRP']) {
        expect(line(l), isNull, reason: l);
        // Also when the font has the stroke.
        if (!l.contains(RegExp('[\u226E\u226F]'))) expect(drawableLine(l, (_) => true), isNull, reason: l);
      }
      expect(line('Price \u2260 MRP'), 'Price != MRP');
    });

    test('a cross keeps its "no"', () {
      for (final x in '\u2612\u2613\u2573\u2A2F\u{1F5D9}\u2297\u2298\u{1F6D1}\u{1F44E}\u{1F645}\u{1F6AD}\u{1F6B7}\u{1F4F5}\u{1F51E}\u{1F232}\u274C\u2717'.runes.map(String.fromCharCode)) {
        expect(line('$x Returns'), 'x Returns', reason: x);
        expect(line('$x\uFE0FReturns'), 'x Returns', reason: x);
      }
      expect(line('\u{1F645}\u{1F3FD}\u200D\u2642\uFE0F Returns'), 'x Returns');
      expect(line('Returns \u2612'), 'Returns x');
      expect(line('\u274C Returns'), 'x Returns');
      expect(line('\u{1F6AB} Exchange'), 'x Exchange');
    });

    test('a line goes whole with letters or figures it cannot draw, or with nothing left', () {
      for (final l in ['Goods \u0D35\u0D3F\u0D31', 'Goods \u0628\u0636\u0627\u0639\u0629', 'Goods \u9000', 'Pay \u2153 now',
        'Within \u096D days', 'Fee \u20BD50', '\u{1F60A} \u{1F60A}', '\u25CF', '\u2605\u2605\u2605 \u{1F60A}']) {
        expect(line(l), isNull, reason: l);
      }
      expect(line('-----'), '-----'); // typed so, drawn so
    });
  });

  test('the slip draws in every setting, width and state', () async {
    final all = {
      for (final k in ['show_business_name', 'show_address', 'show_phone', 'show_gstin', 'show_customer_name',
        'show_tax_breakdown', 'show_discount', 'show_party_balance', 'show_bill_no', 'show_date',
        'show_payment_status', 'show_barcode', 'show_upi', 'show_footer', 'show_terms']) k: false,
    };
    for (final s in [null, all, {'paper_width': '58'}]) {
      for (final status in ['PAID', 'UNPAID', 'VOIDED']) {
        final inv = Invoice(
          id: 'SAL-1700000000000-abc', clientName: 'Test Buyer', invoiceDate: '2026-12-20',
          grandTotal: 1218, paidAmount: status == 'PAID' ? 1218 : 0, paymentStatus: status,
          items: [{'name': 'Rice', 'quantity': 1, 'price': 1000, 'taxRate': 5}, {'name': 'Loose', 'quantity': 0.25, 'price': 400, 'taxRate': 18}],
        );
        final bytes = await buildPosReceiptPdf(inv, shop(s), taxMode: 'EXCLUSIVE', clientOutstanding: 500);
        expect(bytes.length, greaterThan(500));
      }
    }
  });

  group('a cancelled bill', () {
    Future<String> paper(String status, String payment, double paid) async => printed(await buildPosReceiptPdf(
            Invoice(
                id: 'INV-1', invoiceNumber: 'N1', clientName: 'Test Buyer', invoiceDate: '2026-12-20', status: status,
                grandTotal: 500, paidAmount: paid, paymentStatus: payment, items: const [{'name': 'Rice', 'quantity': 1, 'rate': 500}]),
            shop(null, {'invoice_terms': 'Payment due within 15 days.'}),
            clientOutstanding: 300))
        .join(' ');
    for (final (payment, paid) in [('UNPAID', 0.0), ('PARTIAL', 200.0), ('PAID', 500.0)]) {
      test('$payment, then cancelled: marked, nothing due, no QR', () async {
        final gone = await paper('CANCELLED', payment, paid);
        expect(gone, contains('VOIDED'));
        expect(gone, isNot(contains('sample@upi')));
        expect(gone, isNot(matches(RegExp('payment due|still due|owe now|scan to pay|[*] PAID', caseSensitive: false))));
        final live = await paper('ISSUED', payment, paid);
        expect(live, isNot(contains('VOIDED')));
        expect(live, contains('sample@upi'));
        if (payment != 'PAID') expect(live, allOf(contains('PAYMENT DUE'), contains('Scan to pay'), contains('Payment due')));
      });
    }
  });

  group('what the paper says', () {
    Invoice bill(List<Map<String, dynamic>> items) => Invoice(
        id: 'SAL-1-abc', clientName: 'Test Buyer', invoiceDate: '2026-12-20',
        grandTotal: 100, paidAmount: 0, paymentStatus: 'UNPAID', items: items);

    test('a quantity prints as sold, whatever its unit', () async {
      final want = {0.25: '0.25', 0.125: '0.125', 1.5: '1.5', 1000: '1000', 0.001: '0.001', 2.0: '2', 0.30000000000000004: '0.3'};
      for (final unit in [null, 'PCS', 'PACK', 'KG']) {
        for (final e in want.entries) {
          final inv = bill([{'name': 'Loose', 'quantity': e.key, 'rate': 40, 'unit': ?unit}]);
          final line = parsePdfItems(inv).single;
          expect(line.qtyWithUnit, '${e.value} ${unit ?? 'PCS'}'); // the A4 cell
          expect(printed(await buildPosReceiptPdf(inv, shop())), contains(e.value), reason: '$unit');
        }
      }
    });

    const malayalam = '\u0D28\u0D28\u0D4D\u0D26\u0D3F';
    test('a text the slip font cannot draw prints the English one', () async {
      final b = shop({
        'bill_title': malayalam, 'footer_message': '$malayalam!',
        'labels': {'billTo': malayalam, 'total': malayalam, 'subtotal': malayalam, 'phone': malayalam, 'gstin': malayalam, 'upi': malayalam},
      }, {'invoice_terms': malayalam});
      final inv = bill([{'name': 'Rice', 'quantity': 1, 'rate': 100}]);
      expect(printed(await buildPosReceiptPdf(inv, b)), printed(await buildPosReceiptPdf(inv, shop())));
      expect(b.billSettings.footerMessage, 'Thank You for Your Business!');
      // What the shop typed is not touched.
      expect(b.billSettings.raw['footer_message'], '$malayalam!');
    });

    test('typed quotes, dashes and the rupee sign keep the shop its text', () {
      expect(printableText('It\u2019s \u201Cfree\u201D over \u20B9 500 \u2013 caf\u00E9'), 'It\'s "free" over Rs.500 - caf\u00E9');
      // A sign it cannot draw goes, its text stays: title, footer and prefixes too.
      expect(printableText('Thanks \u{1F64F}'), 'Thanks');
      expect(printableText('\u2764\uFE0F Thank you \u{1F60A} visit again \u{1F64F}\u{1F3FD}.'), 'Thank you visit again.');
      expect(printableText('\u{1F64F}\u{1F64F}'), isNull);
      expect(printableText('\u2605\u2605\u2605'), isNull);
      expect(printableText('Thanks\n\u{1F64F}'), 'Thanks');
      expect(const BillSettings({'footer_message': '\u{1F64F}'}).footerMessage, 'Thank You for Your Business!');
    });
  });
}
