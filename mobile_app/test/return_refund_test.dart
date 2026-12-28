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

  // The figures of supabase/tests/bill_keeps_gst_way_test.sql, part 1, and the web's test.
  test('by the bill\'s own GST way, and the last return closes the bill (20270295)', () {
    final bill = [
      {'id': 'A', 'quantity': 5, 'rate': 100, 'taxRate': 18},
      {'id': 'B', 'quantity': 1, 'rate': 250, 'taxRate': 5},
    ];
    const ways = ['EXCLUSIVE', 'INCLUSIVE', 'NONE'];
    for (final way in ways) {
      for (final shop in ways) {
        for (final d in [0.0, 50.0]) {
          final total = way == 'EXCLUSIVE' ? (d > 0 ? 795.67 : 852.5) : 750 - d;
          ReturnRefund back(List<(String, double, double)> lines, KnownBill k) => returnRefund(
              billItems: bill, billDiscount: d, flagged: way != 'NONE', taxMode: shop, known: k,
              lines: [for (final (id, q, r) in lines) (id: id, quantity: q, rate: r, taxRate: 0.0)]);
          final first = back([('A', 2, 100)], KnownBill(way, total)).total;
          expect(first, closeTo((200 - 200 * d / 750) * (way == 'EXCLUSIVE' ? 1.18 : 1), 0.02), reason: '$way $shop $d');
          final rest = back([('A', 3, 100), ('B', 1, 250)], KnownBill(way, total, {'A': 2}, first)).total;
          expect(first + rest, closeTo(total, 1e-9), reason: '$way $shop $d');
          // another price is not a rounding: it stays what it is
          final wrong = back([('A', 5, 50), ('B', 1, 250)], KnownBill(way, total)).total;
          expect((wrong - total).abs() > 1, isTrue);
        }
      }
    }
  });

  // The server counts exactly (20270295: abs(r.own - c.rest) <= 1); in doubles 2.14 - 1.14
  // is a hair over 1. The same cases as the web's returnRefund.test.js.
  group('exactly a rupee is still a rounding, a paisa more is not', () {
    int lastOf(int own, int rest) => (100 *
            returnRefund(
              billItems: [{'id': 'A', 'quantity': 1, 'rate': own / 100}],
              billDiscount: 0, flagged: false, taxMode: 'NONE',
              known: KnownBill('NONE', rest / 100),
              lines: [(id: 'A', quantity: 1.0, rate: own / 100, taxRate: 0.0)],
            ).total)
        .round();

    test('at 1.14 and 2.14', () {
      expect([lastOf(114, 214), lastOf(214, 114)], [214, 114]);
      expect([lastOf(114, 215), lastOf(215, 114)], [114, 215]);
    });
    test('so at every amount, either way round', () {
      final off = <(int, int)>[];
      for (var p = 0; p <= 50000; p++) {
        for (final (own, rest) in [(p, p + 100), (p + 100, p)]) {
          if (lastOf(own, rest) != rest) off.add((own, rest));
        }
        for (final (own, rest) in [(p, p + 101), (p + 101, p)]) {
          if (lastOf(own, rest) != own) off.add((own, rest));
        }
      }
      expect(off.length, 0, reason: '${off.take(5)}');
    });
    test('also when the rest is what earlier returns left', () {
      // 5.35 paid, 3.21 given back before: 2.14 is left.
      final r = returnRefund(
        billItems: [{'id': 'A', 'quantity': 2, 'rate': 1.14}],
        billDiscount: 0, flagged: false, taxMode: 'NONE',
        known: const KnownBill('NONE', 5.35, {'A': 1}, 3.21),
        lines: [(id: 'A', quantity: 1.0, rate: 1.14, taxRate: 0.0)],
      );
      expect(r.total, 2.14);
    });
  });

  test('what the server says of a bill', () {
    final k = KnownBill.fromRows([
      {'way': 'NONE', 'paid': 750}
    ], [
      {'total_amount': 200, 'items': [{'id': 'A', 'quantity': 2}]},
      {'total_amount': '50.5', 'items': [{'id': 'A', 'quantity': 0.5}]},
    ])!;
    expect((k.way, k.paid, k.back['A'], k.returned), ('NONE', 750.0, 2.5, 250.5));
    expect(KnownBill.fromRows([{'way': 'NONE', 'paid': null}], [])!.paid, isNull);
    expect(KnownBill.fromRows([], []), isNull);
  });
}
