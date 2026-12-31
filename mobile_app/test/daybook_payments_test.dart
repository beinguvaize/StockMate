import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// The web's rule for money paid out (src/lib/dayBookView.js): a purchase on
// credit moves nothing; money paid to suppliers counts in cash or bank out.
// Made-up figures. closingBal is what Close Day saves as closing_balance, and
// totalExpenses + totalPurchPaid as total_expenses.
const today = '2026-12-17';

Map<String, dynamic> purchase(String id, double amt, String? type) =>
    {'id': id, 'total_amount': amt, 'payment_type': type, 'created_at': '${today}T09:00:00Z'};

Map<String, dynamic> paid(String id, double amt, String? method,
        {String? name, String? bill}) =>
    {
      'id': id,
      'amount': amt,
      'payment_method': method,
      'supplier_name': name,
      'purchase_id': bill,
      'created_at': '${today}T10:00:00Z',
    };

final seen = <http.Request>[];

Future<DayBookLedger> day({
  List<Map<String, dynamic>> purchases = const [],
  List<Map<String, dynamic>> supplierPayments = const [],
  bool supplierReadFails = false,
}) async {
  seen.clear();
  final client = SupabaseClient('http://standin.localhost', 'standin-key',
      httpClient: MockClient((req) async {
    seen.add(req);
    final table = req.url.pathSegments.last;
    if (table == 'supplier_payments' && supplierReadFails) {
      return http.Response('{"message":"down"}', 400, request: req);
    }
    final body = table == 'purchases'
        ? purchases
        : table == 'supplier_payments'
            ? supplierPayments
            : table == 'account_transactions'
            // As post_purchase_to_ledger posts them: nothing for one on credit.
            ? [
                for (final p in purchases)
                  if (p['payment_type'] != 'CREDIT')
                    {'id': 'A-${p['id']}', 'ref_type': 'PURCHASE', 'ref_id': p['id'], 'direction': 'OUT', 'amount': p['total_amount'], 'mode': p['payment_type']},
              ]
            : table == 'day_book'
                ? [{'id': 'DB', 'tenant_id': 't1', 'date': today, 'opening_balance': 1000}]
                : <Map<String, dynamic>>[];
    return http.Response(jsonEncode(body), 200,
        request: req, headers: {'content-type': 'application/json'});
  }));
  addTearDown(client.dispose);
  return DaybookRepository(client).buildLedger(
    tenantId: 't1',
    date: today,
    dayBookList: [
      DayBookRecord.fromMap(
          {'id': 'DB', 'tenant_id': 't1', 'date': today, 'opening_balance': 1000}),
    ],
  );
}

void main() {
  test('a purchase on credit is not cash out, and is still listed', () async {
    final l = await day(purchases: [purchase('P1', 300, 'CREDIT')]);
    expect([l.cashOut, l.closingBal, l.totalPurchPaid], [0, 1000, 0]);
    expect(l.entries.single.amount, 300);
    expect(l.entries.single.runningBalance, 1000);
  });

  test('cash and bank purchases as before; no type reads as cash', () async {
    final l = await day(purchases: [
      purchase('P1', 100, 'CASH'),
      purchase('P2', 40, null),
      purchase('P3', 70, 'UPI'),
    ]);
    expect([l.cashPurchPaid, l.bankPurchPaid, l.cashOut, l.closingBal],
        [140, 70, 140, 860]);
  });

  test('money paid to a supplier in cash leaves the drawer; bank does not', () async {
    final l = await day(supplierPayments: [
      paid('S1', 250, 'CASH', name: 'Asha Traders', bill: 'P9'),
      paid('S2', 50, null),
      paid('S3', 400, 'BANK'),
    ]);
    expect([l.cashOut, l.closingBal, l.totalPurchPaid], [300, 700, 700]);
    expect(l.entries.map((e) => e.title),
        containsAll(['Supplier — Asha Traders', 'Supplier Payment']));
    expect(l.entries.firstWhere((e) => e.id == 'S1').note, 'Order settlement');
    expect(l.entries.firstWhere((e) => e.id == 'S2').note, 'On-account');
    expect(l.entries.last.runningBalance, l.closingBal);
    final read = seen.where((r) => r.url.path.endsWith('/supplier_payments')).single;
    expect(read.method, 'GET');
    expect(
        [for (final k in ['tenant_id', 'date', 'deleted_at']) read.url.queryParameters[k]],
        ['eq.t1', 'eq.$today', 'is.null']);
  });

  test('supplier payments that cannot be read are not taken as none', () async {
    await expectLater(day(supplierReadFails: true), throwsA(anything));
  });
}
