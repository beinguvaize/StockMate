import 'dart:collection';
import 'dart:convert';
import 'package:mobile_app/core/database/sync_errors.dart' show requestNeverLeft;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestFilterBuilder, PostgrestList;
import 'package:mobile_app/features/reports/data/read_all_rows.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:drift/drift.dart' show OrderingTerm, OrderingMode, Expression, ComparableExpr, BooleanExpressionOperators;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart'
    show unsyncedSaleCountProvider, refusedJobCountProvider;
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/main.dart' show databaseProvider;

// Total quantity sold per product (from recent sales' items). Used to order
// the POS / Van product grid with best-sellers first.
final topSellingQtyProvider = FutureProvider<Map<String, double>>((ref) async {
  final sales = await ref.watch(recentSalesProvider.future);
  final m = <String, double>{};
  for (final s in sales) {
    for (final it in (s.items ?? const [])) {
      if (it is! Map) continue;
      final id = (it['id'] ?? it['productId'])?.toString();
      if (id == null || id.isEmpty) continue;
      final q = it['quantity'] ?? it['qty'] ?? 0;
      final qd = q is num ? q.toDouble() : (double.tryParse('$q') ?? 0);
      m[id] = (m[id] ?? 0) + qd;
    }
  }
  return m;
});

// Cache-first recent sales. Mirrors web useSales: tenant-scoped, newest first,
// 500-row cap. Falls back to local Drift sales table when offline.
//
// Either way, sales rung on this phone that the server has not confirmed yet
// are laid over the top from the outbox, tagged pending / refused, so the
// cashier never sees a sale "disappear" between ringing it and syncing it.
final recentSalesProvider = FutureProvider<List<Sale>>((ref) async {
  // Re-run when a queued sale is added, lands or is refused. "Not counted
  // yet" reads as 0: the count streams answer a moment after this starts, and
  // treating that first 0 as a change re-sent the 500-row read (and every
  // period total that follows it) on each open. The outbox is read below
  // anyway, so the first answer carries nothing new unless it is non-zero.
  ref.watch(unsyncedSaleCountProvider.select((v) => v.valueOrNull ?? 0));
  ref.watch(refusedJobCountProvider.select((v) => v.valueOrNull ?? 0));
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  final db = ref.read(databaseProvider);

  List<Map<String, dynamic>> base;
  var offline = false;
  final delta = ref.read(deltaSyncProvider);
  try {
    // Only the sales that changed since the last round come over the wire
    // (delta_sync.dart). Null: the old full fetch (no probe on the server, or
    // the local copy cannot be read).
    base = await delta.listOrNull(ctx.tenantId, DeltaSpec.sales) ??
        await _legacyRecentSales(ctx.tenantId);
  } catch (e) {
    offline = true;
    // The list as it was last synced, when the phone holds it complete.
    final held = await delta.heldOrNull(ctx.tenantId, DeltaSpec.sales);
    debugPrint('[recentSalesProvider] online failed, using '
        '${held != null ? 'the synced copy' : 'Drift cache'}: $e');
    base = held ?? await _driftRecentSales(db, ctx.tenantId);
  }

  try {
    final ops = await unsyncedOps(db, ctx.tenantId, includeSynced: offline);
    if (ops.isNotEmpty) {
      final clients = await (db.select(db.clients)
            ..where((t) => t.tenantId.equals(ctx.tenantId)))
          .get();
      base = overlayUnsyncedSales(base, ops,
          clientNames: {for (final c in clients) c.id: c.name});
    }
  } catch (e) {
    debugPrint('[recentSalesProvider] outbox overlay failed: $e');
  }
  return base.map(Sale.fromJson).toList();
});

// ── Every bill, for money owed ───────────────────────────────────────────────
//
// The recent list stops at the newest 500 bills of the shop. An age, a list of
// unpaid bills or a statement built from it misses older ones, so those read
// the bills they need to the end.

/// The recent list standing in for a whole read that failed: older bills may
/// not be in it. [offline] when the request never reached the server.
class PartialBills extends UnmodifiableListView<Sale> {
  final bool offline;
  PartialBills(super.source, {required this.offline});
}

/// The line to show by figures made from [bills]; null when all were read.
String? billsShortNote(List<Sale>? bills) => bills is PartialBills
    ? (bills.offline
        ? 'Offline: older bills may be missing.'
        : 'Could not read all bills: older ones may be missing.')
    : null;

