// The phone home screen's reads: same figures as 1.7.40 for the same rows,
// fewer requests, never the same request twice in one refresh, and never more
// than four telemetry reads in flight at once.


import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/dashboard/presentation/dashboard_logic.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';

import 'support/fake_postgrest.dart';
import 'support/legacy_telemetry.dart';

const t1 = 'T1';

/// Sunday 29 Nov 2026, 15:30 IST, as shopNow() hands it over (IST wall-clock
/// fields), so the test means the same thing on a machine in any zone.
final now = DateTime.utc(2026, 11, 29, 15, 30);

/// A row stamped at [h]:[m] IST on [day], as the server's UTC timestamp.
String _ts(int day, int h, [int m = 0]) => DateTime.utc(2026, 11, day, h, m)
    .subtract(const Duration(hours: 5, minutes: 30))
    .toIso8601String();

Map<String, dynamic> _sale(String id, String date, Object amount,
        {String? at,
        String? sold,
        String tenant = t1,
        String? status,
        String? pay,
        String? voided,
        String? deleted}) =>
    {
      'id': id,
      'tenant_id': tenant,
      'date': date,
      'totalAmount': amount,
      'created_at': at,
      'sold_at': sold,
      'status': status,
      'paymentStatus': pay,
      'voided_at': voided,
      'deleted_at': deleted,
    };

/// One fixed shop: good bills, dead bills, other shops' rows, deleted rows,
/// string amounts, a bill outside trading hours, a credit balance.
Map<String, List<Map<String, dynamic>>> shopData() => {
      'sales': [
        // today
        _sale('s1', '2026-11-29', 1200.5, at: _ts(29, 9, 15)),
        _sale('s2', '2026-11-29', '830.25', at: _ts(29, 12, 5), sold: _ts(29, 12, 1)),
        _sale('s3', '2026-11-29', 499, at: _ts(29, 7, 40)), // before 9: first bar
        _sale('s4', '2026-11-29', 2210, at: _ts(29, 22, 10)), // after 21: last bar
        _sale('s5', '2026-11-29', 999, at: _ts(29, 13), status: 'VOIDED'),
        _sale('s6', '2026-11-29', 777, at: _ts(29, 13), pay: 'FAILED'),
        _sale('s7', '2026-11-29', 555, at: _ts(29, 13), voided: _ts(29, 14)),
        _sale('s8', '2026-11-29', 333, at: _ts(29, 13), deleted: _ts(29, 14)),
        _sale('s9', '2026-11-29', 4444, at: _ts(29, 13), tenant: 'T2'),
        _sale('s10', '2026-11-29', 100, at: null),
        // yesterday: before and after 15:30
        _sale('y1', '2026-11-28', 640, at: _ts(28, 10)),
        _sale('y2', '2026-11-28', 360.4, at: _ts(28, 15, 30)),
        _sale('y3', '2026-11-28', 9000, at: _ts(28, 18)),
        _sale('y4', '2026-11-28', 50, at: _ts(28, 11), status: 'CANCELLED'),
        // the rest of the week, and one day too old
        _sale('w1', '2026-11-23', 1500, at: _ts(23, 11)),
        _sale('w2', '2026-11-25', '275.75', at: _ts(25, 16)),
        _sale('w3', '2026-11-22', 8000, at: _ts(22, 11)),
      ],
      'expenses': [
        {'id': 'e1', 'tenant_id': t1, 'date': '2026-11-29', 'amount': 150, 'deleted_at': null},
        {'id': 'e2', 'tenant_id': t1, 'date': '2026-11-29', 'amount': '89.5', 'deleted_at': null},
        {'id': 'e3', 'tenant_id': t1, 'date': '2026-11-28', 'amount': 700, 'deleted_at': null},
        {'id': 'e4', 'tenant_id': t1, 'date': '2026-11-29', 'amount': 1000, 'deleted_at': _ts(29, 10)},
      ],
      'purchases': [
        {'id': 'p1', 'tenant_id': t1, 'date': '2026-11-29', 'total_amount': 5400, 'deleted_at': null},
        {'id': 'p2', 'tenant_id': 'T2', 'date': '2026-11-29', 'total_amount': 99, 'deleted_at': null},
      ],
      'day_book': [
        {'id': 'd1', 'tenant_id': t1, 'date': '2026-11-29', 'closing_balance': '12650.75'},
        {'id': 'd0', 'tenant_id': t1, 'date': '2026-11-28', 'closing_balance': 9000},
      ],
      'clients': [
        {'id': 'c1', 'tenant_id': t1, 'name': 'Asha', 'outstanding_balance': 2500.5, 'deleted_at': null},
        {'id': 'c2', 'tenant_id': t1, 'name': 'Bala', 'outstanding_balance': 1200, 'deleted_at': null},
        {'id': 'c3', 'tenant_id': t1, 'name': 'Chitra', 'outstanding_balance': -300, 'deleted_at': null},
        {'id': 'c4', 'tenant_id': t1, 'name': 'Dev', 'outstanding_balance': null, 'deleted_at': null},
        {'id': 'c5', 'tenant_id': t1, 'name': 'Old', 'outstanding_balance': 999, 'deleted_at': _ts(1, 10)},
        {'id': 'c6', 'tenant_id': 'T2', 'name': 'Other', 'outstanding_balance': 5000, 'deleted_at': null},
      ],
      'employees': [
        {'id': 'm1', 'tenant_id': t1, 'daily_rate': 600, 'days_worked': 20, 'amount_paid': 10000, 'deleted_at': null},
      ],
      'products': [
        {'id': 'pr1', 'tenant_id': t1, 'stock': 3, 'lowStockThreshold': 5, 'deleted_at': null},
        {'id': 'pr2', 'tenant_id': t1, 'stock': 50, 'lowStockThreshold': 5, 'deleted_at': null},
      ],
      'routes': [
        {'id': 'r1', 'tenant_id': t1, 'status': 'ACTIVE'},
      ],
    };

