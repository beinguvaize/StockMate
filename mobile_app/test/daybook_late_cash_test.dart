// Cash that reached the books after its day was closed (20270316). The cases are
// the web's too (shared/fixtures/day_book_late_cash.json). Made-up figures.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/data/late_cash.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/asked_for.dart';

final fixture =
    jsonDecode(File('../shared/fixtures/day_book_late_cash.json').readAsStringSync()) as Map<String, dynamic>;
List<Map<String, dynamic>> cases(String list) => (fixture[list] as List).cast<Map<String, dynamic>>();

Future<DayBookLedger> day(Map<String, dynamic> kase) async {
  final rows = kase['rows'] as Map<String, dynamic>;
  final client = SupabaseClient('http://standin.localhost', 'standin-key',
      httpClient: MockClient((r) async {
    http.Response json(Object? body, [int status = 200]) => http.Response(jsonEncode(body), status,
        request: r, headers: {'content-type': 'application/json; charset=utf-8'});
    final table = r.url.pathSegments.last;
    if (table == 'day_book_stamp') return json('S');
    if (table == 'day_book_late_cash') {
      return kase['late'] == 'no function'
          ? json({'code': 'PGRST202', 'message': 'Could not find the function'}, 404)
          : json(kase['late']);
    }
    return json(askedFor(r, ((rows[table] ?? const []) as List).cast<Map<String, dynamic>>()));
  }));
  addTearDown(client.dispose);
  final repo = DaybookRepository(client);
  return repo.buildLedger(
      tenantId: 'T1', date: kase['date'] as String, dayBookList: await repo.fetchDayBookList('T1'));
}

void main() {
  group('the figures:', () {
    for (final kase in cases('days')) {
      test(kase['name'], () async {
        final l = await day(kase);
        expect({
          'lateCash': l.lateCash, 'opening': l.openingBal, 'closing': l.closingBal,
          'running': [for (final e in l.entries) e.runningBalance],
        }, kase['expect']);
        expect(l.fromCache, false);
        expect(l.lastClosed?.date, l.lateCash == 0 ? null : '2026-12-01');
      });
    }
  });

  group('a closed day: the difference it shows (shared with the web)', () {
    final closed = jsonDecode(File('../shared/fixtures/day_book_closed.json').readAsStringSync()) as Map<String, dynamic>;
    for (final c in (closed['cases'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'] as String, () {
        final v = DayBookRecord.fromMap({'id': 'D', 'date': '2026-12-10', 'is_closed': true, ...c['row'] as Map<String, dynamic>})
            .closedVerdict((c['book'] as num?)?.toDouble());
        expect([v.difference, v.saved, v.closing, v.closingWas], [c['difference'], c['saved'], c['closing'], c['closingWas']]);
      });
    }

    test("this phone's copy of a row has no total to tell by: what was saved", () {
      final v = DayBookRecord.fromMap({'id': 'D', 'date': '2026-12-10', 'is_closed': true,
        'closing_balance': 1000, 'physical_cash': 1200, 'variance': 200}).closedVerdict(1200);
      expect([v.difference, v.saved], [200, true]);
    });
  });

  group('the words:', () {
    for (final kase in cases('words')) {
      test(kase['name'], () {
        final [variance, counted] = (kase['last'] as List).cast<num?>();
        final opening = kase['opening'] as num?;
        final l = computeDayBookLedger(
          date: 'D2', openingBal: opening?.toDouble() ?? 0, isLocked: kase['locked'] as bool, rec: null, hasOpening: opening != null,
          lateCash: (kase['late'] as num).toDouble(),
          lastClosed: DayBookRecord(
              id: 'D', tenantId: 'T1', date: 'D1', openingBalance: 0, closingBalance: 1000, totalSales: 0,
              totalExpenses: 0, physicalCash: counted?.toDouble(), variance: variance?.toDouble(),
              lateCash: (kase['lastLate'] as num?)?.toDouble(), isClosed: true),
          sales: const [], expenses: const [], collections: const [], purchases: const [],
          saleLedger: const [], purchaseLedger: const [], refunds: const [],
        );
        String money(double v) => '₹${v.toStringAsFixed(0)}';
        expect(lateWords(l, money: money, day: (d) => d), kase['line']);
        expect(lateCountWords((kase['diff'] as num).toDouble(), l, money: money, day: (d) => d), kase['count']);
      });
    }
  });
}