/// Every unpaid bill of the shop, for how old the money owed is. Released when
/// nothing shows it, or every refresh would go on reading it.
final openBillsProvider = FutureProvider.autoDispose<List<Sale>>((ref) => _allBills(
    ref,
    'unpaid bills',
    (q) => q.or(
        'paymentStatus.is.null,paymentStatus.not.in.(PAID,VOIDED,FAILED)'),
    (s) => true));

/// Every bill of one client. Released when the screen showing it closes.
final clientSalesProvider =
    FutureProvider.autoDispose.family<List<Sale>, String>(
    (ref, clientId) => _allBills(ref, 'this client\'s bills',
        (q) => q.eq('shopId', clientId), (s) => s.shopId == clientId));

/// The bills [narrow] asks the server for, with those still queued on this
/// phone. A read that stops part way is an error. Without a connection it is
/// the recent list, as before.
Future<List<Sale>> _allBills(
    Ref ref,
    String what,
    PostgrestFilterBuilder<PostgrestList> Function(
            PostgrestFilterBuilder<PostgrestList> q)
        narrow,
    bool Function(Sale s) keep) async {
  // Follows every refresh of the recent list, and is what is shown offline.
  final recent = await ref.watch(recentSalesProvider.future);
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return recent.where(keep).toList();
  List<Map<String, dynamic>> base;
  try {
    base = await readAllRows(
        what,
        (from, to) => narrow(supabase
                .from('sales')
                .select()
                .eq('tenant_id', ctx.tenantId)
                .isFilter('deleted_at', null))
            .order('created_at', ascending: false)
            .order('id')
            .range(from, to));
  } on ReportReadIncomplete {
    rethrow;
  } catch (e) {
    debugPrint('[sales] could not read $what, using the recent list: $e');
    return PartialBills(recent.where(keep).toList(),
        offline: requestNeverLeft(e));
  }
  try {
    final db = ref.read(databaseProvider);
    final ops = await unsyncedOps(db, ctx.tenantId);
    if (ops.isNotEmpty) {
      final clients = await (db.select(db.clients)
            ..where((t) => t.tenantId.equals(ctx.tenantId)))
          .get();
      base = overlayUnsyncedSales(base, ops,
          clientNames: {for (final c in clients) c.id: c.name});
    }
  } catch (e) {
    debugPrint('[sales] outbox overlay failed: $e');
  }
  return base.map(Sale.fromJson).where(keep).toList();
}

/// 1.7.42's fetch: newest 500 by created_at.
Future<List<Map<String, dynamic>>> _legacyRecentSales(String tenantId) async {
  final response = await supabase
      .from('sales')
      .select().isFilter('deleted_at', null)
      .eq('tenant_id', tenantId)
      .order('created_at', ascending: false)
      .limit(500);
  final rows = (response as List).cast<Map<String, dynamic>>();
  SyncMeter.count(rows.length);
  return rows;
}

Future<List<Map<String, dynamic>>> _driftRecentSales(AppDatabase db, String tenantId) async {
    final rows = await (db.select(db.sales)
          ..where((t) => t.tenantId.equals(tenantId))
          ..orderBy([
            (t) => OrderingTerm(expression: t.date, mode: OrderingMode.desc),
            (t) => OrderingTerm(expression: t.id,   mode: OrderingMode.desc),
          ])
          ..limit(500))
        .get();
    return rows
        .map((r) => <String, dynamic>{
              'id': r.id,
              'tenant_id': r.tenantId,
              'shopId': r.clientId,
              'paymentMethod': r.paymentMethod,
              'paymentStatus': r.paymentStatus,
              'subtotal': r.subtotal,
              'tax': r.tax,
              'totalAmount': r.totalAmount,
              'paidAmount': r.paidAmount,
              'receipt_paid': r.receiptPaid,
              'date': r.date.toIso8601String().split('T').first,
              'items': jsonDecode(r.itemsJson),
              if (r.createdAt != null) 'created_at': r.createdAt!.toIso8601String(),
              if (r.customerInfoJson != null) 'customerInfo': jsonDecode(r.customerInfoJson!),
            })
        .toList();
}

// ── Sales history (phone Sales screen) ───────────────────────────────────────
//
// recentSalesProvider above stays as it was for every other screen. The Sales
// history screen reads these instead: a date-bounded list that grows 100 rows
// at a time as the user scrolls, and server-side period totals so the headline
// is not "the sum of whatever 500 rows we happened to load".

const salesPageSize = 100;

/// (from, to, limit). from/to are yyyy-MM-dd, inclusive; null = unbounded.
typedef SalesHistoryQuery = ({String? from, String? to, int limit});

