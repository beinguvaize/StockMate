import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/purchases/data/purchase_bill.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

const _shop = PurchaseGstShop(
    taxMode: 'EXCLUSIVE', registration: GstRegistration.regular, homeState: '32');

Map<String, dynamic> _row(String id, String bill, String date, double total,
        {double? rate, String? billNo, String status = 'RECEIVED'}) =>
    {
      'id': id,
      'bill_id': bill,
      'bill_no': billNo,
      'supplier_name': 'Supplier $bill',
      'date': date,
      'total_amount': total,
      'status': status,
      'tax_rate': rate,
    };

void main() {
  // These cover the payload once the server has 20270163; the switch itself
  // is in purchase_gst_server_switch_test.dart.
  setUp(() => PurchaseGstPayload.serverReady = true);
  tearDown(() {
    PurchaseGstPayload.decision = kPurchaseTotalRule;
    PurchaseGstPayload.serverReady = null;
  });

  group('board 12: bills with no GST recorded', () {
    final rows = [
      _row('a1', 'A', '2026-11-18', 9450, billNo: 'MW/377'),
      _row('a2', 'A', '2026-11-18', 3402, billNo: 'MW/377'),
      _row('b1', 'B', '2026-11-16', 1000, rate: 18),
      _row('c1', 'C', '2026-11-09', 500, rate: 5),
      _row('c2', 'C', '2026-11-09', 250), // one line missing: listed
      _row('d1', 'D', '2026-10-30', 800), // other month
      _row('e1', 'E', '2026-11-02', 700, status: 'CANCELLED'),
    ];

    test('one row per bill, a bill listed when any line lacks GST', () {
      final b = billsWithoutGst(rows, year: 2026, month: 11);
      expect(b.map((x) => x.billKey), ['A', 'C']);
      expect(b.first.total, 12852.0);
      expect(b.first.billNo, 'MW/377');
      expect(b[1].total, 750.0);
      expect(b[1].billNo, isNull); // "No bill no"
    });

    test('a bill with every line rated leaves the list', () {
      final fixed = [
        for (final r in rows) {...r, if (r['bill_id'] == 'C') 'tax_rate': 5}
      ];
      expect(billsWithoutGst(fixed, year: 2026, month: 11).map((x) => x.billKey), ['A']);
    });

    test('an old row without bill_id is its own bill', () {
      final b = billsWithoutGst([
        {..._row('z1', 'Z', '2026-11-01', 100), 'bill_id': null},
      ], year: 2026, month: 11);
      expect(b.single.billKey, 'z1');
    });

    test('a ready has_gst flag is used', () {
      final b = billsWithoutGst([
        {..._row('y1', 'Y', '2026-11-01', 100), 'has_gst': true},
      ], year: 2026, month: 11);
      expect(b, isEmpty);
    });
  });

  group('board 11: add GST to a saved bill', () {
    final bill = PurchaseBill.fromRows('A', [
      {
        ..._row('a1', 'A', '2026-11-18', 9450, billNo: 'MW/377'),
        'supplier_id': 'SUP-1', 'payment_type': 'CREDIT', 'linked_product_id': 'P1',
        'quantity': 20, 'notes': 'n1',
      },
      {
        ..._row('a2', 'A', '2026-11-18', 1708, billNo: 'MW/377'),
        'supplier_id': 'SUP-1', 'payment_type': 'CREDIT', 'linked_product_id': 'P2',
        'quantity': 18,
      },
    ], products: {
      'P1': {'id': 'P1', 'name': 'Rice', 'taxRate': 5},
      'P2': {'id': 'P2', 'name': 'Paste', 'taxRate': 18, 'tax_rate': 18},
    }, supplier: {'gstin': '32AAKFM4821C1ZQ'});

    test('rates fill from products; names and flags come through', () {
      expect(bill.lines.map((l) => l.productTaxRate), [5, 18]);
      expect(bill.lines.map((l) => l.productName), ['Rice', 'Paste']);
      expect(bill.anyWithoutGst, isTrue);
      expect(bill.total, 11158.0);
    });

    test('with the switch off, nothing about GST is sent', () {
      PurchaseGstPayload.decision = null;
      final p = addGstBillParams(
          tenantId: 'T', bill: bill, rates: [5, 18], inclusive: true, shop: _shop);
      final lines = (p['p_lines'] as List).cast<Map<String, dynamic>>();
      expect(lines.first.containsKey('tax_rate'), isFalse);
      expect(lines.first['total_amount'], 9450);
    });

    test('every line is sent with the bill header; GST taken out of the saved total', () {
      final p = addGstBillParams(
          tenantId: 'T', bill: bill, rates: [5, 18], inclusive: true, shop: _shop,
          userId: 'U', rule: PurchaseTotalRule.lineTotalWithGst);
      expect(p['p_bill_id'], 'A');
      expect(p['p_supplier_id'], 'SUP-1');
      expect(p['p_payment_type'], 'CREDIT');
      expect(p['p_date'], '2026-11-18');
      expect(p['p_bill_no'], 'MW/377');
      final lines = (p['p_lines'] as List).cast<Map<String, dynamic>>();
      expect(lines.map((l) => l['id']), ['a1', 'a2']);
      expect(lines[0]['product_id'], 'P1');
      expect(lines[0]['quantity'], 20.0);
      expect(lines[0]['notes'], 'n1');
      expect(lines[0]['total_amount'], 9450.0); // bill total unchanged
      expect(lines[0]['taxable_amount'], 9000.0);
      expect(lines[0]['cgst_amount'], 225.0);
      expect(lines[1]['taxable_amount'], 1447.46);
      expect(lines[1]['itc_eligible'], isTrue);
    });

    test('a line left without a rate sends no tax keys (its saved tax stays)', () {
      final p = addGstBillParams(
          tenantId: 'T', bill: bill, rates: [5, null], inclusive: true, shop: _shop,
          rule: PurchaseTotalRule.lineTotalWithGst);
      final lines = (p['p_lines'] as List).cast<Map<String, dynamic>>();
      expect(lines[1].containsKey('tax_rate'), isFalse);
      expect(lines[1]['total_amount'], 1708.0);
    });
  });
}
