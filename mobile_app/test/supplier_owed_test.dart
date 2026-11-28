// "You owe" a supplier = the supplier ledger's closing balance, as web.
// Mirrors src/lib/supplierOwed.test.js fixture for fixture.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/clients_suppliers/data/supplier_owed.dart';

const suppliers = [
  (id: 's1', name: 'Supplier One'),
  (id: 's2', name: 'Supplier Two'),
  (id: 's3', name: 'Supplier Three'),
];

Map<String, dynamic> bill(Map<String, dynamic> o) => {
      'payment_type': 'CREDIT',
      'date': '2026-11-01',
      'created_at': '${o['date'] ?? '2026-11-01'}T10:00:00Z',
      ...o,
    };

void main() {
  test('a bill less what was paid on it', () {
    final by = closingBySupplier(suppliers, purchases: [
      bill({'id': 'p1', 'supplier_id': 's1', 'date': '2026-11-01', 'total_amount': 1000, 'paid_amount': 400}),
      bill({'id': 'p2', 'supplier_id': 's1', 'date': '2026-11-03', 'total_amount': 500, 'paid_amount': 500, 'payment_type': 'CASH'}),
    ]);
    expect(by['s1'], 600);
  });

  test('takes off debit notes and money paid on account, as the ledger does', () {
    final by = closingBySupplier(
      suppliers,
      purchases: [bill({'id': 'p1', 'supplier_id': 's1', 'total_amount': 1000, 'paid_amount': 0})],
      purchaseReturns: [{'id': 'r1', 'supplier_id': 's1', 'date': '2026-11-05', 'total_amount': 150}],
      supplierPayments: [
        {'id': 'pay1', 'supplier_id': 's1', 'date': '2026-11-06', 'amount': 200},
        {'id': 'pay2', 'supplier_id': 's1', 'date': '2026-11-06', 'amount': 999, 'deleted_at': 'x'},
      ],
    );
    expect(by['s1'], 650);
  });

  test('a later payment against a bill is counted once', () {
    final by = closingBySupplier(
      suppliers,
      purchases: [bill({'id': 'p1', 'supplier_id': 's1', 'total_amount': 1000, 'paid_amount': 300})],
      supplierPayments: [{'id': 'pay1', 'supplier_id': 's1', 'date': '2026-11-04', 'amount': 300, 'purchase_id': 'p1'}],
    );
    expect(by['s1'], 700);
  });

  test('a balance below zero is an advance, not owed', () {
    final by = closingBySupplier(
      suppliers,
      purchases: [bill({'id': 'p1', 'supplier_id': 's1', 'total_amount': 100, 'paid_amount': 0})],
      supplierPayments: [{'id': 'pay1', 'supplier_id': 's1', 'date': '2026-11-04', 'amount': 400}],
    );
    expect(by['s1'], -300);
  });

  test('matches older rows by supplier name, and reads total_cost when there is no total_amount', () {
    final by = closingBySupplier(suppliers, purchases: [
      bill({'id': 'p9', 'supplier_name': 'Supplier Two', 'total_cost': 250}),
    ]);
    expect(by['s2'], 250);
    expect(by['s1'], 0);
  });

  test('summary: owed per supplier', () {
    final by = closingBySupplier(suppliers, purchases: [
      bill({'id': 'a', 'supplier_id': 's1', 'total_amount': 100}),
      bill({'id': 'b', 'supplier_id': 's2', 'total_amount': 900, 'paid_amount': 100}),
      bill({'id': 'c', 'supplier_id': 's3', 'total_amount': 50, 'paid_amount': 50}),
    ]);
    expect(by, {'s1': 100, 's2': 800, 's3': 0});
    expect(by.values.where((v) => v > 0).fold<double>(0, (t, v) => t + v), 900);
  });

  test('bill lines are grouped by bill_id, else by supplier + date + method within 10 minutes', () {
    final bills = groupPurchasesIntoBills([
      {'id': 'l1', 'bill_id': 'B1', 'total_amount': 100, 'paid_amount': 0},
      {'id': 'l2', 'bill_id': 'B1', 'total_amount': 50, 'paid_amount': 0},
      {'id': 'l3', 'supplier_id': 's1', 'date': '2026-11-01', 'payment_type': 'CASH', 'created_at': '2026-11-01T10:00:00Z', 'total_amount': 10},
      {'id': 'l4', 'supplier_id': 's1', 'date': '2026-11-01', 'payment_type': 'CASH', 'created_at': '2026-11-01T10:05:00Z', 'total_amount': 10},
      {'id': 'l5', 'supplier_id': 's1', 'date': '2026-11-01', 'payment_type': 'CASH', 'created_at': '2026-11-01T11:00:00Z', 'total_amount': 10},
    ]);
    expect(bills.map((b) => b.lines.map((l) => l['id']).join(',')), ['l1,l2', 'l3,l4', 'l5']);
    expect(bills.first.total, 150);
  });

  test('nobody is zero, not an error', () {
    expect(closingBySupplier(const []), isEmpty);
    expect(supplierClosing(supplierId: 'x'), 0);
  });
}
