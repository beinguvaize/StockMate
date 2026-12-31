// What _submit sends as p_total_amount: the figure the checkout shows.
// EXCLUSIVE shops pay tax on top; INCLUSIVE takes it out of the price.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/print/pos_receipt_pdf.dart';
import 'package:mobile_app/core/database/database.dart' show Product;
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart'
    show CartItem, saleTotals;
import 'package:mobile_app/core/utils/order_discount.dart';

CartItem line(double price, double qty, double rate) => CartItem(
      product: Product(
          id: 'P', tenantId: 'T', name: 'Soap', costPrice: 0, sellingPrice: price,
          stock: 100, taxRate: rate, cessRate: 0),
      quantity: qty,
    );

void main() {
  // 2 x 100 @18% and 1 x 50 @5%: lines 250, tax 36 + 2.5.
  final cart = [line(100, 2, 18), line(50, 1, 5)];

  test('EXCLUSIVE sends lines + tax at each product\'s own rate', () {
    final t = saleTotals(cart, 'EXCLUSIVE', 0);
    expect(t.net, closeTo(288.5, 0.001));
    expect(t.gross, closeTo(288.5, 0.001));
  });

  test('a missing tax_mode is treated as EXCLUSIVE, as the checkout does', () {
    expect(saleTotals(cart, null, 0).net, closeTo(288.5, 0.001));
  });

  test('INCLUSIVE and NONE are unchanged: the lines are the price', () {
    expect(saleTotals(cart, 'INCLUSIVE', 0).net, 250);
    expect(saleTotals(cart, 'NONE', 0).net, 250);
  });

  test('EXCLUSIVE: the discount comes off the taxable value, GST on what is left', () {
    // lines 250; discount 25 -> shares 20 (200/250) and 5; GST 180 x 18% + 45 x 5%
    final t = saleTotals(cart, 'EXCLUSIVE', 25);
    expect(t.discount, 25);
    expect(t.gstAfterDiscount, isTrue);
    expect(t.tax, closeTo(32.4 + 2.25, 0.0001));
    expect(t.net, closeTo(250 - 25 + 34.65, 0.0001));
    // Never more than the lines; nothing left to tax.
    final big = saleTotals(cart, 'EXCLUSIVE', 9999);
    expect(big.discount, 250);
    expect(big.net, 0);
    // INCLUSIVE: the bill drops by exactly the discount (20270171).
    expect(saleTotals(cart, 'INCLUSIVE', 50).net, 200);
    expect(saleTotals(cart, 'INCLUSIVE', 50).gstAfterDiscount, isTrue);
    expect(saleTotals(cart, 'NONE', 50).gstAfterDiscount, isFalse);
  });

  test('INCLUSIVE sample bill: GST out of each line less its share (web and DEV sale_gst_amount: 90.07)', () {
    final sample = [line(250, 2, 18), line(500, 1, 5)];
    final t = saleTotals(sample, 'INCLUSIVE', 100);
    expect(t.net, 900);
    expect(roundPaisa(t.tax), 90.07); // the old rule: 100.08
    expect(t.gstAfterDiscount, isTrue);
    final none = saleTotals(sample, 'INCLUSIVE', 0);
    expect(roundPaisa(none.tax), 100.08);
  });

  test('the INCLUSIVE receipt shows the after-discount GST only for a bill made by the rule', () {
    final items = [
      PdfLineItem(name: 'A', qty: 2, price: 250, taxRate: 18),
      PdfLineItem(name: 'B', qty: 1, price: 500, taxRate: 5),
    ];
    final r = ReceiptTotals.compute(items,
        taxMode: 'INCLUSIVE', recordedTotal: 900, discount: 100, gstAfterDiscount: true);
    expect(r.tax, 90.07);
    expect(r.adjustment, 0);
    expect(r.subtotal + r.tax - r.discount, closeTo(900, 0.005));
    final old = ReceiptTotals.compute(items, taxMode: 'INCLUSIVE', recordedTotal: 900, discount: 100);
    expect(old.tax, 100.08);
    expect(old.adjustment, 0);
  });

  test('the sample bill: same figures as web and DEV process_sale', () {
    final sample = [line(250, 2, 18), line(500, 1, 5)];
    final t = saleTotals(sample, 'EXCLUSIVE', 100);
    expect(roundPaisa(t.tax), 103.5);
    expect(roundPaisa(t.net), 1003.5);
    expect(roundPaisa(t.gross), 1115); // the old rule charged 1115 - 100 = 1015
  });

  test('shares: in proportion, the last line takes the rounding remainder', () {
    expect(orderDiscountShares([100, 100, 100], 10).shares, [3.33, 3.33, 3.34]);
    expect(orderDiscountShares([1, 7], 1).shares, [0.13, 0.87]);
    expect(orderDiscountShares([100], -5).discount, 0);
  });

  test('the default paid amount is the corrected total', () {
    final t = saleTotals(cart, 'EXCLUSIVE', 10);
    expect(t.net, closeTo(250 - 10 + (192 * 0.18 + 48 * 0.05), 0.0001));
  });

  test('the offline receipt prints that same total', () {
    final items = [
      PdfLineItem(name: 'Soap', qty: 2, price: 100, taxRate: 18),
      PdfLineItem(name: 'Pen', qty: 1, price: 50, taxRate: 5),
    ];
    final sent = roundPaisa(saleTotals(cart, 'EXCLUSIVE', 10).net);
    final r = ReceiptTotals.compute(items,
        taxMode: 'EXCLUSIVE', recordedTotal: sent, discount: 10);
    expect(r.total, closeTo(sent, 0.005));
    expect(r.adjustment, 0);
    expect(r.tax, closeTo(36.96, 0.005));
    expect(r.subtotal + r.tax - r.discount, closeTo(sent, 0.005));
    // A bill from before the rule (GST before the discount) still prints as it was.
    final old = ReceiptTotals.compute(items, taxMode: 'EXCLUSIVE', recordedTotal: 278.5, discount: 10);
    expect(old.tax, 38.5);
    expect(old.adjustment, 0);
  });
}