/// The clients list the dashboard already loads (clientsProvider's rows).
List<Client> clientsOf(Map<String, List<Map<String, dynamic>>> d) => [
      for (final r in d['clients']!)
        if (r['tenant_id'] == t1 && r['deleted_at'] == null) Client.fromJson(r)
    ];

void expectSameFigures(DashboardMetrics m, Map<String, Object> old,
    List<Client> clients) {
  expect(m.todaySales, old['todaySales']);
  expect(m.todayBillCount, old['todayBillCount']);
  expect(m.hourlySales, old['hourlySales']);
  expect(m.yesterdayToDate, old['yesterdayToDate']);
  expect(m.todayExpenses, old['todayExpenses']);
  expect(m.expenseCount, old['expenseCount']);
  expect(m.todayPurchases, old['todayPurchases']);
  expect(m.purchaseCount, old['purchaseCount']);
  expect(m.currentCashBalance, old['currentCashBalance']);
  expect(m.hasDayBook, old['hasDayBook']);
  final oldWeek = old['weeklySales'] as List<LegacyDay>;
  expect([for (final d in m.weeklySales) (date: d.date, amount: d.amount)], oldWeek);
  expect(m.salesDeltaPct, isNotNull);
  // "Money owed" / Collect: now summed from the clients list.
  expect(outstandingTotal(clients.map((c) => c.outstandingBalance)),
      old['outstandingCollections']);
}

