import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart';
import 'package:mobile_app/core/utils/non_cash_expenses.dart';
import 'daybook_models.dart';

/// The store id that means "all stores" on a day_book row.
const allStoresLocationId = '00000000-0000-0000-0000-000000000000';

class DaybookRepository {
  final SupabaseClient _client;
  // Optional so existing construction keeps working; when supplied, reads fall
  // back to the local cache instead of throwing with no connection.
  final AppDatabase? _db;
  DaybookRepository(this._client, [this._db]);

  Future<List<DayBookRecord>> fetchDayBookList(String tenantId) async {
    try {
      final data = await _client.from('day_book')
          .select()
          .eq('tenant_id', tenantId)
          .order('date', ascending: false)
          .limit(60);
      return (data as List).map((m) => DayBookRecord.fromMap(m as Map<String, dynamic>)).toList();
    } catch (e) {
      if (_db == null) rethrow;
      debugPrint('[daybook] list online failed, using Drift cache: $e');
      final rows = await cachedDayBook(_db, tenantId);
      return rows.map(DayBookRecord.fromMap).toList();
    }
  }

  Future<DayBookLedger> buildLedger({
    required String tenantId, required String date,
    required List<DayBookRecord> dayBookList,
  }) async {
    // Find day_book record for this date
    final rec = dayBookList.where((r) => r.date == date).firstOrNull;
    final hasOpening = rec != null;
    final openingBal = rec?.openingBalance ?? 0.0;
    final isLocked = rec?.isClosed ?? false;

    // prevClosing: most recent day_book before this date
    final sorted = [...dayBookList]..sort((a, b) => b.date.compareTo(a.date));
    final prev = sorted.where((r) => r.date.compareTo(date) < 0).firstOrNull;
    final prevClosing = prev?.closingBalance;

    // Fetch all transactions for this date in parallel.
    List<Map<String, dynamic>> sales, expenses, collections, purchases;
    var servedFromCache = false;
    try {
      final results = await Future.wait([
        _client.from('sales').select('id, totalAmount, paymentMethod, customerInfo, items, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
        _client.from('expenses').select('id, amount, category, note, payment_method, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
        _client.from('client_payments').select('id, amount, payment_method, notes, client_id, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
        _client.from('purchases').select('id, total_amount, payment_type, supplier_id, created_at').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId).eq('date', date),
      ]);
      sales = (results[0] as List).cast<Map<String, dynamic>>();
      expenses = (results[1] as List).cast<Map<String, dynamic>>();
      collections = (results[2] as List).cast<Map<String, dynamic>>();
      purchases = (results[3] as List).cast<Map<String, dynamic>>();
    } catch (e) {
      if (_db == null) rethrow;
      debugPrint('[daybook] ledger online failed, using Drift cache: $e');
      servedFromCache = true;
      // Only client_payments gained a cache in v6; sales, expenses and purchases
      // were already cached but without a date column to filter on, so they are
      // filtered here. An empty list is honest — it means nothing was cached for
      // that day, not that nothing happened.
      collections = await cachedClientPayments(_db, tenantId, date: date);
      sales = await cachedSalesForDate(_db, tenantId, date);
      expenses = await cachedExpensesForDate(_db, tenantId, date);
      purchases = await cachedPurchasesForDate(_db, tenantId, date);
    }

    // Staff advances given (OUT) and paid back (IN) move money with no
    // expense row: account_transactions with ref_type STAFF_ADVANCE. A shop
    // without advances has none. Read on its own so a failure here never
    // takes the day down; not cached, so offline they are missing (said on
    // screen through fromCache).
    var advanceMoves = <Map<String, dynamic>>[];
    if (!servedFromCache) {
      try {
        final rows = await _client.from('account_transactions').select()
            .eq('tenant_id', tenantId).eq('date', date).eq('ref_type', 'STAFF_ADVANCE');
        advanceMoves = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        debugPrint('[daybook] staff advance moves not read: $e');
      }
    }

    // Lay this phone's queued sales and collections for the day over the top.
    // The server copy wins when it has the row; refused ones are left out of
    // the figures (they are not in the books) and shown in the sync sheet.
    var unsynced = 0;
    if (_db != null) {
      try {
        final saleOps = (await unsyncedOps(_db, tenantId, includeSynced: servedFromCache))
            .where((o) => o.state != UnsyncedState.refused && o.date == date)
            .toList();
        sales = overlayUnsyncedSales(sales, saleOps)
            .map((r) => r['_sync'] == 'pending'
                ? {...r, '_note': 'Not synced yet'}
                : r)
            .toList();
        unsynced += sales.where((r) => r['_sync'] == 'pending').length;

        final payOps = (await unsyncedOps(_db, tenantId,
                rpcName: 'settle_client_payment', includeSynced: servedFromCache))
            .where((o) => o.state != UnsyncedState.refused && o.date == date);
        final haveIds = {for (final c in collections) c['id']};
        final extra = <Map<String, dynamic>>[];
        for (final op in payOps) {
          if (haveIds.contains(op.opId)) continue;
          extra.add({
            'id': op.opId,
            'amount': op.payload['p_amount'],
            'payment_method': op.payload['p_method'],
            'notes': op.state == UnsyncedState.pending ? 'Not synced yet' : null,
            'client_id': op.payload['p_client_id'],
            'created_at': op.createdAt.toUtc().toIso8601String(),
          });
          if (op.state == UnsyncedState.pending) unsynced++;
        }
        collections = [...collections, ...extra];
      } catch (e) {
        debugPrint('[daybook] outbox overlay failed: $e');
      }
    }

    const bankMethods = ['BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS', 'CARD', 'CHEQUE'];

    // Compute aggregates
    double cashSales = 0, bankSales = 0, creditSales = 0;
    for (final s in sales) {
      final method = ((s['paymentMethod'] as String?) ?? '').toUpperCase();
      final amt = (s['totalAmount'] as num?)?.toDouble() ?? 0;
      if (method == 'CREDIT') { creditSales += amt; }
      else if (bankMethods.contains(method)) { bankSales += amt; }
      else { cashSales += amt; }
    }

    double cashCollect = 0, bankCollect = 0;
    for (final p in collections) {
      final method = ((p['payment_method'] as String?) ?? '').toUpperCase();
      final amt = (p['amount'] as num?)?.toDouble() ?? 0;
      if (bankMethods.contains(method)) { bankCollect += amt; }
      else { cashCollect += amt; }
    }

    // ADVANCE (pay kept against a staff advance, an advance written off) and
    // ADJUSTMENT (a stock write-off) are expenses that moved no money: they
    // stay in the expense list but never in cash out.
    final split = splitExpenses(expenses);
    final totalExpenses = split.all;
    final moneyExpenses = split.money;

    double advCashIn = 0, advCashOut = 0;
    for (final t in advanceMoves) {
      if (((t['mode'] as String?) ?? 'CASH').toUpperCase() != 'CASH') continue;
      final amt = (t['amount'] as num?)?.toDouble() ?? 0;
      if (((t['direction'] as String?) ?? '').toUpperCase() == 'IN') {
        advCashIn += amt;
      } else {
        advCashOut += amt;
      }
    }

    double cashPurchPaid = 0, bankPurchPaid = 0;
    for (final p in purchases) {
      final method = ((p['payment_type'] as String?) ?? '').toUpperCase();
      final amt = (p['total_amount'] as num?)?.toDouble() ?? 0;
      if (bankMethods.contains(method)) { bankPurchPaid += amt; }
      else { cashPurchPaid += amt; }
    }

    final cashIn = cashSales + cashCollect + advCashIn;
    final bankIn = bankSales + bankCollect;
    final cashOut = moneyExpenses + cashPurchPaid + advCashOut;
    final totalPurchPaid = cashPurchPaid + bankPurchPaid;
    final closingBal = openingBal + cashIn - cashOut;

    // Build entries list sorted by createdAt
    final entries = <DayBookEntry>[];

    for (final s in sales) {
      final method = ((s['paymentMethod'] as String?) ?? 'CASH').toUpperCase();
      final isCredit = method == 'CREDIT';
      final amt = (s['totalAmount'] as num?)?.toDouble() ?? 0;
      final custInfo = s['customerInfo'] as Map?;
      final custName = custInfo?['name'] as String? ?? custInfo?['customerName'] as String?;
      final items = s['items'] as List?;
      final itemSummary = items != null && items.isNotEmpty
          ? (items.take(2).map((i) => (i as Map?)?['name'] ?? '').where((n) => n.isNotEmpty).join(', '))
          : null;
      entries.add(DayBookEntry(
        id: s['id'] as String? ?? '',
        type: isCredit ? EntryType.creditSale : EntryType.income,
        category: 'Sale',
        title: custName != null ? 'Sale to $custName' : 'Sale',
        note: s['_note'] != null
            ? [s['_note'], itemSummary].whereType<String>().join(' · ')
            : itemSummary,
        method: methodKindFromString(method),
        methodLabel: method,
        amount: amt,
        createdAt: DateTime.tryParse(s['created_at'] as String? ?? '') ?? DateTime.now(),
      ));
    }

    for (final e in expenses) {
      final locked = lockedExpenseLabel(
          method: e['payment_method'] as String?, id: e['id'] as String?);
      entries.add(DayBookEntry(
        id: e['id'] as String? ?? '',
        type: EntryType.expense,
        category: (e['category'] as String?) ?? 'Expense',
        title: (e['category'] as String?) ?? 'Expense',
        note: locked != null ? '$locked · no money moved' : e['note'] as String?,
        method: locked != null ? MethodKind.other : MethodKind.cash,
        methodLabel: locked != null ? 'NO MONEY MOVED' : 'CASH',
        amount: (e['amount'] as num?)?.toDouble() ?? 0,
        createdAt: DateTime.tryParse(e['created_at'] as String? ?? '') ?? DateTime.now(),
        noCash: locked != null,
      ));
    }

    for (final t in advanceMoves) {
      final inn = ((t['direction'] as String?) ?? '').toUpperCase() == 'IN';
      final mode = ((t['mode'] as String?) ?? 'CASH').toUpperCase();
      entries.add(DayBookEntry(
        id: t['id'] as String? ?? '',
        type: inn ? EntryType.income : EntryType.expense,
        category: 'Staff advance',
        title: inn ? 'Staff advance paid back' : 'Staff advance given',
        note: t['note'] as String?,
        method: methodKindFromString(mode),
        methodLabel: mode,
        amount: (t['amount'] as num?)?.toDouble() ?? 0,
        createdAt: DateTime.tryParse(t['created_at'] as String? ?? '') ??
            DateTime.tryParse('${t['date']}T12:00:00') ?? DateTime.now(),
        noCash: mode != 'CASH',
      ));
    }

    for (final p in collections) {
      entries.add(DayBookEntry(
        id: p['id'] as String? ?? '',
        type: EntryType.income,
        category: 'Collection',
        title: 'Payment Received',
        note: p['notes'] as String?,
        method: methodKindFromString(p['payment_method'] as String?),
        methodLabel: ((p['payment_method'] as String?) ?? 'CASH').toUpperCase(),
        amount: (p['amount'] as num?)?.toDouble() ?? 0,
        createdAt: DateTime.tryParse(p['created_at'] as String? ?? '') ?? DateTime.now(),
      ));
    }

    for (final p in purchases) {
      entries.add(DayBookEntry(
        id: p['id'] as String? ?? '',
        type: EntryType.expense,
        category: 'Purchase',
        title: 'Purchase Payment',
        note: null,
        method: methodKindFromString(p['payment_type'] as String?),
        methodLabel: ((p['payment_type'] as String?) ?? 'CASH').toUpperCase(),
        amount: (p['total_amount'] as num?)?.toDouble() ?? 0,
        createdAt: DateTime.tryParse(p['created_at'] as String? ?? '') ?? DateTime.now(),
      ));
    }

    entries.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    // Compute running balance (skip credit sales)
    double running = openingBal;
    for (final e in entries) {
      if (e.type == EntryType.creditSale || e.noCash) { e.runningBalance = running; continue; }
      if (e.type == EntryType.income) { running += e.amount; }
      else { running -= e.amount; }
      e.runningBalance = running;
    }

    return DayBookLedger(
      fromCache: servedFromCache,
      unsyncedEntries: unsynced,
      date: date,
      openingBal: openingBal,
      cashSales: cashSales, bankSales: bankSales, creditSales: creditSales,
      cashCollect: cashCollect, bankCollect: bankCollect,
      cashIn: cashIn, bankIn: bankIn,
      totalExpenses: totalExpenses,
      moneyExpenses: moneyExpenses,
      nonCashExpenses: split.nonCash,
      advanceCashIn: advCashIn,
      advanceCashOut: advCashOut,
      cashPurchPaid: cashPurchPaid, bankPurchPaid: bankPurchPaid,
      totalPurchPaid: totalPurchPaid, cashOut: cashOut,
      closingBal: closingBal,
      isLocked: isLocked, closedAt: rec?.closedAt,
      hasOpening: hasOpening,
      savedPhysicalCash: rec?.physicalCash,
      savedVariance: rec?.variance,
      prevClosing: prevClosing,
      entries: entries,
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
