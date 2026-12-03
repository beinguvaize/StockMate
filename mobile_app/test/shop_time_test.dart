import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/time/shop_time.dart';
import 'package:mobile_app/features/dashboard/presentation/dashboard_logic.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';

/// The shop runs on Indian time whatever zone the phone is set to. Every
/// instant here is fixed in UTC and the clock is injected, so these pass on a
/// machine in any zone. Each case is also checked with the same instant held
/// as a device-local DateTime, which is what a phone in UTC-4 (or IST) would
/// hand the code: the answer must not move.
void main() {
  // 20:00 UTC on 2 Dec = 01:30 IST on 3 Dec = 16:00 on 2 Dec in UTC-4.
  final lateEvening = DateTime.utc(2026, 12, 2, 20, 0);

  tearDown(() => shopClock = null);

  group('shop_time helper', () {
    test('toShopTime reads any instant in IST', () {
      final t = toShopTime(lateEvening);
      expect([t.year, t.month, t.day, t.hour, t.minute], [2026, 12, 3, 1, 30]);
      final viaLocal = toShopTime(lateEvening.toLocal());
      expect(viaLocal, t);
    });

    test('shopNow / shopToday / shopTodayDate follow the injected clock', () {
      shopClock = () => lateEvening;
      expect(shopToday(), '2026-12-03');
      expect(shopNow().hour, 1);
      expect(shopTodayDate(), DateTime(2026, 12, 3));
      // The same instant as a device-local value gives the same day.
      shopClock = () => lateEvening.toLocal();
      expect(shopToday(), '2026-12-03');
      expect(shopTodayDate(), DateTime.parse('2026-12-03'));
    });

    test('IST midnight boundary', () {
      expect(shopToday(DateTime.utc(2026, 12, 2, 18, 29)), '2026-12-02');
      expect(shopToday(DateTime.utc(2026, 12, 2, 18, 30)), '2026-12-03');
    });

    test('shopYmd pads', () {
      expect(shopYmd(DateTime.utc(987, 1, 5)), '0987-01-05');
    });
  });

  group('dashboard "today" in IST', () {
    test('periodRange uses the IST day, not the phone day', () {
      shopClock = () => lateEvening; // a UTC-4 phone would say 2 Dec
      final r = periodRange(shopNow(), DashPeriod.today);
      expect(r.from, '2026-12-03');
      expect(r.to, '2026-12-03');
      final w = periodRange(shopNow(), DashPeriod.week);
      expect(w.from, '2026-11-27');
      final m = periodRange(shopNow(), DashPeriod.month);
      expect(m.from, '2026-12-01');
    });

    test('best sellers count an IST-today timestamp, skip a phone-today one', () {
      shopClock = () => lateEvening;
      final line = [
        {'id': 'p', 'name': 'P', 'quantity': 1, 'rate': 100}
      ];
      final sales = [
        // 19:00 UTC 2 Dec = 00:30 IST 3 Dec: today for the shop.
        Sale(id: 'a', date: '2026-12-02T19:00:00.000Z', items: line),
        // 12:00 UTC 2 Dec = 17:30 IST 2 Dec: yesterday, though it is still
        // "today" on a phone in UTC-4.
        Sale(id: 'b', date: '2026-12-02T12:00:00.000Z', items: line),
        Sale(id: 'c', date: '2026-12-03', items: line),
      ];
      final r = bestSellersToday(sales, shopNow());
      expect(r.single.revenue, 200);
    });
  });

  group('hourly bucketing in IST', () {
    // Slot 0 = 9 am IST ... slot 11 = 8 pm IST.
    final rows = <(DateTime?, double)>[
      (DateTime.utc(2026, 12, 3, 3, 45), 10), // 9:15 am IST   -> slot 0
      (DateTime.utc(2026, 12, 3, 5, 45), 20), // 11:15 am IST  -> slot 2
      (DateTime.utc(2026, 12, 3, 9, 30), 40), // 3:00 pm IST   -> slot 6
      (DateTime.utc(2026, 12, 3, 14, 45), 80), // 8:15 pm IST  -> slot 11
      (null, 5), // no timestamp: left out
    ];

    List<double> expected() {
      final b = List<double>.filled(kTradingHours, 0);
      b[0] = 10;
      b[2] = 20;
      b[6] = 40;
      b[11] = 80;
      return b;
    }

    test('UTC instants land in their IST hour', () {
      expect(bucketByHour(rows), expected());
    });

    test('the same instants as device-local values land identically', () {
      final local = rows
          .map((r) => (r.$1?.toLocal(), r.$2))
          .toList();
      expect(bucketByHour(local), expected());
    });

    test('before 9 am and after 9 pm IST clamp to the end buckets', () {
      final b = bucketByHour([
        (DateTime.utc(2026, 12, 2, 22, 0), 1), // 3:30 am IST
        (DateTime.utc(2026, 12, 3, 16, 0), 2), // 9:30 pm IST
      ]);
      expect(b.first, 1);
      expect(b.last, 2);
    });
  });

  group('"vs yesterday, same time" in IST', () {
    test('cuts yesterday at the current IST clock time', () {
      // 06:30 UTC 3 Dec = 12:00 IST (02:30 on a UTC-4 phone).
      shopClock = () => DateTime.utc(2026, 12, 3, 6, 30);
      final yesterday = <(DateTime?, double)>[
        (DateTime.utc(2026, 12, 2, 6, 0), 100), // 11:30 IST: counts
        (DateTime.utc(2026, 12, 2, 6, 30), 50), // 12:00 IST: counts
        (DateTime.utc(2026, 12, 2, 7, 0), 25), // 12:30 IST: later, out
        (null, 999),
      ];
      expect(takingsUpToNow(yesterday, shopNow()), 150);
      final local = yesterday.map((r) => (r.$1?.toLocal(), r.$2));
      expect(takingsUpToNow(local, shopNow()), 150);
    });
  });
}
