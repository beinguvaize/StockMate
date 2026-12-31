// The rule behind "Sales today", at fixed instants. Nothing here may depend on
// the time zone the phone (or this computer) is set to.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/features/dashboard/presentation/dashboard_logic.dart' as dash;
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/sales_view.dart';

Sale s(String id, double total,
        {String? date = '2026-12-24', String pay = 'PAID', String? status, String? voidedAt, String? sync, double? paid, DateTime? at}) =>
    Sale(id: id, date: date, totalAmount: total, paidAmount: paid ?? total, paymentStatus: pay,
        status: status, voidedAt: voidedAt, syncState: sync, createdAt: at);

void main() {
  // 02:00 on 24 Dec in India; still 23 Dec in UTC, Dubai and New York.
  final at2am = DateTime.utc(2026, 12, 23, 20, 30);
  final now = shopNow(at2am);

  test('a bill at 02:00 in India is today\'s, whatever the phone\'s zone', () {
    expect(now, DateTime(2026, 12, 24, 2));
    expect(ymd(periodRange(SalesPeriod.today, now).from!), '2026-12-24');
    expect(dash.periodRange(now, dash.DashPeriod.today), (from: '2026-12-24', to: '2026-12-24'));
    final f = salesFigures([s('a', 50, at: at2am), s('b', 900, date: '2026-12-23')], now);
    expect((f.today, f.bills), (50, 1));
    expect(saleDay(s('c', 1, date: null, at: at2am)), DateTime(2026, 12, 24));
    expect(shopNow(DateTime.utc(2026, 12, 24, 18, 29, 59)).day, 24);
    expect(shopNow(DateTime.utc(2026, 12, 24, 18, 30)).day, 25);
  });

  final bills = [
    s('ok', 100),
    s('due', 60, pay: 'PARTIAL', paid: 20),
    s('v1', 1000, voidedAt: '2026-12-24T05:00:00Z'),
    s('v2', 1000, status: 'VOIDED'),
    s('v3', 1000, pay: 'VOIDED'),
    s('c', 1000, pay: 'CANCELLED'),
    s('r', 1000, pay: 'REFUNDED'),
    s('f', 1000, pay: 'FAILED'),
    s('waiting', 40, sync: 'pending'),
    s('refused', 1000, sync: 'refused'),
  ];

  test('no server total: voided, cancelled, refunded, failed and refused bills do not count', () {
    expect(salesTotals(bills, null), (total: 200.0, bills: 3, due: 40.0, creditBills: 1));
    expect(groupByDay(bills, now).single.total, 200);
    expect(groupByDay(bills, now).single.sales, hasLength(10));
    expect(salesFigures(bills, now).today, 200);
  });

  test('with the server total: only the waiting bills are added', () {
    expect(salesTotals(bills, {'total': 160, 'bills': 2, 'due': 40, 'credit_bills': 1}),
        (total: 200.0, bills: 3, due: 40.0, creditBills: 1));
  });
}