/// Is the yyyy-MM-dd day of [date] within [from]..[to]? One that cannot be read
/// is kept.
bool _inPeriod(String? date, String? from, String? to) {
  final d = date == null ? null : DateTime.tryParse(date);
  if (d == null) return true;
  final day = _ymd(d);
  return (from == null || day.compareTo(from) >= 0) &&
      (to == null || day.compareTo(to) <= 0);
}

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// The bill's day from the local table, which keeps it as an instant: midnight
/// where the phone was when it saved the row. Midnight here: that day. Else the
/// phone's time zone was changed since, and it is the shop's day.
String _storedDay(DateTime d) =>
    _ymd(d.hour == 0 && d.minute == 0 ? d : shopNow(d));

/// This phone's saved bills in a period, whole (no page limit, so they can be
/// totalled), newest first. The table has no void columns; the synced copy, when
/// the phone holds one, has them and the day as the server gave them.
Future<List<Map<String, dynamic>>> _localSales(
    Ref ref, AppDatabase db, String tenantId, String? fromYmd, String? toYmd) async {
  final held = {
    for (final r in await ref
            .read(deltaSyncProvider)
            .heldOrNull(tenantId, DeltaSpec.sales) ??
        const <Map<String, dynamic>>[])
      r['id']: r
  };
  final from = fromYmd == null ? null : DateTime.tryParse(fromYmd);
  final to = toYmd == null ? null : DateTime.tryParse(toYmd);
  final rows = await (db.select(db.sales)
        ..where((t) {
          // A day more on each side: see _storedDay.
          Expression<bool> p = t.tenantId.equals(tenantId);
          if (from != null) {
            p = p & t.date.isBiggerOrEqualValue(DateTime(from.year, from.month, from.day - 1));
          }
          if (to != null) {
            p = p & t.date.isSmallerThanValue(DateTime(to.year, to.month, to.day + 2));
          }
          return p;
        })
        ..orderBy([
          (t) => OrderingTerm(expression: t.date, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
        ]))
      .get();
  return [
    for (final r in rows)
      if (_inPeriod('${held[r.id]?['date'] ?? _storedDay(r.date)}', fromYmd, toYmd))
        {
          'id': r.id,
          'tenant_id': r.tenantId,
          'shopId': r.clientId,
          'paymentMethod': r.paymentMethod,
          'paymentStatus': r.paymentStatus,
          'subtotal': r.subtotal,
          'tax': r.tax,
          'totalAmount': r.totalAmount,
          'paidAmount': r.paidAmount,
          'receipt_paid': r.receiptPaid,
          'date': held[r.id]?['date'] ?? _storedDay(r.date),
          'status': held[r.id]?['status'],
          'voided_at': held[r.id]?['voided_at'],
          'items': jsonDecode(r.itemsJson),
          if (r.createdAt != null) 'created_at': r.createdAt!.toIso8601String(),
          if (r.customerInfoJson != null) 'customerInfo': jsonDecode(r.customerInfoJson!),
        }
  ];
}

/// [base] with the bills still queued on this phone that fall in the period.
Future<List<Sale>> _withWaiting(AppDatabase db, String tenantId,
    List<Map<String, dynamic>> base, String? from, String? to,
    {required bool offline}) async {
  try {
    final ops = await unsyncedOps(db, tenantId, includeSynced: offline);
    if (ops.isNotEmpty) {
      final clients = await (db.select(db.clients)
            ..where((t) => t.tenantId.equals(tenantId)))
          .get();
      base = overlayUnsyncedSales(base, ops,
          clientNames: {for (final c in clients) c.id: c.name});
    }
    // A bill whose void is queued behind it (a UPI bill that was not paid).
    final voids = {
      for (final o in await unsyncedOps(db, tenantId,
          rpcName: 'void_sale', includeSynced: offline))
        if (o.state != UnsyncedState.refused) o.opId
    };
    if (voids.isNotEmpty) {
      base = [
        for (final r in base)
          voids.contains(r['id']) && (offline || r['_sync'] == 'pending')
              ? {...r, 'paymentStatus': 'VOIDED'}
              : r
      ];
    }
  } catch (e) {
    debugPrint('[sales] outbox overlay failed: $e');
  }
  // Queued sales outside the chosen period do not belong in this view.
  return [
    for (final s in base.map(Sale.fromJson))
      if ((s.syncState == null && !offline) || _inPeriod(s.date, from, to)) s
  ];
}

/// The bills this phone knows of in a period, waiting ones included, without
/// asking the server.
Future<List<Sale>> salesOnThisPhone(
        Ref ref, AppDatabase db, String tenantId, String from, String to) async =>
    _withWaiting(db, tenantId, await _localSales(ref, db, tenantId, from, to), from, to,
        offline: true);

final salesHistoryProvider =
    FutureProvider.family<List<Sale>, SalesHistoryQuery>((ref, q) async {
  // Follow every existing invalidation of the recent list (realtime, add sale,
  // collect, void) and the outbox, so this screen never goes stale. `.future`
  // fires once per reload of the recent list; watching its value also fired
  // when that load FINISHED, which sent this read a second time.
  ref.watch(recentSalesProvider.future).ignore();
  ref.watch(unsyncedSaleCountProvider.select((v) => v.valueOrNull ?? 0));
  ref.watch(refusedJobCountProvider.select((v) => v.valueOrNull ?? 0));
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  final db = ref.read(databaseProvider);

  // sales.date may be a DATE or a timestamp: bound with < next day so both work.
  String? nextDay(String? ymd) {
    final d = ymd == null ? null : DateTime.tryParse(ymd);
    if (d == null) return null;
    final n = DateTime(d.year, d.month, d.day + 1);
    return '${n.year.toString().padLeft(4, '0')}-${n.month.toString().padLeft(2, '0')}-${n.day.toString().padLeft(2, '0')}';
  }

  List<Map<String, dynamic>> base;
  var offline = false;
  try {
    var query = supabase
        .from('sales')
        .select()
        .isFilter('deleted_at', null)
        .eq('tenant_id', ctx.tenantId);
    if (q.from != null) query = query.gte('date', q.from!);
    final nd = nextDay(q.to);
    if (nd != null) query = query.lt('date', nd);
    final response =
        await query.order('created_at', ascending: false).limit(q.limit);
    base = (response as List).cast<Map<String, dynamic>>();
  } catch (e) {
    debugPrint('[salesHistoryProvider] online failed, using Drift cache: $e');
    offline = true;
    base = await _localSales(ref, db, ctx.tenantId, q.from, q.to);
  }

  return _withWaiting(db, ctx.tenantId, base, q.from, q.to, offline: offline);
});

/// The bill's sales.fulfillment_status, read from the server when the screen
/// was handed a row without it (an invoices-table row carries only sale_id).
/// Null when it cannot be read (offline, no
/// such bill): the bill screen then offers a return as before and the server's
/// RETURN_BEFORE_DISPATCH refusal is the backstop. The reason is logged.
final billFulfillmentProvider =
    FutureProvider.autoDispose.family<String?, String>((ref, saleId) async =>
        (await ref.watch(billFactsProvider(saleId).future))?.fulfillment);

/// What a bill holds that its invoice row does not: whether it was dispatched,
/// the discount with the rule its GST was worked out by, and whether its total
/// holds a delivery fee. One read of one
/// row when the invoice is opened, shared by the return button and the A4 the
/// phone draws. Null when it cannot be read; the reason is logged.
typedef BillFacts = ({String? fulfillment, double discount, bool gstAfterDiscount, bool delivery});

final billFactsProvider =
    FutureProvider.autoDispose.family<BillFacts?, String>((ref, saleId) async {
  try {
    final row = await supabase
        .from('sales')
        .select('fulfillment_status, discount, gst_after_discount, delivery_method')
        .eq('id', saleId)
        .maybeSingle();
    if (row == null) return null;
    return (
      fulfillment: row['fulfillment_status'] as String?,
      discount: double.tryParse('${row['discount']}') ?? 0,
      gstAfterDiscount: row['gst_after_discount'] == true,
      delivery: isDeliveryBill(row['delivery_method']),
    );
  } catch (e) {
    debugPrint('[billFactsProvider] $saleId: could not read the bill: $e');
    return null;
  }
});

/// Server totals for a period: {total, bills, due, credit_bills}. Null when the
/// server cannot be reached (the screen then sums what it has loaded).
final salesPeriodSummaryProvider =
    FutureProvider.family<Map<String, dynamic>?, ({String? from, String? to})>(
        (ref, q) async {
  // Once per reload of the recent list (see salesHistoryProvider): watching
  // its value called sales_period_summary again when that load finished.
  ref.watch(recentSalesProvider.future).ignore();
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return null;
  try {
    final r = await supabase
        .rpc('sales_period_summary', params: {'p_from': q.from, 'p_to': q.to});
    return r is Map ? Map<String, dynamic>.from(r) : null;
  } catch (e) {
    debugPrint('[salesPeriodSummaryProvider] $e');
    return null;
  }
});
