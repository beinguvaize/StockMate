import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/purchases/data/bill_read.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

// A bill as extract-bill returns it: line amounts before GST, the totals
// printed at the foot.
Map<String, dynamic> _bill({double biscuitRate = 18, double total = 17878.80}) => {
      'supplier_name': 'Test Wholesale',
      'gstin': '32aakfm4821c1zq',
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
      'total': total,
    };

const _shop = PurchaseGstShop(
    taxMode: 'EXCLUSIVE', registration: GstRegistration.regular, homeState: '32');

BillGstTotals _worked(ReadBill b, {Map<int, double>? rates}) => BillGstTotals.of([
      for (var i = 0; i < b.lines.length; i++)
        computePurchaseLineTax(
            amount: b.lines[i].amount,
            rate: rates?[i] ?? b.lines[i].taxRate,
            inclusive: b.amountsIncludeGst,
            shop: _shop,
            supplierGstin: b.gstin),
    ]);

void main() {
  group('bill reader line total (the bug: amount before GST saved as the total)', () {
    test('a line read before GST fills the total WITH its GST', () {
      final b = ReadBill.fromJson(_bill());
      expect(b.amountsIncludeGst, isFalse);
      // 1,200 + 18% = 1,416, not 1,200.
      expect(readBillLineTotal(b.lines[3], amountsIncludeGst: false), 1416.0);
      expect(readBillLineTotal(b.lines[0], amountsIncludeGst: false), 9450.0);
    });

    test('the filled lines add up to the bill total, not the taxable value', () {
      final b = ReadBill.fromJson(_bill());
      final sum = b.lines.fold<double>(
          0, (s, l) => s + readBillLineTotal(l, amountsIncludeGst: false));
      expect(r2(sum), closeTo(17878.80, 0.001));
    });

    test('a corrected rate is used for the total', () {
      final b = ReadBill.fromJson(_bill(biscuitRate: 12));
      expect(readBillLineTotal(b.lines[3], amountsIncludeGst: false, rateOverride: 18),
          1416.0);
    });

    test('a line with no rate, or 0%, keeps its amount', () {
      const l = ReadBillLine(amount: 500, taxRate: null);
      expect(readBillLineTotal(l, amountsIncludeGst: false), 500.0);
      const z = ReadBillLine(amount: 500, taxRate: 0);
      expect(readBillLineTotal(z, amountsIncludeGst: false), 500.0);
    });

    test('lines printed with GST in them are not taxed again', () {
      final raw = _bill();
      final items = (raw['items'] as List).cast<Map<String, dynamic>>();
      for (final it in items) {
        it['amount'] = r2((it['amount'] as num) * (1 + (it['tax_rate'] as num) / 100));
      }
      final b = ReadBill.fromJson(raw);
      expect(b.amountsIncludeGst, isTrue);
      expect(readBillLineTotal(b.lines[3], amountsIncludeGst: true), 1416.0);
    });
  });

  group('what the reader read', () {
    test('bill number, GSTIN (cleaned) and date are taken from the bill', () {
      final b = ReadBill.fromJson(_bill());
      expect(b.billNo, 'TW/0418');
      expect(b.gstin, '32AAKFM4821C1ZQ');
      expect(b.date, DateTime(2026, 12, 4));
      expect(b.lines.map((l) => l.taxRate), [5, 5, 18, 18]);
    });

    test('a short GSTIN is dropped, not matched', () {
      final raw = _bill()..['gstin'] = '32AAKF';
      expect(ReadBill.fromJson(raw).gstin, isNull);
    });
  });

  group('check against the bill', () {
    test('board 07: every figure matches', () {
      final b = ReadBill.fromJson(_bill());
      final c = checkBill(b, _worked(b));
      expect(c.verdict, BillCheckVerdict.matches);
      expect(c.rows.map((r) => r.label), ['Taxable', 'CGST', 'SGST', 'Bill total']);
      expect(c.message, 'Matches the bill. The GST rates are used as read.');
    });

    test('board 08: one rate misread, GST is 72.00 less than the bill', () {
      final b = ReadBill.fromJson(_bill(biscuitRate: 12));
      final c = checkBill(b, _worked(b));
      expect(c.verdict, BillCheckVerdict.differs);
      expect(c.ok, isFalse);
      expect(c.rows[1].workedOut, 653.40);
      expect(c.rows[3].workedOut, 17806.80);
      expect(c.message,
          'GST is ₹72.00 less than the bill. Check the rate on each line: one may be misread.');
    });

    test('correcting the rate makes it match', () {
      final b = ReadBill.fromJson(_bill(biscuitRate: 12));
      expect(checkBill(b, _worked(b, rates: {3: 18})).verdict, BillCheckVerdict.matches);
    });

    test('a printed round-off of under a rupee still matches, and is named', () {
      final b = ReadBill.fromJson(_bill(total: 17879));
      final c = checkBill(b, _worked(b));
      expect(c.verdict, BillCheckVerdict.matches);
      expect(c.message, contains('round-off of ₹0.20'));
    });

    test('a total off by more than a rupee does not match', () {
      final b = ReadBill.fromJson(_bill(total: 17900));
      final c = checkBill(b, _worked(b));
      expect(c.verdict, BillCheckVerdict.differs);
      expect(c.message, startsWith('The bill total is ₹21.20 more'));
    });

    test('an IGST bill compares IGST', () {
      final raw = _bill()
        ..['gstin'] = '33AABCT1332L1ZZ'
        ..['cgst'] = 0
        ..['sgst'] = 0
        ..['igst'] = 1378.80;
      final b = ReadBill.fromJson(raw);
      final c = checkBill(b, _worked(b));
      expect(c.rows.map((r) => r.label), ['Taxable', 'IGST', 'Bill total']);
      expect(c.verdict, BillCheckVerdict.matches);
    });

    test('totals not read: no verdict either way', () {
      final raw = _bill()
        ..['taxable'] = 0
        ..['total'] = 0
        ..['cgst'] = 0
        ..['sgst'] = 0;
      final b = ReadBill.fromJson(raw);
      final c = checkBill(b, _worked(b));
      expect(c.verdict, BillCheckVerdict.totalsNotRead);
      expect(c.ok, isTrue);
    });
  });

  group('which line looks misread', () {
    test('board 08: the biscuits line read at 12% is pointed at', () {
      final b = ReadBill.fromJson(_bill(biscuitRate: 12));
      final rates = [for (final l in b.lines) l.taxRate];
      final sus = suspectRateLines(b, rates,
          (r) => _worked(b, rates: {for (var i = 0; i < r.length; i++) i: r[i]!}));
      expect(sus, [3]);
    });
    test('nothing is pointed at when the GST matches', () {
      final b = ReadBill.fromJson(_bill());
      final rates = [for (final l in b.lines) l.taxRate];
      expect(
          suspectRateLines(b, rates,
              (r) => _worked(b, rates: {for (var i = 0; i < r.length; i++) i: r[i]!})),
          isEmpty);
    });
  });
}
