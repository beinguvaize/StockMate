// The refund a return gives back, as the server records it
// (sales_return_refund_total, 20270171). Same figures as the web's
// src/lib/returnRefund.test.js and the DEV sample.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/return_refund.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart';

void main() {
  // 2 x 250 at 18% and 1 x 500 at 5%, order discount 100.
  final items = [
    {'id': 'A', 'quantity': 2, 'rate': 250, 'taxRate': 18},
    {'id': 'B', 'quantity': 1, 'rate': 500, 'taxRate': 5},
  ];
  final oneA = [(id: 'A', quantity: 1.0, rate: 250.0, taxRate: 0.0)];

  test('EXCLUSIVE flagged bill: units less their share, plus GST (DEV: 265.50, GST 40.50)', () {
    final r = returnRefund(
        billItems: items, billDiscount: 100, flagged: true, lines: oneA, taxMode: 'EXCLUSIVE');
    expect(r.lines.single.share, 25);
    expect(r.lines.single.taxRate, 18);
    expect(r.gst, 40.5);
    expect(r.total, 265.5);
  });

  test('INCLUSIVE flagged bill: units less their share (DEV: 225.00, GST 34.32)', () {
    final r = returnRefund(
        billItems: items, billDiscount: 100, flagged: true, lines: oneA, taxMode: 'INCLUSIVE');
    expect(r.total, 225);
    expect(r.gst, 34.32);
  });

  test('the whole bill back gives back the whole bill', () {
    final all = [
      (id: 'A', quantity: 2.0, rate: 250.0, taxRate: 0.0),
      (id: 'B', quantity: 1.0, rate: 500.0, taxRate: 0.0),
    ];
    expect(returnRefund(billItems: items, billDiscount: 100, flagged: true, lines: all, taxMode: 'EXCLUSIVE').total, 1003.5);
    expect(returnRefund(billItems: items, billDiscount: 100, flagged: true, lines: all, taxMode: 'INCLUSIVE').total, 900);
  });

  test('any other bill: units x rate, as before', () {
    for (final mode in ['EXCLUSIVE', 'INCLUSIVE']) {
      final r = returnRefund(
          billItems: items, billDiscount: 100, flagged: false, lines: oneA, taxMode: mode);
      expect(r.total, 250);
      expect(r.gst, 0);
      expect(r.shareTotal, 0);
    }
  });

  // The figures of supabase/tests/no_gst_return_discount_test.sql and the web's test.
  test('a shop without GST: less their part by value of the discount (20270294)', () {
    double back(List<(double, double)> bill, double discount, List<(double, double)> lines) =>
        returnRefund(
          billItems: [
            for (final (i, (q, r)) in bill.indexed) {'id': 'ABC'[i], 'quantity': q, 'rate': r},
          ],
          billDiscount: discount,
          flagged: false,
          taxMode: 'NONE',
          lines: [
            for (final (i, (q, r)) in lines.indexed)
              if (q > 0) (id: 'ABC'[i], quantity: q, rate: r, taxRate: 0.0),
          ],
        ).total;
    expect(back([(10, 100)], 100, [(10, 100)]), 900);
    expect(back([(3, 100), (1, 200)], 50, [(1, 100)]), 90);
    expect(back([(3, 100), (1, 200)], 50, [(2, 100), (1, 200)]), 360);
    expect(back([(1, 333.33)], 41.67, [(1, 333.33)]), 291.66);
    expect(back([(1, 100)], 120, [(1, 100)]), 0);
    expect(back([(2, 100)], 0, [(1, 100)]), 100);
    expect(back([(2, 0)], 10, [(2, 95)]), 190);
  });

  test('a value booked at another figure than the form showed is said', () {
    expect(returnValueNote(shown: 1000, booked: 900),
        'Booked at ${rupees(900)}, not the ${rupees(1000)} on the form.');
    expect(returnValueNote(shown: 900, booked: 900), isNull);
    expect(returnValueNote(shown: 900, booked: null), contains('could not be read back'));
  });
}
