// Owner approved: a SERVICE sells at stock 0. Same rule as the web till
// (InvoiceBuilder: getAvailableStock -> Infinity, outOfStock = !isSvc && stock <= 0)
// and the server (process_sale's negative-stock guard skips SERVICE; a trigger
// drops their movement_log / inventory_balances rows).

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart' show Product;
import 'package:mobile_app/core/utils/stock_levels.dart';
import 'package:mobile_app/core/utils/units.dart' show exceedsStock;

Product item(double stock, String? type) => Product(
    id: 'P', tenantId: 'T', name: 'Item', costPrice: 0, sellingPrice: 100,
    stock: stock, taxRate: 0, cessRate: 0, productType: type);

void main() {
  test('a service at 0 stock can go on the bill, any quantity', () {
    final s = item(0, 'SERVICE');
    expect(s.unsellable, isFalse);
    expect(s.stockOut, isFalse);
    expect(s.sellableQty, double.infinity);
    expect(exceedsStock(250, s.sellableQty), isFalse);
  });

  test('the type is read case-insensitively', () {
    expect(item(0, 'service').unsellable, isFalse);
    expect(item(0, ' Service ').isService, isTrue);
  });

  test('goods at 0 are still blocked, and capped at their stock', () {
    for (final t in [null, 'STANDARD', 'FINISHED']) {
      expect(item(0, t).unsellable, isTrue, reason: '$t');
      expect(item(5, t).sellableQty, 5);
      expect(exceedsStock(6, item(5, t).sellableQty), isTrue);
    }
  });

  test('RAW is not exempt at the till, as on web', () {
    expect(item(0, 'RAW').unsellable, isTrue);
    expect(item(3, 'RAW').sellableQty, 3);
  });
}
