// The opening offered for a day nobody opened, and the cash paid for purchases,
// from the rows a server holds. The cases are the web's too
// (shared/fixtures/day_book_carry.json). Made-up figures.
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase, SyncMutationsCompanion;
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/asked_for.dart';

typedef Rows = Map<String, List<Map<String, dynamic>>>;

final fixture = jsonDecode(File('../shared/fixtures/day_book_carry.json').readAsStringSync()) as Map<String, dynamic>;

Rows rowsOf(Map<String, dynamic> kase) => {
      for (final MapEntry(:key, :value) in (kase['rows'] as Map<String, dynamic>).entries)
        key: (value as List).cast<Map<String, dynamic>>(),
    };

/// Tables whose read of the days between fails, and how.
String? down;
String downCode = 'XX000';
int reads = 0;

Future<DayBookLedger> day(String date, Rows rows, {AppDatabase? db, Future<void> Function()? send}) async {
  reads = 0;
  final client = SupabaseClient('http://standin.localhost', 'standin-key',
      httpClient: MockClient((r) async {
    http.Response json(Object? body, [int status = 200]) => http.Response(jsonEncode(body), status,
        request: r, headers: {'content-type': 'application/json'});
    final table = r.url.pathSegments.last;
    if (table == 'day_book_stamp') return json('S');
    reads++;
    final between = r.url.queryParametersAll['date']?.length == 2;
    if (table == down && between) return json({'message': 'down', 'code': downCode}, 400);
    return json(askedFor(r, rows[table] ?? const []));
  }));
  addTearDown(client.dispose);
  final repo = DaybookRepository(client, db);
  return repo.buildLedger(tenantId: 'T1', date: date, dayBookList: await repo.fetchDayBookList('T1'), send: send);
}

