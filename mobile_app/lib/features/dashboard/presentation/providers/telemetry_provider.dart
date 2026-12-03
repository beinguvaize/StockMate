import 'package:mobile_app/core/time/shop_time.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:drift/drift.dart' as drift;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:mobile_app/features/dashboard/presentation/dashboard_logic.dart'
    show isCountableSale;

class DayTotals {
  final DateTime date;
  final double amount;
  const DayTotals({required this.date, required this.amount});
}

class DashboardMetrics {
  final double todaySales;
  final double todayExpenses;
  final double todayPurchases;
  final double currentCashBalance;
  final List<DayTotals> weeklySales;

  /// Bills rung today, so the card can say "34 bills" and derive an average.
  /// A sum alone cannot tell a big day from one big bill.
  final int todayBillCount;

  /// Today's takings split into the twelve trading hours 09:00-20:59, in the
  /// device's own timezone -- a shop reads its day in its own clock.
  ///
  /// Twelve because that is the window the bills actually fall in: over the
  /// last 60 days 614 of 619 landed between 09:00 and 20:59, and the peak is
  /// at NOON, not the evening. Anything earlier folds into the first bucket
  /// and anything later into the last, so no bill is invisible.
  final List<double> hourlySales;

  /// Yesterday's takings UP TO THE SAME CLOCK TIME as now.
  ///
  /// Not yesterday's full day. Comparing a morning against a whole day always
  /// reports a collapse: on a live screen at 11:53 with no bills yet, the
  /// whole-day comparison read "-100%" in red, which is not what had
  /// happened. Like against like, or the number is worse than no number.
  final double yesterdayToDate;

  /// Today's day_book row exists. Without one `currentCashBalance` is a 0 that
  /// means "unknown", not "empty drawer", so the screen must not print it.
  final bool hasDayBook;

  /// Entries behind today's expense and purchase totals, for the tile sub-lines.
  final int expenseCount;
  final int purchaseCount;

  final bool fromCache; // true = sourced from local DB

  DashboardMetrics({
    this.todaySales = 0,
    this.todayExpenses = 0,
    this.todayPurchases = 0,
    this.currentCashBalance = 0,
    this.weeklySales = const [],
    this.todayBillCount = 0,
    this.hourlySales = const [],
    this.yesterdayToDate = 0,
    this.hasDayBook = false,
    this.expenseCount = 0,
    this.purchaseCount = 0,
    this.fromCache = false,
  });

  /// Yesterday against today, as a percentage. Null when there is nothing to
  /// compare against -- a day-one shop must not be shown a triumphant +100%,
  /// and dividing by a zero yesterday is not a 0% day.
  double? get salesDeltaPct {
    // Nothing has happened yet today, so there is no trend -- only an hour of
    // the morning. A red -100% on an empty 9am till is a false alarm.
    if (todayBillCount == 0) return null;
    if (yesterdayToDate <= 0) return null;
    return (todaySales - yesterdayToDate) / yesterdayToDate * 100;
  }

  double get averageBill =>
      todayBillCount == 0 ? 0 : todaySales / todayBillCount;
}

/// First and last hour of the bar chart, inclusive. Twelve slots, which is what
/// the card's twelve-column grid draws: a label can then sit exactly over the
/// hour it names instead of drifting between bars.
const int kFirstTradingHour = 9;
const int kTradingHours = 12;

/// Folds timestamps into those twelve buckets. Out-of-window bills are clamped
/// into the end buckets rather than dropped, so the bars always sum to the
/// figure printed above them.
/// Sums only what had been rung by this time of day. Rows with no timestamp
/// cannot be placed in the day, so they are left out of the comparison rather
/// than counted as if they happened this morning.
/// [now] is the shop's (IST) wall clock; each timestamp is read in IST too.
@visibleForTesting
double takingsUpToNow(Iterable<(DateTime?, double)> rows, DateTime now) {
  final cutoff = Duration(hours: now.hour, minutes: now.minute);
  var sum = 0.0;
  for (final (ts, amount) in rows) {
    if (ts == null) continue;
    final ist = toShopTime(ts);
    if (Duration(hours: ist.hour, minutes: ist.minute) <= cutoff) {
      sum += amount;
    }
  }
  return sum;
}

