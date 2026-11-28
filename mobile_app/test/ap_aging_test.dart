// "Money to Pay" ages what is still unpaid on each credit bill, by the same
// rule as the Suppliers screens' ageing (party_aging.dart supplierBillUnpaid).

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:mobile_app/features/reports/presentation/ap_aging_screen.dart';

Map<String, dynamic> bill(Map<String, dynamic> o) => {
      'id': 'P1', 'supplier_id': 'S1', 'supplier_name': 'Supplier',
      'date': '2026-09-01', 'payment_type': 'CREDIT',
      'total_amount': 5000, 'paid_amount': 0, ...o,
    };

void main() {
  test('a part-paid credit bill is aged at what is still unpaid', () {
    final d = apAgedDocs([bill({'paid_amount': 1000})]);
    expect(d.single.amount, 4000);
  });
  test('a settled bill is left out, and so is overpaid', () {
    expect(apAgedDocs([bill({'paid_amount': 5000})]), isEmpty);
    expect(apAgedDocs([bill({'paid_amount': 5200})]), isEmpty);
    expect(apAgedDocs([bill({'paid_amount': 4999.995})]), isEmpty);
  });
  test('nothing paid (or paid_amount absent): the whole bill', () {
    expect(apAgedDocs([bill({})]).single.amount, 5000);
    expect(apAgedDocs([bill({})..remove('paid_amount')]).single.amount, 5000);
  });
  test('cash bills are not money to pay', () {
    expect(apAgedDocs([bill({'payment_type': 'CASH'})]), isEmpty);
  });
  test('same rule as the Suppliers screens ageing', () {
    final rows = [bill({'paid_amount': 1000}), bill({'id': 'P2', 'paid_amount': 5000})];
    final report = apAgedDocs(rows).fold<double>(0, (s, d) => s + d.amount);
    final screens = supplierAging(rows, DateTime(2026, 11, 28))['S1']!.total;
    expect(report, screens);
    expect(supplierBillUnpaid(bill({'paid_amount': 1000})), 4000);
  });
}
