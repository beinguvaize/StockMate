// The rules behind the phone's barcodes (lib/core/utils/barcode.dart), the
// same cases as the web's inStoreBarcode and twelveDigitBarcode tests.

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/utils/barcode.dart';

/// The one product on a code, or null. Several is asserted where it is meant.
Product? findByCode(List<Product> list, String code) {
  final hits = ProductCodes(list).find(code);
  expect(hits.length, lessThan(2), reason: 'one product expected for $code');
  return hits.isEmpty ? null : hits.single;
}

Product p(String id, {String? barcode, String? sku}) => Product(
    id: id, tenantId: 'T1', name: id, sku: sku, barcode: barcode,
    costPrice: 0, sellingPrice: 1, stock: 1, taxRate: 0, cessRate: 0);

class _Zero implements Random {
  @override
  int nextInt(int max) => 0;
  @override
  bool nextBool() => false;
  @override
  double nextDouble() => 0;
}

void main() {
  test('a made code is a valid EAN-13 beginning 29', () {
    for (var i = 0; i < 500; i++) {
      final c = makeInStoreBarcode({});
      expect(isValidEan13(c), isTrue, reason: c);
      expect(c, startsWith('29'));
    }
  });

  test('a taken code is not handed out; the last resort is valid too', () {
    final only = '290000000000${ean13CheckDigit('290000000000')}';
    final c = makeInStoreBarcode({only}, random: _Zero());
    expect(c, isNot(only));
    expect(c, startsWith('29'));
    expect(isValidEan13(c), isTrue);
  });

  test('barcode before SKU; leading zeros and spaces do not matter', () {
    final list = [p('sku', sku: '8901'), p('bar', barcode: '8901'), p('upc', barcode: '012345678905')];
    expect(findByCode(list, '8901')?.id, 'bar');
    expect(findByCode(list, '12345678905')?.id, 'upc');
    expect(findByCode(list, '0012345678905')?.id, 'upc');
    expect(findByCode([p('a', sku: 'Rice 5')], 'rice5')?.id, 'a');
    expect(findByCode(list, 'nothing'), isNull);
  });

  test('a code printed with 21 finds its product', () {
    final old = '211234500380${ean13CheckDigit('211234500380')}';
    expect(findByCode([p('soap', barcode: old), p('tomato', sku: '12345')], old)?.id, 'soap');
  });

  test('a 13-digit scan of a stored 12: found, after the whole code, never with a wrong check digit', () {
    const typed = '123456789013';
    final full = typed + ean13CheckDigit(typed);
    final bad = '$typed${(int.parse(ean13CheckDigit(typed)) + 1) % 10}';
    expect(findByCode([p('a', barcode: typed)], full)?.id, 'a');
    expect(findByCode([p('a', barcode: typed), p('b', barcode: full)], full)?.id, 'b');
    expect(findByCode([p('a', barcode: typed)], bad), isNull);
  });

  test('every product on a code is returned, in any list order', () {
    final a = p('a', barcode: '8901'), b = p('b', barcode: '08901'), c = p('c', sku: 'X'), d = p('d', sku: 'x');
    for (final list in [
      [a, b, c, d],
      [d, c, b, a],
    ]) {
      final codes = ProductCodes(list);
      expect(codes.find('8901').map((e) => e.id).toSet(), {'a', 'b'});
      expect(codes.find('X').map((e) => e.id).toSet(), {'c', 'd'});
    }
  });
}