/// Buckets by the IST hour of each timestamp, whatever the phone's zone.
@visibleForTesting
List<double> bucketByHour(Iterable<(DateTime?, double)> rows) {
  final buckets = List<double>.filled(kTradingHours, 0);
  for (final (ts, amount) in rows) {
    if (ts == null) continue;
    final slot = (toShopTime(ts).hour - kFirstTradingHour)
        .clamp(0, kTradingHours - 1);
    buckets[slot] += amount;
  }
  return buckets;
}

/// Sales rows in a date window, with voided / cancelled / failed bills left
/// out -- the server's hero total already excludes them, and a chart that
/// counted them would disagree with the number printed above it.
///
/// Asks for status / voided_at / paymentStatus. If that select is refused the
/// plain columns are used instead, so an older schema degrades to the previous
/// behaviour rather than to an empty dashboard.
Future<List<Map<String, dynamic>>> _countableSales(
  SupabaseClient client,
  String cols,
  String tenantId,
  String from, {
  String? before,
  String? through,
}) async {
  Future<List<Map<String, dynamic>>> run(String select) async {
    var q = client
        .from('sales')
        .select(select)
        .isFilter('deleted_at', null)
        .eq('tenant_id', tenantId)
        .gte('date', from);
    if (before != null) q = q.lt('date', before);
    if (through != null) q = q.lte('date', through);
    return (await q as List).cast<Map<String, dynamic>>();
  }

  try {
    final rows = await run('$cols, status, voided_at, paymentStatus');
    return rows
        .where((r) => isCountableSale(
            voidedAt: r['voided_at'],
            status: r['status']?.toString(),
            paymentStatus: r['paymentStatus']?.toString()))
        .toList();
  } catch (_) {
    return run(cols);
  }
}

/// How many dashboard reads may be in flight at once. Each request carries
/// ~265 ms of fixed overhead, so one after another the six reads cost ~1.6 s
/// of pure waiting; four at a time is two rounds (~0.5 s) without sending a
/// small database a burst.
const int kTelemetryConcurrency = 4;

/// Runs [tasks] with at most [maxConcurrent] in flight. Every task runs even
/// when another fails; each one is expected to handle its own error.
@visibleForTesting
Future<void> runBounded(List<Future<void> Function()> tasks, int maxConcurrent) async {
  var next = 0;
  Future<void> worker() async {
    while (next < tasks.length) {
      final task = tasks[next++];
      await task();
    }
  }

  final n = maxConcurrent < tasks.length ? maxConcurrent : tasks.length;
  await Future.wait([for (var i = 0; i < n; i++) worker()]);
}

