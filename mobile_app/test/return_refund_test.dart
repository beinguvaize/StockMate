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

  test('one product at two prices: the discount share of its own line (server: 20270253)', () {
    double back(List<double> prices, String mode) => returnRefund(
          billItems: [
            {'id': 'A', 'quantity': 5, 'rate': 100, 'taxRate': 5},
            {'id': 'A', 'quantity': 5, 'rate': 0, 'taxRate': 5},
            {'id': 'B', 'quantity': 1, 'rate': 1000, 'taxRate': 5},
          ],
          billDiscount: 300, flagged: true, taxMode: mode,
          lines: [for (final p in prices) (id: 'A', quantity: 5.0, rate: p, taxRate: 5.0)],
        ).total;
    expect(back([100], 'EXCLUSIVE'), 420); // was 472.50
    expect(back([0, 100], 'EXCLUSIVE'), 420);
    expect(back([100], 'INCLUSIVE'), 400);
  });

  test('a price near a bill price: up to 0.00501 away, as the server counts it', () {
    for (final price in [10.0, 33.33, 999.99, 12345.67]) {
      double share(double away) => returnRefund(
            billItems: [
              {'id': 'A', 'quantity': 5, 'rate': 5 * price, 'taxRate': 5},
              {'id': 'A', 'quantity': 5, 'rate': price, 'taxRate': 5},
            ],
            billDiscount: 3 * price, flagged: true, taxMode: 'EXCLUSIVE',
            lines: [(id: 'A', quantity: 5.0, rate: double.parse((price + away).toStringAsFixed(5)), taxRate: 5.0)],
          ).lines.single.share;
      final own = share(0);
      final first = share(1); // no price of the bill: the first line's terms
      expect(own, closeTo(price / 2, 0.05));
      expect(first, greaterThan(own));
      for (final away in [0.005, 0.00501, -0.005, -0.00501]) {
        expect(share(away), own, reason: '$price $away');
      }
      for (final away in [0.00502, 0.0051, -0.00502, -0.0051]) {
        expect(share(away), closeTo(first, 0.000001), reason: '$price $away');
      }
    }
  });

  test('one product at two GST rates: each line gives back its own (server: 20270253)', () {
    double back(double a, double b, List<(double, double)> lines, {double discount = 0, String mode = 'EXCLUSIVE'}) =>
        returnRefund(
          billItems: [
            {'id': 'A', 'quantity': 1, 'rate': 100, 'taxRate': a},
            {'id': 'A', 'quantity': 1, 'rate': 100, 'taxRate': b},
          ],
          billDiscount: discount, flagged: true, taxMode: mode,
          lines: [for (final l in lines) (id: 'A', quantity: l.$2, rate: 100.0, taxRate: l.$1)],
        ).total;
    expect(back(5, 18, [(5, 1), (18, 1)]), 223); // was 210
    expect(back(18, 5, [(18, 1), (5, 1)]), 223); // was 236
    expect(back(5, 18, [(18, 1)]), 118); // was 105
    expect(back(5, 18, [(5, 1), (18, 1)], discount: 20), 200.7);
    expect(back(5, 18, [(18, 1), (18, 1)]), 223);
    expect(back(5, 18, [(5, 2)]), 210); // one line over both rates: as before
    expect(back(5, 18, [(5, 1), (18, 1)], mode: 'INCLUSIVE'), 200);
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
