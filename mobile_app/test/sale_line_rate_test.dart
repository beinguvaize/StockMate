// Owner's decision (Dec 2026): a sale line never invents 18% GST. It charges
// the product's own taxRate; a product with no rate charges 0%. Web's
// calculateGST was changed to match (it used to fall back to 18%); these pin
// that the phone already behaves this way and stays so.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart' show Product;
import 'package:mobile_app/core/database/mirror_tables.dart' show productFromServer;
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart'
    show CartItem, saleTotals;

CartItem line(double price, double rate) => CartItem(
      product: Product(
          id: 'P', tenantId: 'T', name: 'Item', costPrice: 0, sellingPrice: price,
          stock: 100, taxRate: rate, cessRate: 0),
      quantity: 1,
    );

Map<String, dynamic> row(Object? taxRate, {bool omit = false}) => {
      'id': 'P1', 'tenant_id': 'T', 'name': 'Item',
      if (!omit) 'taxRate': taxRate,
    };

void main() {
  test('a server product with a rate keeps it on the phone', () {
    expect(productFromServer(row(12)).taxRate.value, 12);
    expect(productFromServer(row(0)).taxRate.value, 0);
  });

  test('a server product with no rate is stored as 0, never 18', () {
    expect(productFromServer(row(null)).taxRate.value, 0);
    expect(productFromServer(row(null, omit: true)).taxRate.value, 0);
  });

  test('the bill charges the product rate, and 0 when it has none', () {
    expect(saleTotals([line(100, 12)], 'EXCLUSIVE', 0).net, closeTo(112, 0.001));
    expect(saleTotals([line(100, 0)], 'EXCLUSIVE', 0).net, 100);
    expect(saleTotals([line(100, 18), line(100, 0)], 'EXCLUSIVE', 0).net,
        closeTo(218, 0.001));
  });

  test('a NONE-mode shop is unchanged: no GST even with a product rate', () {
    expect(saleTotals([line(100, 18), line(50, 0)], 'NONE', 0).net, 150);
  });
}
