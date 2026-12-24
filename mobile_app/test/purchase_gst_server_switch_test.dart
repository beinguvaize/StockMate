// The switch to the server's purchase-bill rules (20270163): the phone sends
// the new parameters only once the server has them, and a call queued on
// either side of the switch replays as it was built.
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/features/purchases/data/purchase_bill.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

const _shop = PurchaseGstShop(
    taxMode: 'EXCLUSIVE', registration: GstRegistration.regular, homeState: '32');
const _gstin = '32AAKFM4821C1ZQ';

/// process_purchase as production has it today (before 20270163).
const _oldParams = {
  'p_id', 'p_product_id', 'p_quantity', 'p_total_amount', 'p_supplier_id',
  'p_payment_type', 'p_date', 'p_notes', 'p_user_id', 'p_location_id',
  'p_tenant_id', 'p_bill_no', 'p_paid_amount', 'p_taxable_amount',
  'p_tax_rate', 'p_cgst_amount', 'p_sgst_amount', 'p_igst_amount',
  'p_itc_eligible', 'p_supplier_gstin', 'p_place_of_supply',
};

/// After 20270163: the same names plus two trailing defaults. The old
/// signature is dropped, but every old name is still accepted.
final _newParams = {..._oldParams, 'p_round_off', 'p_prices_include_gst'};

PurchaseLineTax _tax(double amount, double? rate, {bool inclusive = false}) =>
    computePurchaseLineTax(
        amount: amount, rate: rate, inclusive: inclusive, shop: _shop,
        supplierGstin: _gstin);

