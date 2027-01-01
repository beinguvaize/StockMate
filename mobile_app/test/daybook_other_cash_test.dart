// Cash that moved the drawer outside the Day Book's other lists: transfers, loan
// payments, entries by hand, staff advances. The cases are the web's too
// (shared/fixtures/day_book_other_cash.json). Made-up figures.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/asked_for.dart';

final fixture =
    jsonDecode(File('../shared/fixtures/day_book_other_cash.json').readAsStringSync()) as Map<String, dynamic>;

Future<DayBookLedger> day(Map<String, dynamic> kase, {String? down}) async {
  final rows = kase['rows'] as Map<String, dynamic>;
  final client = SupabaseClient('http://standin.localhost', 'standin-key',
      httpClient: MockClient((r) async {
    http.Response json(Object? body, [int status = 200]) => http.Response(jsonEncode(body), status,
        request: r, headers: {'content-type': 'application/json; charset=utf-8'});
    final table = r.url.pathSegments.last;
    if (table == 'day_book_stamp') return json('S');
    if (table == down) return json({'message': 'down', 'code': 'XX000'}, 400);
    return json(askedFor(r, ((rows[table] ?? const []) as List).cast<Map<String, dynamic>>()));
  }));
  addTearDown(client.dispose);
  final repo = DaybookRepository(client);
  return repo.buildLedger(
      tenantId: 'T1', date: kase['date'] as String, dayBookList: await repo.fetchDayBookList('T1'));
}

void main() {
  final days = (fixture['days'] as List).cast<Map<String, dynamic>>();
  final carry = (fixture['carry'] as List).cast<Map<String, dynamic>>();

  group('other cash of the day', () {
    for (final kase in days) {
      test(kase['name'], () async {
        final l = await day(kase);
        final want = kase['expect'] as Map<String, dynamic>;
        expect({
          'closing': l.closingBal, 'otherIn': l.otherCashIn, 'otherOut': l.otherCashOut,
          'lines': want['lines'] == null
              ? null
              : [for (final e in l.entries) [e.title, e.note, e.amount, e.runningBalance]],
        }, want);
        expect(l.entries.lastOrNull?.runningBalance ?? l.openingBal, l.closingBal);
        double sum(List<DayBookEntry> x) => x.fold(0, (t, e) => t + e.amount);
        expect([sum(l.otherIn), sum(l.otherOut)], [l.otherCashIn, l.otherCashOut]);
        expect(l.fromCache, false);
      });
    }

    test('the accounts cannot be read: the day is not complete, so it cannot be closed', () async {
      final l = await day(days.first, down: 'accounts');
      expect([l.fromCache, l.otherCashOut], [true, 0]);
    });
  });

  group('carried into a day nobody opened', () {
    for (final kase in carry) {
      test(kase['name'], () async {
        final c = (await day(kase)).carried!;
        expect({'opening': c.opening, 'from': c.from, 'counted': c.counted, 'moved': c.moved}, kase['expect']);
      });
    }
    test('the accounts cannot be read: nothing is offered', () async {
      expect((await day(carry.first, down: 'accounts')).carried, null);
    });
  });
}
