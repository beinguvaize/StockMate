import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/invoices/data/invoice_order.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';

Invoice inv(String id, String? number, String date) => Invoice.fromJson(
    {'id': id, 'tenant_id': 't', 'invoice_number': number, 'invoice_date': date});

List<String> order(List<Invoice> l) => [for (final i in newestInvoicesFirst(l)) i.id];

void main() {
  test('on one day 10000 stands above 9999', () {
    // As the server sends them: numbers sorted as text.
    expect(
        order([
          inv('a', 'INV/26-27/9999', '2026-11-24'),
          inv('b', 'INV/26-27/10001', '2026-11-24'),
          inv('c', 'INV/26-27/10000', '2026-11-24'),
          inv('d', 'INV/26-27/0002', '2026-11-24'),
        ]),
        ['b', 'c', 'a', 'd']);
  });
  test('the date first; without a number last on its day; equal ones stay', () {
    expect(
        order([
          inv('n', null, '2026-11-24'),
          inv('x', 'INV-7', '2026-11-24'),
          inv('y', 'INV-7', '2026-11-24'),
          inv('old', 'INV-99999', '2026-11-23'),
          inv('new', 'INV-1', '2026-11-25'),
        ]),
        ['new', 'x', 'y', 'n', 'old']);
  });
  test('no number is too long', () {
    expect(compareNumbers('A99999999999999999999999', 'A100000000000000000000000'), lessThan(0));
  });
}
