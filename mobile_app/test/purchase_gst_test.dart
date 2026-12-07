import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

const _shop = PurchaseGstShop(
    taxMode: 'EXCLUSIVE', registration: GstRegistration.regular, homeState: '32');

void main() {
  // These cover the payload once the server has 20270163; the switch itself
  // is in purchase_gst_server_switch_test.dart.
  setUp(() => PurchaseGstPayload.serverReady = true);
  tearDown(() {
    PurchaseGstPayload.decision = kPurchaseTotalRule;
    PurchaseGstPayload.serverReady = null;
  });

  group('GSTIN format (the server is the final check)', () {
    test('a good GSTIN passes, blank is allowed', () {
      expect(gstinProblem('32AAKFM4821C1ZQ'), isNull);
      expect(gstinProblem(' 32aakfm4821c1zq '), isNull);
      expect(gstinProblem(''), isNull);
      expect(gstinProblem(null), isNull);
    });
    test('wrong length says how many it has', () {
      expect(gstinProblem('32AAKFM4821'), contains('This one has 11'));
    });
    test('wrong shape is refused', () {
      expect(gstinProblem('32AAKFM4821C1XQ'), isNotNull); // 14th must be Z
      expect(gstinProblem('AAAKFM4821C1ZQ3'), isNotNull);
    });
    test('an unknown state code is refused', () {
      expect(gstinProblem('99AAKFM4821C1ZQ'), contains('state code'));
    });
  });

  group('which shops are asked for GST on purchases', () {
    test('regular GST shop: asked', () {
      final s = PurchaseGstShop.fromProfile(
          {'tax_mode': 'EXCLUSIVE', 'gst_no': '32AAACK1234L1Z5', 'state': 'Kerala'});
      expect(s.asksGst, isTrue);
      expect(s.homeState, '32');
      expect(s.pricesIncludeGstByDefault, isFalse);
    });
    test('no-GST shop (tax mode NONE): not asked', () {
      expect(
          PurchaseGstShop.fromProfile({'tax_mode': 'NONE', 'gst_no': '32AAACK1234L1Z5'})
              .asksGst,
          isFalse);
    });
    test('no shop GSTIN: not asked', () {
      expect(PurchaseGstShop.fromProfile({'tax_mode': 'EXCLUSIVE'}).asksGst, isFalse);
    });
    test('composition shop: not asked, same as a no-GST shop', () {
      expect(
          PurchaseGstShop.fromProfile({
            'tax_mode': 'EXCLUSIVE',
            'gst_no': '32AAACK1234L1Z5',
            'gst_registration_type': 'COMPOSITION'
          }).asksGst,
          isFalse);
    });
    test('INCLUSIVE shop starts each bill on "With GST"', () {
      expect(
          PurchaseGstShop.fromProfile(
                  {'tax_mode': 'INCLUSIVE', 'gst_no': '32AAACK1234L1Z5'})
              .pricesIncludeGstByDefault,
          isTrue);
    });
    test('state from the state name when there is no code', () {
      expect(
          PurchaseGstShop.fromProfile({'gst_no': '', 'state': 'Tamil Nadu'}).homeState,
          '33');
    });
  });

  group('rates', () {
    test('blank is no rate, 0 is a rate', () {
      expect(lineRate(''), isNull);
      expect(lineRate(null), isNull);
      expect(lineRate(0), 0);
      expect(lineRate('18'), 18);
      expect(lineRate(101), isNull);
    });
    test('fill from products reads taxRate only, never the 18 default column', () {
      expect(productRate({'taxRate': 5, 'tax_rate': 18}), 5);
      expect(productRate({'tax_rate': 18}), isNull);
    });
  });

  group('board 04 / 06 totals', () {
    test('four lines before GST: taxable, CGST, SGST, total, credit', () {
      final t = BillGstTotals.of([
        for (final (a, r) in [(9000.0, 5.0), (3240.0, 5.0), (3060.0, 18.0), (1200.0, 18.0)])
          computePurchaseLineTax(
              amount: a, rate: r, inclusive: false, shop: _shop,
              supplierGstin: '32AAKFM4821C1ZQ'),
      ]);
      expect(t.taxable, 16500.0);
      expect(t.cgst, 689.40);
      expect(t.sgst, 689.40);
      expect(t.billTotal, 17878.80);
      expect(t.itc, 1378.80);
      expect(t.notRecorded, 0);
    });

    test('board 11: with GST, the bill total does not change', () {
      final t = BillGstTotals.of([
        for (final (a, r) in [(9450.0, 5.0), (3402.0, 5.0), (1708.0, 18.0)])
          computePurchaseLineTax(
              amount: a, rate: r, inclusive: true, shop: _shop,
              supplierGstin: '32AAKFM4821C1ZQ'),
      ]);
      expect(t.billTotal, 14560.0);
      expect(t.tax, 872.54);
      expect(t.taxable, 13687.46);
    });

    test('supplier with no GSTIN: GST recorded, no credit', () {
      final t = BillGstTotals.of([
        computePurchaseLineTax(
            amount: 1000, rate: 18, inclusive: false, shop: _shop, supplierGstin: ''),
      ]);
      expect(t.tax, 180.0);
      expect(t.itc, 0.0);
    });
  });

  group('saved rows', () {
    test('a row with no rate and no split has no GST recorded', () {
      expect(rowHasGst({'tax_rate': null, 'cgst_amount': null}), isFalse);
      expect(rowHasGst({'tax_rate': 0}), isTrue);
      expect(rowHasGst({'igst_amount': 12.5}), isTrue);
    });
  });

  group('what process_purchase is sent', () {
    final tax = computePurchaseLineTax(
        amount: 1200, rate: 18, inclusive: false, shop: _shop,
        supplierGstin: '32AAKFM4821C1ZQ');

    test("the owner's decision: the with-GST line total, GST fields on", () {
      expect(PurchaseGstPayload.decision, PurchaseTotalRule.lineTotalWithGst);
      expect(PurchaseGstPayload.on, isTrue);
      final m = PurchaseGstPayload.processPurchaseMoney(typedAmount: 1200, tax: tax);
      expect(m['p_total_amount'], 1416.0);
      expect(m.containsKey('p_unit_cost'), isFalse); // the phone sends no cost
      final inc = computePurchaseLineTax(
          amount: 1416, rate: 18, inclusive: true, shop: _shop,
          supplierGstin: '32AAKFM4821C1ZQ');
      expect(PurchaseGstPayload.processPurchaseMoney(typedAmount: 1416, tax: inc)['p_total_amount'],
          1416.0); // With GST prices: the same total
    });

    test('no decision (switch off): exactly as before, the typed amount and nothing else', () {
      PurchaseGstPayload.decision = null;
      expect(PurchaseGstPayload.on, isFalse);
      expect(PurchaseGstPayload.processPurchaseMoney(typedAmount: 1200, tax: tax),
          {'p_total_amount': 1200});
      expect(PurchaseGstPayload.editLineMoney(typedAmount: 1200, tax: tax),
          {'total_amount': 1200});
    });

    test('line total with GST: total is the bill line, tax fields sent', () {
      PurchaseGstPayload.decision = PurchaseTotalRule.lineTotalWithGst;
      final m = PurchaseGstPayload.processPurchaseMoney(typedAmount: 1200, tax: tax);
      expect(m['p_total_amount'], 1416.0);
      expect(m['p_taxable_amount'], 1200.0);
      expect(m['p_tax_rate'], 18.0);
      expect(m['p_cgst_amount'], 108.0);
      expect(m['p_sgst_amount'], 108.0);
      expect(m['p_igst_amount'], 0.0);
      expect(m['p_itc_eligible'], isTrue);
      expect(m['p_supplier_gstin'], '32AAKFM4821C1ZQ');
      expect(m['p_place_of_supply'], '32');
      // The server's own check: tax is rate % of taxable, taxable <= total.
      final sum = (m['p_cgst_amount'] as double) +
          (m['p_sgst_amount'] as double) +
          (m['p_igst_amount'] as double);
      expect((sum - r2(1200 * 18 / 100)).abs() <= 0.05, isTrue);
      expect((m['p_taxable_amount'] as double) <= (m['p_total_amount'] as double), isTrue);
    });

    test('amount as typed: total unchanged, tax fields sent', () {
      final m = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 1200, tax: tax, rule: PurchaseTotalRule.amountAsTyped);
      expect(m['p_total_amount'], 1200.0);
      expect(m['p_tax_rate'], 18.0);
    });

    test('a line with no rate sends no tax fields (only the price choice), whatever the rule', () {
      final none = computePurchaseLineTax(
          amount: 500, rate: null, inclusive: false, shop: _shop);
      final m = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 500, tax: none, rule: PurchaseTotalRule.lineTotalWithGst);
      expect(m, {'p_total_amount': 500.0, 'p_prices_include_gst': false});
      final e = PurchaseGstPayload.editLineMoney(
          typedAmount: 500, tax: none, rule: PurchaseTotalRule.lineTotalWithGst);
      expect(e, {'total_amount': 500.0});
    });

    test('edit line keys are the edit_purchase_bill names', () {
      final e = PurchaseGstPayload.editLineMoney(
          typedAmount: 1416, tax: computePurchaseLineTax(
              amount: 1416, rate: 18, inclusive: true, shop: _shop,
              supplierGstin: '32AAKFM4821C1ZQ'),
          rule: PurchaseTotalRule.lineTotalWithGst);
      expect(e.keys.toSet(), {
        'total_amount', 'taxable_amount', 'tax_rate', 'cgst_amount',
        'sgst_amount', 'igst_amount', 'itc_eligible', 'supplier_gstin',
        'place_of_supply', 'prices_include_gst'
      });
      expect(e['total_amount'], 1416.0);
      expect(e['taxable_amount'], 1200.0);
    });
  });
}