void main() {
  group('every home figure is identical to 1.7.40 for the same rows', () {
    test('fixed shop', () async {
      final data = shopData();
      final oldFake = FakePostgrest(data);
      final newFake = FakePostgrest(data);
      final old = await legacyOnlineMetrics(oldFake.client, t1, now);
      final m = await fetchOnlineMetrics(newFake.client, t1, now);
      expectSameFigures(m, old, clientsOf(data));

      // And the numbers themselves, so both cannot be wrong together.
      expect(m.todaySales, closeTo(1200.5 + 830.25 + 499 + 2210 + 100, 1e-9));
      expect(m.todayBillCount, 5);
      expect(m.hourlySales.first, closeTo(1200.5 + 499, 1e-9));
      expect(m.hourlySales[3], closeTo(830.25, 1e-9)); // 12:01 sold_at wins
      expect(m.hourlySales.last, 2210);
      expect(m.yesterdayToDate, closeTo(640 + 360.4, 1e-9));
      expect(m.todayExpenses, 239.5);
      expect(m.expenseCount, 2);
      expect(m.todayPurchases, 5400);
      expect(m.purchaseCount, 1);
      expect(m.currentCashBalance, 12650.75);
      expect(m.hasDayBook, isTrue);
      expect(m.weeklySales.map((d) => d.amount).toList(),
          [1500, 0, 275.75, 0, 0, closeTo(10000.4, 1e-9), closeTo(4839.75, 1e-9)]);
      expect(outstandingTotal(clientsOf(data).map((c) => c.outstandingBalance)),
          3400.5);
    });

    test('empty shop', () async {
      final data = {for (final k in shopData().keys) k: <Map<String, dynamic>>[]};
      final old = await legacyOnlineMetrics(FakePostgrest(data).client, t1, now);
      final m = await fetchOnlineMetrics(FakePostgrest(data).client, t1, now);
      expect(m.todaySales, old['todaySales']);
      expect(m.hasDayBook, isFalse);
      expect(m.salesDeltaPct, isNull);
      expect([for (final d in m.weeklySales) (date: d.date, amount: d.amount)],
          old['weeklySales']);
      expect(m.hourlySales, old['hourlySales']);
    });

    for (final table in ['expenses', 'purchases', 'day_book', 'sales']) {
      test('$table read fails: only its own figures drop to zero, as before', () async {
        final data = shopData();
        final oldFake = FakePostgrest(data)..failing.add(table);
        final newFake = FakePostgrest(data)..failing.add(table);
        final old = await legacyOnlineMetrics(oldFake.client, t1, now);
        final m = await fetchOnlineMetrics(newFake.client, t1, now);
        expect(m.todaySales, old['todaySales']);
        expect(m.todayBillCount, old['todayBillCount']);
        expect(m.hourlySales, old['hourlySales']);
        expect(m.yesterdayToDate, old['yesterdayToDate']);
        expect(m.todayExpenses, old['todayExpenses']);
        expect(m.expenseCount, old['expenseCount']);
        expect(m.todayPurchases, old['todayPurchases']);
        expect(m.purchaseCount, old['purchaseCount']);
        expect(m.currentCashBalance, old['currentCashBalance']);
        expect(m.hasDayBook, old['hasDayBook']);
        expect([for (final d in m.weeklySales) (date: d.date, amount: d.amount)],
            old['weeklySales']);
        // The other figures are still there.
        if (table != 'expenses') expect(m.todayExpenses, 239.5);
        if (table != 'purchases') expect(m.todayPurchases, 5400);
        if (table != 'sales') expect(m.todayBillCount, 5);
      });
    }
  });

  group('requests', () {
    test('telemetry: 10 one after another before, 6 now, none twice', () async {
      final data = shopData();
      final oldFake = FakePostgrest(data);
      final newFake = FakePostgrest(data);
      await legacyOnlineMetrics(oldFake.client, t1, now);
      await fetchOnlineMetrics(newFake.client, t1, now);
      expect(oldFake.requests.length, 10);
      expect(newFake.requests.length, 6);
      expect(newFake.duplicates, isEmpty);
      // The clients list is no longer read here (clientsProvider has it), and
      // the three reads no screen shows are gone.
      for (final gone in ['clients', 'employees', 'products', 'routes']) {
        expect(newFake.requests.where((r) => r.startsWith('GET $gone?')), isEmpty,
            reason: gone);
      }
    });

    test('at most 4 in flight, and they do overlap', () async {
      final fake = FakePostgrest(shopData(), latency: const Duration(milliseconds: 20));
      final sw = Stopwatch()..start();
      await fetchOnlineMetrics(fake.client, t1, now);
      sw.stop();
      expect(fake.maxInFlight, 4);
      final legacy = FakePostgrest(shopData(), latency: const Duration(milliseconds: 20));
      await legacyOnlineMetrics(legacy.client, t1, now);
      expect(legacy.maxInFlight, 1, reason: '1.7.40 ran them one after another');
    });

    test('runBounded runs every task, never more than the bound at once', () async {
      var running = 0, peak = 0, done = 0;
      await runBounded([
        for (var i = 0; i < 9; i++)
          () async {
            running++;
            if (running > peak) peak = running;
            await Future<void>.delayed(Duration(milliseconds: 5 + i % 3));
            running--;
            done++;
          }
      ], 4);
      expect(done, 9);
      expect(peak, 4);
    });
  });
}
