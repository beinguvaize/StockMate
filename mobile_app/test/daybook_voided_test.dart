import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// A voided bill in the Day Book: marked "Voided", and no due on it. Made-up
// figures. void_sale keeps the bill and its cash-book row.
const today = '2026-12-17';

DayBookLedger day({
  List<Map<String, dynamic>> sales = const [],
  List<Map<String, dynamic>> ledger = const [],
  Set<String> voidedBillIds = const {},
}) =>
    computeDayBookLedger(
      date: today,
      openingBal: 0,
      isLocked: false,
      rec: null,
      hasOpening: true,
      purchaseLedger: const [],
      sales: sales,
      expenses: const [],
      collections: const [],
      purchases: const [],
      saleLedger: ledger,
      refunds: const [],
      voidedBillIds: voidedBillIds,
    );

Map<String, dynamic> bill(String id, double total,
        {String method = 'CASH', String status = 'VOIDED', double? paid}) =>
    {
      'id': id,
      'totalAmount': total,
      'paidAmount': paid ?? total,
      'paymentMethod': method,
      'paymentStatus': status,
      'created_at': '${today}T09:00:00Z',
    };

Map<String, dynamic> row(String id, String billId, double amt, String note,
        {String dir = 'IN'}) =>
    {
      'id': id,
      'ref_id': billId,
      'amount': amt,
      'direction': dir,
      'mode': 'CASH',
      'note': note,
      'created_at': '${today}T10:00:00Z',
    };

void main() {
  test('voided the same day: the line stays, marked, with no due', () {
    final l = day(sales: [bill('SAL-1', 500)], ledger: [row('T1', 'SAL-1', 500, 'POS sale')]);
    final e = l.entries.single;
    expect([e.title, e.voided, e.amount, e.note], ['Sale', true, 500, null]);
    expect([l.cashSales, l.creditSales, l.closingBal], [500, 0, 500]);
  });

  test('voided with no money in the cash book: no line', () {
    final l = day(sales: [bill('SAL-2', 500, method: 'CREDIT', paid: 0)]);
    expect(l.entries, isEmpty);
    expect(l.creditSales, 0);
  });

  test('part-paid voided bill: what was paid, no due', () {
    final l = day(
        sales: [bill('SAL-3', 500, paid: 200)],
        ledger: [row('T1', 'SAL-3', 200, 'POS sale')]);
    final e = l.entries.single;
    expect([e.voided, e.amount], [true, 200]);
    expect(e.note, 'Paid ${Money.inr(200)} of ${Money.inr(500)}');
    expect(e.note, isNot(contains('due')));
  });

  test('part-paid voided credit bill: both its lines are marked', () {
    final l = day(
        sales: [bill('SAL-4', 500, method: 'CREDIT', paid: 200)],
        ledger: [row('T1', 'SAL-4', 200, 'POS sale')]);
    expect(l.entries.map((e) => e.voided), [true, true]);
    expect(l.entries.first.note, 'Paid ${Money.inr(200)} of ${Money.inr(500)}');
    expect(l.creditSales, 0);
  });

  test('money today on a bill voided earlier: marked, totals as before', () {
    final rows = [
      row('T1', 'SAL-OLD', 300, 'Collection on sale'),
      row('T2', 'SAL-OLD', 100, 'Collection reversed', dir: 'OUT'),
      row('T3', 'SAL-LIVE', 50, 'Collection on sale'),
    ];
    final plain = day(ledger: rows);
    final l = day(ledger: rows, voidedBillIds: {'SAL-OLD'});
    final marks = {for (final e in l.entries) e.id: e.voided};
    expect(marks, {'T1': true, 'T2': true, 'T3': false});
    expect([l.cashIn, l.cashOut, l.closingBal],
        [plain.cashIn, plain.cashOut, plain.closingBal]);
  });

  test('a live bill is not marked and its note is unchanged', () {
    final l = day(
        sales: [bill('SAL-5', 500, status: 'PARTIAL', paid: 200)],
        ledger: [row('T1', 'SAL-5', 200, 'POS sale')]);
    expect([l.entries.single.voided, l.entries.single.note], [false, null]);
  });

  group('buildLedger asks which bills of other days are voided', () {
    Future<(DayBookLedger, List<http.Request>)> build({bool fail = false}) async {
      final seen = <http.Request>[];
      final client = SupabaseClient('http://standin.localhost', 'standin-key',
          httpClient: MockClient((req) async {
        seen.add(req);
        final table = req.url.pathSegments.last;
        final asksVoided = req.url.queryParameters.containsKey('or');
        if (asksVoided && fail) return http.Response('{"message":"x"}', 400, request: req);
        final body = table == 'account_transactions'
            ? [{...row('T1', 'SAL-OLD', 300, 'Collection on sale'), 'ref_type': 'SALE'}]
            : asksVoided
                ? [{'id': 'SAL-OLD'}]
                : <Map<String, dynamic>>[];
        return http.Response(jsonEncode(body), 200,
            request: req, headers: {'content-type': 'application/json'});
      }));
      addTearDown(client.dispose);
      final l = await DaybookRepository(client)
          .buildLedger(tenantId: 't1', date: today, dayBookList: const []);
      return (l, seen);
    }

    test('one read-only request, scoped to the shop and those bills', () async {
      final (l, seen) = await build();
      expect(l.entries.single.voided, true);
      expect(seen.every((r) => r.method == 'GET'), true);
      final q = seen
          .where((r) => r.url.queryParameters.containsKey('or'))
          .single
          .url
          .queryParameters;
      expect([q['select'], q['tenant_id'], q['id']], ['id', 'eq.t1', 'in.("SAL-OLD")']);
      expect(q['or'], '(voided_at.not.is.null,status.eq.VOIDED,paymentStatus.eq.VOIDED)');
    });

    test('a failed read leaves the day as it was, unmarked', () async {
      final (l, _) = await build(fail: true);
      expect(l.entries.single.voided, false);
      expect(l.cashIn, 300);
    });
  });

  testWidgets('the screen shows the Voided label on that line only', (tester) async {
    tester.view.physicalSize = const Size(1200, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final ledger = day(
        sales: [bill('SAL-1', 500), bill('SAL-6', 80, status: 'PAID')],
        ledger: [row('T1', 'SAL-1', 500, 'POS sale'), row('T2', 'SAL-6', 80, 'POS sale')]);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        dayBookListProvider.overrideWith((ref) async => const <DayBookRecord>[]),
        dayLedgerProvider.overrideWith((ref, date) async => ledger),
      ],
      child: const MaterialApp(home: DayBookScreen()),
    ));
    // The sync banner keeps a timer going, so settle by frames.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.widgetWithText(BlPill, 'Voided'), findsOneWidget);
  });
}
