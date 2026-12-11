// The refund a return gives back, as the server records it
// (sales_return_refund_total, 20270171). Same figures as the web's
// src/lib/returnRefund.test.js and the DEV sample.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/return_refund.dart';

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
    for (final mode in ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
      final r = returnRefund(
          billItems: items, billDiscount: 100, flagged: false, lines: oneA, taxMode: mode);
      expect(r.total, 250);
      expect(r.gst, 0);
      expect(r.shareTotal, 0);
    }
  });
}
