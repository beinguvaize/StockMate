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

// First three digits of a 13-digit code: numbers a shop gives itself (ours
// start 29, older ones 21) and scale labels, coupons, refund slips, magazines
// and books.
const _notProducts = [(20, 29), (40, 49), (50, 59), (200, 299), (977, 979), (980, 999)];

/// The code worth looking up for [raw] (8 or 13 digits; 12 gets a leading 0),
/// or null. The server decides (supabase/functions/catalog-lookup/gtin.ts);
/// this only saves a pointless call. The web has the same rule
/// (src/lib/gtin.js), and all of them run shared/fixtures/gtin_cases.json.
String? lookupCode(String raw) {
  final text = raw.replaceAll(RegExp(r'\s'), '');
  if (!RegExp(r'^(\d{8}|\d{12}|\d{13})$').hasMatch(text)) return null;
  if (RegExp(r'^0+$').hasMatch(text)) return null; // its check digit is right
  // A shorter code is the same sum with zeros in front.
  if (!isValidEan13(text.padLeft(13, '0'))) return null;
  if (text.length == 8) return text.startsWith(RegExp('[02]')) ? null : text;
  final code = text.padLeft(13, '0');
  final prefix = int.parse(code.substring(0, 3));
  return _notProducts.any((r) => prefix >= r.$1 && prefix <= r.$2) ? null : code;
}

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
