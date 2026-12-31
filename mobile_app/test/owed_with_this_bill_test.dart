// The checkout's "With this bill": already owed + this bill - paid now.
// Same figure as the web's owedAfterBill for the same inputs.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart'
    show owedWithThisBill;

void main() {
  test('part payment is taken off: 500 owed, 1000 bill, 300 paid -> 1200', () {
    expect(owedWithThisBill(500, 1000, 300, credit: true), 1200);
  });

  test('credit with nothing typed pays nothing now: 500 + 1000', () {
    expect(owedWithThisBill(500, 1000, null, credit: true), 1500);
  });

  test('cash with nothing typed pays the bill: still 500', () {
    expect(owedWithThisBill(500, 1000, null, credit: false), 500);
  });

  test('paid in full or more: the old dues only, never lower here', () {
    expect(owedWithThisBill(500, 1000, 1000, credit: true), 500);
    expect(owedWithThisBill(500, 1000, 1200, credit: false), 500);
  });

  test('cash bill with less typed than the bill: the rest goes on account', () {
    expect(owedWithThisBill(250.5, 389.25, 100, credit: false), 539.75);
  });

  test('a negative typed amount counts as nothing paid, as on the web', () {
    expect(owedWithThisBill(500, 1000, -50, credit: true), 1500);
  });
}
