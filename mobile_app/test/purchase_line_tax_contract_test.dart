// Conformance with the shared purchase line GST rule.
//
// The cases live in shared/fixtures/purchase_line_tax.json, next to the web
// code that must pass the same file (src/lib/purchaseLineTax.js). Add a case
// to the JSON, not here, so both surfaces are held to it.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

void main() {
  final fx = jsonDecode(
          File('../shared/fixtures/purchase_line_tax.json').readAsStringSync())
      as Map<String, dynamic>;
  final cases = (fx['cases'] as List).cast<Map<String, dynamic>>();

  test('the fixture file has 15+ cases', () {
    expect(cases.length, greaterThanOrEqualTo(15));
  });

  for (final c in cases) {
    test(c['why'], () {
      final i = c['input'] as Map<String, dynamic>;
      final e = c['expect'] as Map<String, dynamic>;
      final t = computePurchaseLineTax(
        amount: (i['amount'] as num).toDouble(),
        rate: (i['rate'] as num?)?.toDouble(),
        inclusive: i['inclusive'] as bool,
        shop: PurchaseGstShop.fromProfile(
            Map<String, dynamic>.from(i['business'] as Map)),
        supplierGstin: i['supplierGstin'] as String?,
      );
      final got = <String, dynamic>{
        'recorded': t.recorded,
        'interstate': t.interstate,
        'taxRate': t.taxRate,
        'taxable': t.taxable,
        'cgst': t.cgst,
        'sgst': t.sgst,
        'igst': t.igst,
        'tax': t.tax,
        'billTotal': t.billTotal,
        'itcEligible': t.itcEligible,
        'stockAmount': t.stockAmount,
        'supplierGstin': t.supplierGstin,
        'placeOfSupply': t.placeOfSupply,
      };
      for (final k in e.keys) {
        final want = e[k];
        final have = got[k];
        if (want is num && have is num) {
          expect(have.toDouble(), closeTo(want.toDouble(), 1e-9), reason: k);
        } else {
          expect(have, want, reason: k);
        }
      }
    });
  }
}
