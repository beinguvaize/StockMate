// Product barcodes, the same rules as the web:
//  - making one: src/lib/labelPrint.js (genInternalBarcode)
//  - finding a scan: src/lib/pos/catalog.js (resolveScan), with barcodeKeys
//    and skuNorm from src/lib/offline/normalise.js
// Change them together.

import 'dart:math';

import 'package:mobile_app/core/database/database.dart';

/// First digits of a code we make. 20 to 29 is the in-store range; 20, 21 and
/// 22 are what a weighing scale prints. Codes made before this begin with 21
/// and stay valid: a scan looks for the product carrying the whole code.
const inStorePrefix = '29';

/// The 13th digit of an EAN-13 whose first 12 are [body12].
String ean13CheckDigit(String body12) {
  var sum = 0;
  for (var i = 0; i < 12; i++) {
    sum += int.parse(body12[i]) * (i.isEven ? 1 : 3);
  }
  return ((10 - (sum % 10)) % 10).toString();
}

bool isValidEan13(String v) =>
    RegExp(r'^\d{13}$').hasMatch(v) && ean13CheckDigit(v.substring(0, 12)) == v[12];

/// Where new codes' digits come from; a test sets it.
Random barcodeRandom = Random();

/// A new in-store EAN-13 that none of [taken] already is.
String makeInStoreBarcode(Set<String> taken, {Random? random}) {
  final rnd = random ?? barcodeRandom;
  String withCheck(String body) => body + ean13CheckDigit(body);
  for (var i = 0; i < 50; i++) {
    final body = StringBuffer(inStorePrefix);
    for (var d = 0; d < 10; d++) {
      body.write(rnd.nextInt(10));
    }
    final code = withCheck(body.toString());
    if (!taken.contains(code)) return code;
  }
  final now = DateTime.now().millisecondsSinceEpoch.toString();
  return withCheck(inStorePrefix + now.substring(now.length - 10));
}

/// A code or SKU as it is compared: no spaces, any case.
String _norm(String? raw) => (raw ?? '').replaceAll(RegExp(r'\s'), '').toLowerCase();

/// Every form of a barcode that finds its product: a number also answers
/// without its leading zeros (UPC-A and its EAN-13).
List<String> _barcodeKeys(String? raw) {
  final base = _norm(raw);
  if (base.isEmpty) return const [];
  final keys = <String>{base};
  if (RegExp(r'^\d+$').hasMatch(base)) {
    final stripped = base.replaceFirst(RegExp(r'^0+'), '');
    if (stripped.isNotEmpty) keys.add(stripped);
  }
  return keys.toList()..sort();
}

/// Which products a scanned (or typed) code means. Barcode first, then SKU,
/// the web till's order. EVERY product on the code is returned: nothing stops
/// two carrying one, and the list's order changes with each sync, so "the
/// first" would be a different product from one customer to the next.
///
/// Built once for a product list; [find] is then a lookup.
class CodeLookup<T> {
  CodeLookup(Iterable<T> products,
      {required String? Function(T) barcodeOf, required String? Function(T) skuOf})
      : _barcodeOf = barcodeOf {
    for (final p in products) {
      for (final key in _barcodeKeys(barcodeOf(p))) {
        (_byBarcode[key] ??= []).add(p);
      }
      final sku = _norm(skuOf(p));
      if (sku.isNotEmpty) (_bySku[sku] ??= []).add(p);
    }
  }

  final String? Function(T) _barcodeOf;
  final _byBarcode = <String, List<T>>{};
  final _bySku = <String, List<T>>{};

  List<T> find(String code) {
    final byBarcode = <T>{for (final key in _barcodeKeys(code)) ...?_byBarcode[key]};
    if (byBarcode.isNotEmpty) return byBarcode.toList();
    final bySku = _bySku[_norm(code)];
    if (bySku != null) return bySku;
    // Labels printed from 12 digits carry a 13th, the check digit. Last, so a
    // product carrying the scanned code itself always comes first.
    final text = code.trim();
    if (!isValidEan13(text)) return const [];
    final head = text.substring(0, 12);
    return [
      for (final p in _byBarcode[head] ?? <T>[])
        if (_norm(_barcodeOf(p)) == head) p,
    ];
  }
}

/// The lookup over the local products table.
class ProductCodes extends CodeLookup<Product> {
  ProductCodes(super.products) : super(barcodeOf: (p) => p.barcode, skuOf: (p) => p.sku);
}
