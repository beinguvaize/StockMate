import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart';
import 'day_book_rules.dart';
import 'daybook_models.dart';

/// The store id that means "all stores" on a day_book row.
const allStoresLocationId = kAllStores;

class DaybookRepository {
  final SupabaseClient _client;
  // Optional so existing construction keeps working; when supplied, reads fall
  // back to the local cache instead of throwing with no connection.
  final AppDatabase? _db;
  DaybookRepository(this._client, [this._db]);

  /// Every day_book row, newest first, paged: History and the carried
  /// opening's anchor both need all of them (it used to stop at 60). A
  /// deleted day is left out, or it would go on supplying an opening.
  Future<List<DayBookRecord>> fetchDayBookList(String tenantId) async {
    try {
      final all = await _paged(
        () => _client
            .from('day_book')
            .select()
            .eq('tenant_id', tenantId)
            .isFilter('deleted_at', null)
            .order('date', ascending: false),
      );
      return all.map(DayBookRecord.fromMap).toList();
    } catch (e) {
      if (_db == null) rethrow;
      debugPrint('[daybook] list online failed, using Drift cache: $e');
      final rows = await cachedDayBook(_db, tenantId);
      return rows.map(DayBookRecord.fromMap).toList();
    }
  }

  static const _page = 1000;

  /// All rows of a query, a page at a time (PostgREST caps one response).
  Future<List<Map<String, dynamic>>> _paged(
    PostgrestTransformBuilder<PostgrestList> Function() query,
  ) async {
    final all = <Map<String, dynamic>>[];
    for (var from = 0; ; from += _page) {
      final rows = await query().range(from, from + _page - 1);
      all.addAll(rows.cast<Map<String, dynamic>>());
      if (rows.length < _page) break;
    }
    return all;
  }

  // The columns web's Day Book reads (useDayBookData SEL_*), so the same
  // rule sees the same fields.
  static const _selSales =
      'id, date, totalAmount, paidAmount, paymentStatus, '
      'paymentMethod, location_id, created_at, updated_at, customerInfo, items';
  static const _selExpense =
      'id, date, amount, payment_method, category, note, created_at, location_id';
  static const _selPurchase =
      'id, date, total_amount, paid_amount, payment_type, created_at';
  static const _selClientPay =
      'id, date, amount, payment_method, notes, created_at';
  static const _selSupplierPay =
      'id, date, amount, payment_method, purchase_id, supplier_name, supplier_id, created_at';
  static const _selTxn =
      'id, date, direction, amount, mode, ref_type, ref_id, note, location_id, created_at';

  /// Every money row for the dates [on] picks, from the server.
  Future<DayRows> _readOnline(
    String tenantId,
    PostgrestFilterBuilder<PostgrestList> Function(
      PostgrestFilterBuilder<PostgrestList>,
    )
    on,
  ) async {
    PostgrestTransformBuilder<PostgrestList> Function() q(
      String table,
      String sel, {
      bool deleted = true,
    }) => () {
      var b = _client.from(table).select(sel).eq('tenant_id', tenantId);
      if (deleted) b = b.isFilter('deleted_at', null);
      return on(b).order('id');
    };
    final r = await Future.wait([
      _paged(q('sales', _selSales)),
      _paged(q('expenses', _selExpense)),
      _paged(q('client_payments', _selClientPay)),
      _paged(q('purchases', _selPurchase)),
      _paged(q('supplier_payments', _selSupplierPay)),
      // account_transactions has no deleted_at. SALE = sale money by the day
      // it arrived; STAFF_ADVANCE = advances given and paid back.
      _paged(
        () => on(
          _client
              .from('account_transactions')
              .select(_selTxn)
              .eq('tenant_id', tenantId)
              .inFilter('ref_type', ['SALE', 'STAFF_ADVANCE']),
        ).order('id'),
      ),
    ]);
    return DayRows(
      sales: r[0],
      expenses: r[1],
      clientPayments: r[2],
      purchases: r[3],
      supplierPayments: r[4],
      saleReceipts: r[5].where((t) => t['ref_type'] == 'SALE').toList(),
      advanceMoves: r[5]
          .where((t) => t['ref_type'] == 'STAFF_ADVANCE')
          .toList(),
    );
  }

  /// The same from the phone's cache. It holds no ledger rows and no
  /// supplier payments, so a sale's receipt is taken from the sale itself
  /// (the money it says was received that day): the screen already says a
  /// cached day may be short.
  Future<DayRows> _readCached(
    String tenantId,
    bool Function(String day) on,
  ) async {
    final db = _db!;
    final sales = await cachedSalesWhere(db, tenantId, on);
    final pays = (await cachedClientPayments(db, tenantId))
        .where((p) => on('${p['date'] ?? ''}'.padRight(10).substring(0, 10)))
        .toList();
    return DayRows(
      sales: sales,
      expenses: await cachedExpensesWhere(db, tenantId, on),
      clientPayments: pays,
      purchases: await cachedPurchasesWhere(db, tenantId, on),
      saleReceipts: sales
          .map(_receiptFromSale)
          .whereType<Map<String, dynamic>>()
          .toList(),
    );
  }