void main() {
  tearDown(() {
    PurchaseGstPayload.decision = kPurchaseTotalRule;
    PurchaseGstPayload.serverReady = null;
  });

  group('reading the probe of purchases.prices_include_gst', () {
    test('no error: the server has the new rules', () {
      expect(serverHasBillGst(errored: false), isTrue);
    });
    test('the column is missing: the server does not have them yet', () {
      expect(serverHasBillGst(errored: true, code: '42703',
          message: 'column purchases.prices_include_gst does not exist'), isFalse);
      expect(serverHasBillGst(errored: true, code: 'PGRST204'), isFalse);
      expect(serverHasBillGst(errored: true,
          message: 'column "prices_include_gst" does not exist'), isFalse);
    });
    test('anything else (offline, timeout, server down): not known', () {
      expect(serverHasBillGst(errored: true, code: '503'), isNull);
      expect(serverHasBillGst(errored: true, message: 'SocketException'), isNull);
    });
  });

  group('before the server is known or ready', () {
    test('not known yet: the GST fields stay hidden', () {
      PurchaseGstPayload.serverReady = null;
      expect(PurchaseGstPayload.on, isFalse);
    });

    test('old server: the call is exactly what the phone sends today', () {
      PurchaseGstPayload.serverReady = false;
      expect(PurchaseGstPayload.on, isFalse);
      final m = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 1200, tax: _tax(1200, 18), roundOff: 0.4);
      expect(m, {'p_total_amount': 1200});
      expect(PurchaseGstPayload.editLineMoney(typedAmount: 1200, tax: _tax(1200, 18)),
          {'total_amount': 1200});
    });

    test('a call built before the switch uses only names the new server accepts', () {
      PurchaseGstPayload.serverReady = false;
      final m = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 1200, tax: _tax(1200, 18));
      final call = {..._oldParams.map((k) => MapEntry(k, null)).fold<Map<String, dynamic>>(
          {}, (a, e) => a..[e.key] = e.value), ...m};
      expect(_oldParams.containsAll(call.keys), isTrue);
      expect(_newParams.containsAll(call.keys), isTrue); // replays after the switch
    });
  });

  group('new server', () {
    setUp(() => PurchaseGstPayload.serverReady = true);

    test('switched on', () => expect(PurchaseGstPayload.on, isTrue));

    test('with-GST total, the price choice on every line of a GST bill', () {
      final before = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 1200, tax: _tax(1200, 18));
      expect(before['p_total_amount'], 1416.0);
      expect(before['p_prices_include_gst'], isFalse);
      expect(before.containsKey('p_round_off'), isFalse);
      expect(before.containsKey('p_unit_cost'), isFalse);

      final withGst = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 1416, tax: _tax(1416, 18, inclusive: true));
      expect(withGst['p_total_amount'], 1416.0);
      expect(withGst['p_prices_include_gst'], isTrue);

      // A line with no rate on a GST bill still says how prices were typed.
      final noRate = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 500, tax: _tax(500, null, inclusive: true));
      expect(noRate, {'p_total_amount': 500.0, 'p_prices_include_gst': true});
      expect(_newParams.containsAll(withGst.keys), isTrue);
    });

    test('a shop not asked for GST sends no price choice', () {
      expect(PurchaseGstPayload.processPurchaseMoney(typedAmount: 500),
          {'p_total_amount': 500.0});
    });

    test('the round-off is inside the line total and sent beside it', () {
      final m = PurchaseGstPayload.processPurchaseMoney(
          typedAmount: 1200, tax: _tax(1200, 18), roundOff: -0.4);
      expect(m['p_total_amount'], 1415.6);
      expect(m['p_round_off'], -0.4);
      // The server's check: total - round-off = taxable + GST.
      final gst = (m['p_cgst_amount'] as double) + (m['p_sgst_amount'] as double);
      expect(((m['p_total_amount'] as double) - (m['p_round_off'] as double) -
              (m['p_taxable_amount'] as double) - gst).abs() <= 0.05, isTrue);
    });

    test('edit: a line without GST gets it, keeping its saved round-off', () {
      // Saved total 1416.4 with a round-off of 0.4: the amount is 1416.
      final e = PurchaseGstPayload.editLineMoney(
          typedAmount: 1416.4, savedRoundOff: 0.4,
          tax: _tax(1416, 18, inclusive: true));
      expect(e['total_amount'], 1416.4);
      expect(e['taxable_amount'], 1200.0);
      expect(e['prices_include_gst'], isTrue);
      expect(e.containsKey('round_off'), isFalse); // the server keeps it
    });

    test('edit: a line that already has GST is left as saved', () {
      final e = PurchaseGstPayload.editLineMoney(
          typedAmount: 1416, alreadyHasGst: true, tax: _tax(1416, 18));
      expect(e, {'total_amount': 1416});
    });
  });

  group('the bill round-off', () {
    test('from the printed total, up to Rs 1 either way', () {
      expect(billRoundOff(printedTotal: 1416, linesTotal: 1415.6), 0.4);
      expect(billRoundOff(printedTotal: 1415, linesTotal: 1415.6), -0.6);
      expect(billRoundOff(printedTotal: 1417, linesTotal: 1415.6), 0);
      expect(billRoundOff(printedTotal: null, linesTotal: 1415.6), 0);
      expect(billRoundOff(printedTotal: 1415.6, linesTotal: 1415.6), 0);
    });
    test('carried by the last line with an amount', () {
      expect(roundOffCarrier([100, 200, 0]), 1);
      expect(roundOffCarrier([0, 0]), -1);
    });
  });

  group('add GST to a saved bill', () {
    final bill = PurchaseBill.fromRows('B1', [
      {'id': 'L1', 'linked_product_id': 'P1', 'quantity': 2, 'total_amount': 1416.4,
        'round_off': 0.4},
      {'id': 'L2', 'linked_product_id': 'P2', 'quantity': 1, 'total_amount': 590,
        'tax_rate': 18, 'cgst_amount': 45, 'sgst_amount': 45},
    ], supplier: {'gstin': _gstin});

    test('reads the saved round-off', () {
      expect(bill.lines[0].roundOff, 0.4);
      expect(bill.lines[1].roundOff, 0);
    });

    test('new server: only lines without GST are taxed, round-off kept', () {
      PurchaseGstPayload.serverReady = true;
      final p = addGstBillParams(
          tenantId: 'T', bill: bill, rates: [18, 18], inclusive: true, shop: _shop);
      final lines = (p['p_lines'] as List).cast<Map<String, dynamic>>();
      expect(lines[0]['total_amount'], 1416.4);
      expect(lines[0]['taxable_amount'], 1200.0);
      expect(lines[0]['prices_include_gst'], isTrue);
      expect(lines[1]['total_amount'], 590.0);
      expect(lines[1].containsKey('tax_rate'), isFalse);
      expect(lines[1].containsKey('prices_include_gst'), isFalse);
    });
  });

  group('plain headings for the new refusals', () {
    test('round-off too big', () {
      final r = purchaseGstRefusal(
          'PostgrestException(message: PURCHASE_ROUND_OFF_TOO_BIG: a bill\'s round-off can be at most 1.00 either way (got 1.5))');
      expect(r?.title, 'Round-off is more than ₹1');
      expect(describeRefusal('PURCHASE_ROUND_OFF_TOO_BIG: x', rpcName: 'process_purchase').title,
          'Round-off is more than ₹1');
    });
    test('total mismatch', () {
      expect(purchaseGstRefusal('PURCHASE_TOTAL_MISMATCH: line total 1 is not')?.title,
          'Line total does not match its GST');
      expect(describeRefusal('PURCHASE_TOTAL_MISMATCH: y').title,
          'Line total does not match its GST');
    });
    test('edit needs an update', () {
      expect(purchaseGstRefusal('PURCHASE_EDIT_NEEDS_UPDATE: update the app')?.title,
          'Update the app to edit this bill');
      expect(describeRefusal('PURCHASE_EDIT_NEEDS_UPDATE: z').title,
          'Update the app to edit this bill');
    });
    test('anything else: no heading of its own', () {
      expect(purchaseGstRefusal('boom'), isNull);
    });
  });
}
