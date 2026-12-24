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

/// The product a scanned (or typed) [code] means, or null. Barcode first, then
/// SKU; the first product wins when two share a code.
Product? findByCode(List<Product> products, String code) =>
    findByCodeIn(products, code, barcodeOf: (p) => p.barcode, skuOf: (p) => p.sku);

/// [findByCode] for a list that is not the local products table (the purchase
/// form holds server rows).
T? findByCodeIn<T>(
  Iterable<T> products,
  String code, {
  required String? Function(T) barcodeOf,
  required String? Function(T) skuOf,
}) {
  final byBarcode = <String, T>{};
  final bySku = <String, T>{};
  for (final p in products) {
    for (final key in _barcodeKeys(barcodeOf(p))) {
      byBarcode.putIfAbsent(key, () => p);
    }
    final sku = _norm(skuOf(p));
    if (sku.isNotEmpty) bySku.putIfAbsent(sku, () => p);
  }
  for (final key in _barcodeKeys(code)) {
    final hit = byBarcode[key];
    if (hit != null) return hit;
  }
  final bySkuHit = bySku[_norm(code)];
  if (bySkuHit != null) return bySkuHit;
  // Labels printed from 12 digits carry a 13th, the check digit. Last, so a
  // product carrying the scanned code itself always comes first.
  final text = code.trim();
  if (isValidEan13(text)) {
    final head = text.substring(0, 12);
    final hit = byBarcode[head];
    if (hit != null && _norm(barcodeOf(hit)) == head) return hit;
  }
  return null;
}