  /// A sale's own receipt, for a sale with no ledger row yet (cached, or
  /// still on this phone): what it says was taken that day, in its method.
  /// A CREDIT sale posts no ledger row (counter money counts through
  /// receivedOnDay), so none.
  static Map<String, dynamic>? _receiptFromSale(Map<String, dynamic> s) {
    final method = '${s['paymentMethod'] ?? 'CASH'}'.toUpperCase();
    if (method == 'CREDIT') return null;
    final got = receivedOnDay(s);
    if (got == 0) return null;
    return {
      'id': 'RCPT-${s['id']}',
      'date': s['date'],
      'direction': 'IN',
      'amount': got,
      'mode': method,
      'ref_type': 'SALE',
    };
  }

  Future<DayBookLedger> buildLedger({
    required String tenantId,
    required String date,
    required List<DayBookRecord> dayBookList,
  }) async {
    // The days between the drawer's last count and this one, so a carried
    // opening adds every one of them (not only days with a row).
    final anchor = carryAnchor(date, drawerRows(dayBookList));
    final from = anchor?.date.substring(0, 10);
    final needsGap =
        from != null &&
        !dayBookList.any(
          (r) => r.date == date && (r.locationId ?? kAllStores) == kAllStores,
        );

    DayRows day, gap = DayRows.empty;
    var servedFromCache = false;
    try {
      final reads = await Future.wait([
        _readOnline(tenantId, (b) => b.eq('date', date)),
        if (needsGap)
          _readOnline(tenantId, (b) => b.gt('date', from).lt('date', date)),
      ]);
      day = reads[0];
      if (needsGap) gap = reads[1];
    } catch (e) {
      if (_db == null) rethrow;
      debugPrint('[daybook] ledger online failed, using Drift cache: $e');
      servedFromCache = true;
      day = await _readCached(tenantId, (d) => d == date);
      if (needsGap) {
        gap = await _readCached(tenantId, cachedDaysBetween(from, date));
      }
    }

    // Lay this phone's queued sales and collections for the day over the top.
    // The server copy wins when it has the row; refused ones are left out of
    // the figures (they are not in the books) and shown in the sync sheet.
    var unsynced = 0;
    if (_db != null) {
      try {
        final saleOps =
            (await unsyncedOps(_db, tenantId, includeSynced: servedFromCache))
                .where(
                  (o) => o.state != UnsyncedState.refused && o.date == date,
                )
                .toList();
        final haveSales = {for (final s in day.sales) s['id']};
        final sales = overlayUnsyncedSales(day.sales, saleOps)
            .map(
              (r) => r['_sync'] == 'pending'
                  ? {...r, '_note': 'Not synced yet'}
                  : r,
            )
            .toList();
        unsynced += sales.where((r) => r['_sync'] == 'pending').length;
        // A sale still on this phone has no ledger row yet: its own receipt.
        final extraReceipts = sales
            .where((r) => !haveSales.contains(r['id']))
            .map(_receiptFromSale)
            .whereType<Map<String, dynamic>>();

        final payOps = (await unsyncedOps(
          _db,
          tenantId,
          rpcName: 'settle_client_payment',
          includeSynced: servedFromCache,
        )).where((o) => o.state != UnsyncedState.refused && o.date == date);
        final haveIds = {for (final c in day.clientPayments) c['id']};
        final extra = <Map<String, dynamic>>[];
        for (final op in payOps) {
          if (haveIds.contains(op.opId)) continue;
          extra.add({
            'id': op.opId,
            'date': date,
            'amount': op.payload['p_amount'],
            'payment_method': op.payload['p_method'],
            'notes': op.state == UnsyncedState.pending
                ? 'Not synced yet'
                : null,
            'client_id': op.payload['p_client_id'],
            'created_at': op.createdAt.toUtc().toIso8601String(),
          });
          if (op.state == UnsyncedState.pending) unsynced++;
        }
        day = DayRows(
          sales: sales,
          expenses: day.expenses,
          clientPayments: [...day.clientPayments, ...extra],
          purchases: day.purchases,
          supplierPayments: day.supplierPayments,
          saleReceipts: [...day.saleReceipts, ...extraReceipts],
          advanceMoves: day.advanceMoves,
        );
      } catch (e) {
        debugPrint('[daybook] outbox overlay failed: $e');
      }
    }

    return buildDayLedger(
      selectedDate: date,
      day: day,
      dayBook: dayBookList,
      gap: gap,
      fromCache: servedFromCache,
      unsyncedEntries: unsynced,
    );
  }

  Future<void> upsertDayBook({
    required String tenantId,
    required String date,
    String? existingId,
    required Map<String, dynamic> payload,
  }) async {
    final raw = 'DB-$date-$tenantId';
    final id = existingId ?? (raw.length > 40 ? raw.substring(0, 40) : raw);
    // day_book has been one row per (tenant, date, store) since the
    // 20260601_day_book_per_store migration, and that triple is its only
    // unique key. The phone has no store picker, so it writes the all-stores
    // row, the same one web uses when no store is chosen. Naming the old
    // (tenant_id, date) pair here made Postgres reject every write with
    // 42P10, so nothing the phone saved to the Day Book ever landed.
    await _client.from('day_book').upsert({
      'id': id,
      'tenant_id': tenantId,
      'date': date,
      'location_id': allStoresLocationId,
      ...payload,
    }, onConflict: 'tenant_id,date,location_id');
  }
}
