import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';

// The Day Book adds in whole paise (as the web does). Made-up figures.
const at = '2026-12-17T10:00:00Z';

DayBookLedger day({
  double opening = 0,
  List<double> tillCash = const [], List<double> tillUpi = const [],
  List<double> collected = const [], List<double> credit = const [],
  List<double> spent = const [], List<double> bought = const [],
  List<double> suppliers = const [], List<double> refunded = const [],
}) {
  List<Map<String, dynamic>> rows(String k, List<double> l, Map<String, dynamic> Function(double) f) =>
      [for (final (i, v) in l.indexed) {'id': '$k$i', 'created_at': at, ...f(v)}];
  return computeDayBookLedger(
    date: '2026-12-17', openingBal: opening, isLocked: false, rec: null, hasOpening: true,
    sales: rows('S', credit, (v) => {'totalAmount': v, 'paymentMethod': 'CREDIT'}),
    saleLedger: [
      ...rows('C', tillCash, (v) => {'ref_id': 'OLD', 'amount': v, 'direction': 'IN', 'mode': 'CASH', 'note': 'POS sale'}),
      ...rows('U', tillUpi, (v) => {'ref_id': 'OLD', 'amount': v, 'direction': 'IN', 'mode': 'UPI', 'note': 'POS sale'}),
    ],
    collections: rows('P', collected, (v) => {'amount': v, 'payment_method': 'CASH'}),
    expenses: rows('E', spent, (v) => {'amount': v, 'payment_method': 'CASH'}),
    purchases: rows('B', bought, (v) => {'total_amount': v, 'payment_type': 'CASH'}),
    purchaseLedger: [
      for (final (i, v) in bought.indexed) {'id': 'X$i', 'ref_id': 'B$i', 'amount': v, 'direction': 'OUT', 'mode': 'CASH'},
    ],
    supplierPayments: rows('Y', suppliers, (v) => {'amount': v, 'payment_method': 'CASH'}),
    refunds: rows('R', refunded, (v) => {'amount': v, 'method': 'CASH'}),
  );
}

void main() {
  test('a day that ends on 0 is 0, not a deficit', () {
    final l = day(tillCash: [100.10, 200.20], spent: [300.30]);
    expect(l.closingBal, 0);
    expect(l.isDeficit, isFalse);
    expect(l.entries.last.runningBalance, 0);
  });

  test('a day that is one paisa short still is a deficit', () {
    final l = day(tillCash: [100.10, 200.20], spent: [300.31]);
    expect(l.closingBal, -0.01);
    expect(l.isDeficit, isTrue);
  });

  test('a closing saved with a hair on it before reads as its paise value', () {
    final r = DayBookRecord.fromMap({'id': 'd', 'opening_balance': 100.10 + 200.20, 'closing_balance': 100.10 + 200.20 - 300.30});
    expect([r.openingBalance, r.closingBalance], [300.30, 0]);
  });

  test('200 made-up days: every figure is the whole-paise sum', () {
    final rnd = Random(628);
    for (var i = 0; i < 200; i++) {
      final p = [for (var k = 0; k < 8; k++) [for (var j = 0; j < 12; j++) rnd.nextInt(99999)]];
      final r = [for (final l in p) [for (final v in l) v / 100]];
      int sum(int k) => p[k].fold(0, (a, b) => a + b);
      final open = rnd.nextInt(99999);
      final l = day(opening: open / 100, tillCash: r[0], tillUpi: r[1], collected: r[2], credit: r[3], spent: r[4], bought: r[5], suppliers: r[6], refunded: r[7]);
      final cashIn = sum(0) + sum(2), cashOut = sum(4) + sum(5) + sum(6) + sum(7);
      expect([l.cashSales, l.bankSales, l.cashCollect, l.creditSales, l.totalExpenses, l.totalPurchPaid, l.cashRefunds, l.cashIn, l.cashOut, l.closingBal],
          [for (final v in [sum(0), sum(1), sum(2), sum(3), sum(4), sum(5) + sum(6), sum(7), cashIn, cashOut, open + cashIn - cashOut]) v / 100]);
      expect(l.entries.last.runningBalance, l.closingBal);
    }
  });
}