void main() {
  setUp(() {
    down = null;
    downCode = 'XX000';
  });

  group('the opening offered', () {
    for (final kase in (fixture['carry'] as List).cast<Map<String, dynamic>>()) {
      test(kase['name'], () async {
        final c = (await day(kase['date'] as String, rowsOf(kase))).carried;
        expect(c == null ? null : {'opening': c.opening, 'from': c.from, 'counted': c.counted, 'moved': c.moved},
            kase['expect']);
      });
    }

    final first = (fixture['carry'] as List).first as Map<String, dynamic>;
    final date = first['date'] as String;

    test('more than 1,000 rows since the last close are all in it', () async {
      final rows = rowsOf(first);
      rows['account_transactions'] = [
        for (var i = 0; i < 2300; i++)
          {'id': 'A${'$i'.padLeft(5, '0')}', 'date': '2026-12-02', 'ref_type': 'SALE', 'ref_id': 'S$i', 'amount': 1, 'mode': 'CASH', 'direction': 'IN'},
      ];
      expect((await day(date, rows)).carried!.opening, 3300);
    });

    for (final table in ['account_transactions', 'expenses', 'client_payments', 'supplier_payments', 'client_refunds']) {
      test('$table since the last close cannot be read: nothing is offered', () async {
        down = table;
        final l = await day(date, rowsOf(first));
        expect([l.carried, l.dayUnknown, l.fromCache], [null, false, false]);
      });
    }

    test('a server with no refunds table has no refunds', () async {
      down = 'client_refunds';
      downCode = 'PGRST205';
      expect((await day(date, rowsOf(first))).carried!.opening, 1500);
    });

    test('a day that is open already is offered none, and asks for none', () async {
      final rows = rowsOf(first);
      rows['day_book']!.add({'id': 'DB3', 'date': date, 'location_id': allStoresLocationId, 'opening_balance': 5, 'is_closed': false});
      final l = await day(date, rows);
      expect([l.carried, l.openingBal], [null, 5]);
      final open = reads;
      rows['day_book']!.removeLast();
      await day(date, rows);
      expect(reads, open + 7);
    });

    group('with this phone\'s own entries of the day between', () {
      late AppDatabase db;
      setUp(() => db = AppDatabase.connect(NativeDatabase.memory()));
      tearDown(() => db.close());
      Future<void> queue(String rpc, Map<String, dynamic> p, {String status = 'PENDING'}) =>
          db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
              targetTable: rpc, rpcName: Value(rpc), action: 'insert',
              payload: jsonEncode({'p_tenant_id': 'T1', 'p_date': '2026-12-02', ...p}), status: Value(status)));
      Map<String, dynamic> bill(String id, num taken, {String method = 'CASH', String? client}) => {
            'p_id': id, 'p_total_amount': 200, 'p_paid_amount': taken, 'p_payment_method': method, 'p_shop_id': client,
          };

      test('waiting ones are in it, refused ones are not', () async {
        await queue('process_sale', bill('SAL-W', 150));
        await queue('process_sale', bill('SAL-C', 30, method: 'CREDIT', client: 'C1'));
        await queue('process_sale', bill('SAL-R', 70), status: 'FAILED');
        await queue('settle_client_payment', {'p_id': 'CP-W', 'p_amount': 20, 'p_method': 'CASH'});
        expect((await day(date, rowsOf(first), db: db)).carried!.opening, 1700);
      });

      final waits = <(String, Map<String, dynamic>, String)>[
        ('process_purchase', {'p_id': 'PUR-1', 'p_total_amount': 100, 'p_payment_type': 'CASH'}, '1 purchase'),
        ('expenses', {'id': 'EXP-1', 'amount': 100, 'date': '2026-12-02'}, '1 expense'),
        ('settle_purchase_payment', {'p_id': 'SP-1', 'p_amount': 100}, '1 supplier payment'),
        ('void_sale', {'p_id': 'SAL-1', 'p_date': null}, '1 voided bill'),
      ];
      for (final (kind, payload, words) in waits) {
        test('$kind waiting: sent first, and in it', () async {
          await queue(kind, payload);
          final rows = rowsOf(first);
          var sent = 0;
          final l = await day(date, rows, db: db, send: () async {
            sent++;
            await db.delete(db.syncMutations).go();
            (rows['expenses'] ??= []).add({'id': 'X', 'date': '2026-12-02', 'amount': 100, 'payment_method': 'CASH'});
          });
          expect([sent, l.carried!.opening, l.carriedWaits], [1, 1400, null]);
        });
        test('$kind waiting and not sent: nothing is offered, and it says what', () async {
          await queue(kind, payload);
          final l = await day(date, rowsOf(first), db: db, send: () async {});
          expect([l.carried, l.carriedWaits], [null, words]);
        });
      }

      test('waiting on the closed day, on the day itself, or a bill: nothing is sent for it', () async {
        await queue('process_purchase', {'p_id': 'P1', 'p_total_amount': 100, 'p_payment_type': 'CASH', 'p_date': '2026-12-01'});
        await queue('expenses', {'id': 'E1', 'amount': 100, 'p_date': null, 'date': date});
        await queue('process_sale', bill('SAL-W', 150));
        final l = await day(date, rowsOf(first), db: db, send: () async => fail('sent'));
        expect([l.carried!.opening, l.carriedWaits], [1650, null]);
      });

      test('one the server has already is counted once', () async {
        await queue('process_sale', bill('SAL-W', 150));
        await queue('settle_client_payment', {'p_id': 'CP-W', 'p_amount': 20, 'p_method': 'CASH'});
        final rows = rowsOf(first);
        rows['account_transactions']!.add({'id': 'A9', 'date': '2026-12-02', 'ref_type': 'SALE', 'ref_id': 'SAL-W', 'amount': 150, 'mode': 'CASH', 'direction': 'IN'});
        (rows['client_payments'] ??= []).add({'id': 'CP-W', 'date': '2026-12-02', 'amount': 20, 'payment_method': 'CASH'});
        expect((await day(date, rows, db: db)).carried!.opening, 1670);
      });
    });
  });

  group('cash paid for purchases', () {
    for (final kase in (fixture['days'] as List).cast<Map<String, dynamic>>()) {
      test(kase['name'], () async {
        final l = await day(kase['date'] as String, rowsOf(kase));
        expect({
          'closing': l.closingBal, 'cashPurchases': l.cashPurchPaid, 'bankPurchases': l.bankPurchPaid,
          'lines': [for (final e in l.entries) [e.amount, e.runningBalance]],
        }, kase['expect']);
      });
    }

    Map<String, dynamic> named(String name) =>
        (fixture['days'] as List).cast<Map<String, dynamic>>().firstWhere((d) => d['name'] == name);
    Future<List<Object?>> words(String name) async {
      final l = await day('2026-12-05', rowsOf(named(name)));
      return [for (final e in l.entries) ...[e.title, e.methodLabel, e.note]];
    }

    test('the lines say what they are', () async {
      expect(await words('a credit purchase of 100, 40 paid now'),
          ['Purchase Payment', 'CREDIT', null, 'Paid on credit purchase', 'CASH', null]);
      expect(await words('a cash purchase of 100, 40 paid'), ['Purchase Payment', 'CASH', 'Paid ₹40 of ₹100']);
      expect(await words('a cash purchase with no cash-book row: shown, moves nothing'),
          ['Purchase Payment', 'CASH', 'not in the cash book']);
    });
  });
}
