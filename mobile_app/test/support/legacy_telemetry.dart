// The dashboard's online read path as released in 1.7.40, copied verbatim
// (the global `supabase` became a parameter, and the two ts.toLocal() reads
// now read IST, as the app has since shop-time: 1.7.40 used the phone's zone).
// The figure identity tests run the same rows through this and the new path.
//
// ignore_for_file: prefer_final_locals, unnecessary_cast

import 'package:mobile_app/core/utils/stock_levels.dart';
import 'package:mobile_app/features/dashboard/presentation/dashboard_logic.dart'
    show isCountableSale;
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;

const int kFirstTradingHour = 9;
const int kTradingHours = 12;

typedef LegacyDay = ({DateTime date, double amount});

double _takingsUpToNow(Iterable<(DateTime?, double)> rows, DateTime now) {
  final cutoff = Duration(hours: now.hour, minutes: now.minute);
  var sum = 0.0;
  for (final (ts, amount) in rows) {
    if (ts == null) continue;
    final local = ts.toUtc().add(const Duration(hours: 5, minutes: 30));
    if (Duration(hours: local.hour, minutes: local.minute) <= cutoff) {
      sum += amount;
    }
  }
  return sum;
}

List<double> _bucketByHour(Iterable<(DateTime?, double)> rows) {
  final buckets = List<double>.filled(kTradingHours, 0);
  for (final (ts, amount) in rows) {
    if (ts == null) continue;
    final slot = (ts.toUtc().add(const Duration(hours: 5, minutes: 30)).hour -
            kFirstTradingHour)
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
  SupabaseClient supabase,
  String cols,
  String tenantId,
  String from, {
  String? before,
  String? through,
}) async {
  Future<List<Map<String, dynamic>>> run(String select) async {
    var q = supabase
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


Future<Map<String, Object>> legacyOnlineMetrics(
    SupabaseClient supabase, String tenantId, DateTime now) async {
  final today = DateTime(now.year, now.month, now.day);
  final todayStr = '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
  final tomorrow = today.add(const Duration(days: 1));
  final tomorrowStr = '${tomorrow.year}-${tomorrow.month.toString().padLeft(2, '0')}-${tomorrow.day.toString().padLeft(2, '0')}';
      double salesSum = 0, expensesSum = 0, purchasesSum = 0;
      double cashBal = 0, outstandingSum = 0, salariesDebt = 0;
      int productsCount = 0, tripsCount = 0, lowStockCount = 0;
      int billCount = 0;
      int expenseCount = 0, purchaseCount = 0;
      bool hasDayBook = false;
      double yesterdaySoFar = 0;
      List<double> hourly = const [];

      try {
        final salesData = (await _countableSales(supabase, 
                'totalAmount, created_at, sold_at', tenantId, todayStr,
                before: tomorrowStr))
            .toList();
        final rows = <(DateTime?, double)>[];
        for (var s in salesData) {
          final amount = double.tryParse(s['totalAmount']?.toString() ?? '0') ?? 0;
          salesSum += amount;
          rows.add((DateTime.tryParse((s['sold_at'] ?? s['created_at'])?.toString() ?? ''), amount));
        }
        billCount = salesData.length;
        hourly = _bucketByHour(rows);
      } catch (_) {}

      try {
        final expData = await supabase
            .from('expenses').select('amount').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId).gte('date', todayStr).lt('date', tomorrowStr);
        expenseCount = expData.length;
        for (var e in expData) {
          expensesSum += double.tryParse(e['amount']?.toString() ?? '0') ?? 0;
        }
      } catch (_) {}

      try {
        final pchData = await supabase
            .from('purchases').select('total_amount').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId).gte('date', todayStr).lt('date', tomorrowStr);
        purchaseCount = pchData.length;
        for (var p in pchData) {
          purchasesSum += double.tryParse(p['total_amount']?.toString() ?? '0') ?? 0;
        }
      } catch (_) {}

      try {
        final dbData = await supabase.from('day_book').select('closing_balance')
            .eq('tenant_id', tenantId).eq('date', todayStr).limit(1);
        if (dbData.isNotEmpty) {
          hasDayBook = true;
          cashBal = double.tryParse(dbData[0]['closing_balance']?.toString() ?? '0') ?? 0;
        }
      } catch (_) {}

      try {
        final cpData = await supabase.from('clients').select('outstanding_balance').isFilter('deleted_at', null).eq('tenant_id', tenantId);
        for (var c in cpData) {
          outstandingSum += double.tryParse(c['outstanding_balance']?.toString() ?? '0') ?? 0;
        }
      } catch (_) {}

      try {
        final emData = await supabase.from('employees')
            .select('daily_rate, days_worked, amount_paid').isFilter('deleted_at', null).eq('tenant_id', tenantId);
        for (var e in emData) {
          final rate = double.tryParse(e['daily_rate']?.toString() ?? '500') ?? 500;
          final days = double.tryParse(e['days_worked']?.toString() ?? '0') ?? 0;
          final paid = double.tryParse(e['amount_paid']?.toString() ?? '0') ?? 0;
          final earned = rate * days;
          if (earned > paid) salariesDebt += (earned - paid);
        }
      } catch (_) {}

      try {
        final pData = await supabase.from('products')
            .select('stock, lowStockThreshold').isFilter('deleted_at', null).eq('tenant_id', tenantId);
        productsCount = pData.length;
        for (var p in pData) {
          // int.tryParse('42.5') is null, fell back to 0, and reported a full
          // shelf as low stock. Stock is a REAL column. See StockLevels.
          final st = StockLevels.parse(p['stock']);
          final threshold = (p['lowStockThreshold'] as num?)?.toDouble();
          if (StockLevels.needsRestock(st, threshold: threshold)) {
            lowStockCount++;
          }
        }
      } catch (_) {}

      try {
        final rtData = await supabase.from('routes').select('id')
            .eq('tenant_id', tenantId).eq('status', 'ACTIVE');
        tripsCount = rtData.length;
      } catch (_) {}

      // Yesterday, up to this same clock time -- the only fair comparison.
      try {
        final y = today.subtract(const Duration(days: 1));
        final yStr = '${y.year}-${y.month.toString().padLeft(2, '0')}-${y.day.toString().padLeft(2, '0')}';
        final yRows = await _countableSales(supabase, 
            'totalAmount, created_at, sold_at', tenantId, yStr,
            before: todayStr);
        yesterdaySoFar = _takingsUpToNow(
          yRows.map((r) => (
            DateTime.tryParse((r['sold_at'] ?? r['created_at'])?.toString() ?? ''),
            double.tryParse(r['totalAmount']?.toString() ?? '0') ?? 0,
          )),
          now,
        );
      } catch (_) {}

      // Weekly sales
      final List<LegacyDay> weekly = [];
      try {
        final Map<String, double> byDate = {};
        for (int i = 6; i >= 0; i--) {
          final d = today.subtract(Duration(days: i));
          final key = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
          byDate[key] = 0;
        }
        final sevenAgo = today.subtract(const Duration(days: 6));
        final fromStr = '${sevenAgo.year}-${sevenAgo.month.toString().padLeft(2, '0')}-${sevenAgo.day.toString().padLeft(2, '0')}';
        final rawRows = await _countableSales(supabase, 'date, totalAmount', tenantId, fromStr,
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
          final key = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
          weekly.add((date: d, amount: byDate[key] ?? 0));
        }
      } catch (_) {}


  return {
    'todaySales': salesSum,
    'todayExpenses': expensesSum,
    'todayPurchases': purchasesSum,
    'currentCashBalance': cashBal,
    'outstandingCollections': outstandingSum,
    'salariesPending': salariesDebt,
    'totalProducts': productsCount,
    'activeTrips': tripsCount,
    'lowStockItems': lowStockCount,
    'weeklySales': weekly,
    'todayBillCount': billCount,
    'hourlySales': hourly,
    'yesterdayToDate': yesterdaySoFar,
    'hasDayBook': hasDayBook,
    'expenseCount': expenseCount,
    'purchaseCount': purchaseCount,
  };
}