String _ymdOf(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// The online dashboard figures, read in parallel (bounded).
///
/// One read per figure group, each with its own error handling: a read that
/// fails leaves only its own figures at zero (as before) and is logged, it
/// never blanks the others. The customers' outstanding total is not read here:
/// the dashboard sums it from clientsProvider, which it already loads for the
/// "Money owed" list. Staff wages, product counts and active trips used to be
/// read too, but no screen shows them.
Future<DashboardMetrics> fetchOnlineMetrics(
  SupabaseClient client,
  String tenantId,
  DateTime now, {
  int maxConcurrent = kTelemetryConcurrency,
}) async {
  final today = DateTime(now.year, now.month, now.day);
  final todayStr = _ymdOf(today);
  final tomorrowStr = _ymdOf(today.add(const Duration(days: 1)));

  double salesSum = 0, expensesSum = 0, purchasesSum = 0, cashBal = 0;
  int billCount = 0, expenseCount = 0, purchaseCount = 0;
  bool hasDayBook = false;
  double yesterdaySoFar = 0;
  List<double> hourly = const [];
  final List<DayTotals> weekly = [];

  Future<void> Function() guarded(String what, Future<void> Function() read) =>
      () async {
        try {
          await read();
        } catch (e) {
          debugPrint('[telemetry] $what failed: $e');
        }
      };

  await runBounded([
    guarded('today sales', () async {
      final salesData = await _countableSales(
          client, 'totalAmount, created_at, sold_at', tenantId, todayStr,
          before: tomorrowStr);
      final rows = <(DateTime?, double)>[];
      var sum = 0.0;
      for (var s in salesData) {
        final amount = double.tryParse(s['totalAmount']?.toString() ?? '0') ?? 0;
        sum += amount;
        rows.add((DateTime.tryParse((s['sold_at'] ?? s['created_at'])?.toString() ?? ''), amount));
      }
      salesSum = sum;
      billCount = salesData.length;
      hourly = bucketByHour(rows);
    }),
    // Weekly sales
    guarded('weekly sales', () async {
      final Map<String, double> byDate = {};
      for (int i = 6; i >= 0; i--) {
        byDate[_ymdOf(today.subtract(Duration(days: i)))] = 0;
      }
      final fromStr = _ymdOf(today.subtract(const Duration(days: 6)));
      final rawRows = await _countableSales(
          client, 'date, totalAmount', tenantId, fromStr,
          through: todayStr);
      for (final row in rawRows) {
        final key = row['date']?.toString() ?? '';
        if (byDate.containsKey(key)) {
          byDate[key] = (byDate[key] ?? 0) +
              (double.tryParse(row['totalAmount']?.toString() ?? '0') ?? 0);
        }
      }
      for (int i = 6; i >= 0; i--) {
        final d = today.subtract(Duration(days: i));
        weekly.add(DayTotals(date: d, amount: byDate[_ymdOf(d)] ?? 0));
      }
    }),
    // Yesterday, up to this same clock time -- the only fair comparison.
    guarded('yesterday sales', () async {
      final yStr = _ymdOf(today.subtract(const Duration(days: 1)));
      final yRows = await _countableSales(
          client, 'totalAmount, created_at, sold_at', tenantId, yStr,
          before: todayStr);
      yesterdaySoFar = takingsUpToNow(
        yRows.map((r) => (
          DateTime.tryParse((r['sold_at'] ?? r['created_at'])?.toString() ?? ''),
          double.tryParse(r['totalAmount']?.toString() ?? '0') ?? 0,
        )),
        now,
      );
    }),
    guarded('expenses', () async {
      final expData = await client
          .from('expenses').select('amount').isFilter('deleted_at', null)
          .eq('tenant_id', tenantId).gte('date', todayStr).lt('date', tomorrowStr);
      var sum = 0.0;
      for (var e in expData) {
        sum += double.tryParse(e['amount']?.toString() ?? '0') ?? 0;
      }
      expensesSum = sum;
      expenseCount = expData.length;
    }),
    guarded('purchases', () async {
      final pchData = await client
          .from('purchases').select('total_amount').isFilter('deleted_at', null)
          .eq('tenant_id', tenantId).gte('date', todayStr).lt('date', tomorrowStr);
      var sum = 0.0;
      for (var p in pchData) {
        sum += double.tryParse(p['total_amount']?.toString() ?? '0') ?? 0;
      }
      purchasesSum = sum;
      purchaseCount = pchData.length;
    }),
    guarded('day book', () async {
      final dbData = await client.from('day_book').select('closing_balance')
          .eq('tenant_id', tenantId).eq('date', todayStr).limit(1);
      if (dbData.isNotEmpty) {
        hasDayBook = true;
        cashBal = double.tryParse(dbData[0]['closing_balance']?.toString() ?? '0') ?? 0;
      }
    }),
  ], maxConcurrent);

  return DashboardMetrics(
    todaySales: salesSum,
    todayExpenses: expensesSum,
    todayPurchases: purchasesSum,
    currentCashBalance: cashBal,
    weeklySales: weekly,
    todayBillCount: billCount,
    hourlySales: hourly,
    yesterdayToDate: yesterdaySoFar,
    hasDayBook: hasDayBook,
    expenseCount: expenseCount,
    purchaseCount: purchaseCount,
    fromCache: false,
  );
}

final telemetryProvider = FutureProvider<DashboardMetrics>((ref) async {
  // Re-run when the phone goes online <-> offline, and only then. Watching the
  // raw value re-ran every read when the first connectivity answer arrived
  // (loading -> wifi), though "online" had not changed.
  final isOnline = ref.watch(connectivityProvider
      .select((v) => v.asData?.value != ConnectivityResult.none));

  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return DashboardMetrics();
  final tenantId = ctx.tenantId;

  // Shop (IST) wall clock: "today" is the Indian day on any phone zone.
  final now = shopNow();
  final today = DateTime(now.year, now.month, now.day);
  final tomorrow = today.add(const Duration(days: 1));

  // ── Try Supabase (online path) ─────────────────────────────────────────────
  if (isOnline) {
    try {
      return await fetchOnlineMetrics(supabase, tenantId, now);
    } catch (e) {
      debugPrint('[telemetry] online read failed, using local DB: $e');
      // Fall through to local DB
    }
  }

  // ── Offline fallback — read from local Drift DB ────────────────────────────
  try {
    final db = ref.read(databaseProvider);

    // Today's sales from local DB
    final todaySalesRows = await (db.select(db.sales)
          ..where((t) =>
              t.tenantId.equals(tenantId) &
              t.date.isBiggerOrEqualValue(today) &
              t.date.isSmallerThanValue(tomorrow)))
        .get();
    final salesSum = todaySalesRows.fold(0.0, (s, r) => s + r.totalAmount);
    // createdAt is nullable on the local table, so a row that predates it
    // still counts toward the total and the bill count -- it just cannot be
    // placed in an hour. See bucketByHour.
    final hourly = bucketByHour(
      todaySalesRows.map((r) => (r.createdAt, r.totalAmount)),
    );

    // Today's expenses
    final todayExpRows = await (db.select(db.expenses)
          ..where((t) =>
              t.tenantId.equals(tenantId) &
              t.date.isBiggerOrEqualValue(today) &
              t.date.isSmallerThanValue(tomorrow)))
        .get();
    final expensesSum = todayExpRows.fold(0.0, (s, r) => s + r.amount);

    final yesterday = today.subtract(const Duration(days: 1));
    final yesterdayRows = await (db.select(db.sales)
          ..where((t) =>
              t.tenantId.equals(tenantId) &
              t.date.isBiggerOrEqualValue(yesterday) &
              t.date.isSmallerThanValue(today)))
        .get();
    final yesterdaySoFar = takingsUpToNow(
      yesterdayRows.map((r) => (r.createdAt, r.totalAmount)),
      now,
    );

    // Weekly sales from local DB
    final sevenAgo = today.subtract(const Duration(days: 6));
    final weeklySalesRows = await (db.select(db.sales)
          ..where((t) =>
              t.tenantId.equals(tenantId) &
              t.date.isBiggerOrEqualValue(sevenAgo) &
              t.date.isSmallerOrEqualValue(today)))
        .get();
    final Map<String, double> byDate = {};
    for (int i = 6; i >= 0; i--) {
      final d = today.subtract(Duration(days: i));
      final key = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      byDate[key] = 0;
    }
    for (final row in weeklySalesRows) {
      final d = row.date;
      final key = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      if (byDate.containsKey(key)) byDate[key] = (byDate[key] ?? 0) + row.totalAmount;
    }
    final weekly = <DayTotals>[];
    for (int i = 6; i >= 0; i--) {
      final d = today.subtract(Duration(days: i));
      final key = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      weekly.add(DayTotals(date: d, amount: byDate[key] ?? 0));
    }

    return DashboardMetrics(
      todaySales: salesSum,
      todayExpenses: expensesSum,
      weeklySales: weekly,
      todayBillCount: todaySalesRows.length,
      hourlySales: hourly,
      yesterdayToDate: yesterdaySoFar,
      expenseCount: todayExpRows.length,
      fromCache: true,
    );
  } catch (_) {
    return DashboardMetrics();
  }
});
