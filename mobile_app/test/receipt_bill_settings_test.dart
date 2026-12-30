// The slip the phone draws itself (no network, or the web page failed) shows
// what the shop chose in its receipt settings, and names each GST rate.
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/print/bill_settings.dart';
import 'package:mobile_app/core/print/pos_receipt_pdf.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';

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
}
