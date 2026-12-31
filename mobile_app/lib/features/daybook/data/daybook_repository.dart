import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart';
import 'daybook_models.dart';
import 'day_book_rules.dart';
import 'day_close_queue.dart';

/// How many day_book rows the list holds.
const dayBookListSize = 60;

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
          // The web keeps one more row per store; the phone's day is the
          // all-stores one, which is also the row it writes.
          .eq('location_id', allStoresLocationId)
          .isFilter('deleted_at', null)
          .order('date', ascending: false)
          .limit(dayBookListSize);
      return (data as List).map((m) => DayBookRecord.fromMap(m as Map<String, dynamic>)).toList();
    } catch (e) {
      if (_db == null) rethrow;
      debugPrint('[daybook] list online failed, using Drift cache: $e');
      final rows = await cachedDayBook(_db, tenantId);
      return rows
          .where((r) => (r['location_id'] ?? allStoresLocationId) == allStoresLocationId)
          .map(DayBookRecord.fromMap)
          .toList();
    }
  }

  /// What the day's cash figures are made of right now, as a short text the
  /// server makes (20270269). Asked before the rows are read, so that a change
  /// in between is noticed. Null when it did not answer.
  Future<String?> readStamp(String tenantId, String date) async {
    try {
      return await _client.rpc('day_book_stamp', get: true, params: {
        'p_tenant_id': tenantId,
        'p_date': date,
        'p_location_id': allStoresLocationId,
      }) as String?;
    } catch (e) {
      debugPrint('[daybook] could not ask what the day holds: $e');
      return null;
    }
  }

  /// Money entries of this phone not delivered yet, in words; null for none.
  Future<String?> stillOwed(String tenantId) async => _db == null ? null : moneyOwed(_db, tenantId);

  /// The line on entries of [date] the server refused; null for none.
  Future<String?> refusedEntries(String tenantId, String date) async =>
      _db == null ? null : refusedLine(_db, tenantId, date);

  /// The server's row for [date]; null when the day has none. Throws when it
  /// cannot be read.
  Future<DayBookRecord?> readDay(String tenantId, String date) async {
    final rows = await _client.from('day_book').select()
        .eq('tenant_id', tenantId).eq('date', date)
        .eq('location_id', allStoresLocationId)
        .isFilter('deleted_at', null).limit(1);
    return rows.isEmpty ? null : DayBookRecord.fromMap(rows.first);
  }

  Future<DayBookRecord?> _dayBefore(String tenantId, String date) async {
    final rows = await _client.from('day_book').select()
        .eq('tenant_id', tenantId).lt('date', date)
        .eq('location_id', allStoresLocationId)
        .isFilter('deleted_at', null)
        .order('date', ascending: false).limit(1);
    return rows.isEmpty ? null : DayBookRecord.fromMap(rows.first);
  }

  Future<DayBookLedger> buildLedger({
    required String tenantId, required String date,
    required List<DayBookRecord> dayBookList,
  }) async {
    final stamp = await readStamp(tenantId, date);
    // The day's own row, always asked for after the stamp: the list can be
    // older, and its count would then be closed over the newer one the stamp
    // covers. Unread, the list's row is only shown: no count and no close.
    DayBookRecord? rec;
    var dayUnknown = false, rowUnread = false;
    try {
      rec = await readDay(tenantId, date);
    } catch (e) {
      debugPrint('[daybook] the row of $date could not be read: $e');
      rec = dayBookList.where((r) => r.date == date).firstOrNull;
      dayUnknown = rec == null;
      rowUnread = true;
    }
    final hasOpening = rec != null;
    final openingBal = rec?.openingBalance ?? 0.0;
    final isLocked = rec?.isClosed ?? false;

    // prevClosing: most recent day_book before this date
    final sorted = [...dayBookList]..sort((a, b) => b.date.compareTo(a.date));
    var prev = sorted.where((r) => r.date.compareTo(date) < 0).firstOrNull;
    if (prev == null && dayBookList.length >= dayBookListSize) {
      try {
        prev = await _dayBefore(tenantId, date);
      } catch (e) {
        debugPrint('[daybook] the day before $date could not be read: $e');
      }
    }
    // A close posts the counted difference to the cash book, so the next day
    // starts from what was counted: from the closing it would be posted again.
    final count = prev != null && prev.isClosed ? prev.physicalCash : null;
    final prevClosing = count ?? prev?.closingBalance;
    final prevCounted = count != null && count != prev?.closingBalance;

    // Fetch all transactions for this date in parallel.
    List<Map<String, dynamic>> sales, expenses, collections, purchases;
    // Money paid to suppliers. Not synced to the phone: a day shown from the
    // local copy has none, and says it is not complete (no Close Day).
    var supplierPayments = const <Map<String, dynamic>>[];
    // The day's sale money from the cash book (day_book_rules.dart). Null
    // when it could not be read: the bills alone decide, as before.
    List<Map<String, dynamic>>? saleLedger;
    // Money paid back that day (client_refunds). Read from the server only:
    // never synced to the phone. Null when it could not be read, and the
    // screen then says the day's cash out may be missing refunds.
    List<Map<String, dynamic>>? refunds;
    var servedFromCache = rowUnread;
    try {
      final results = await Future.wait([
        _client.from('sales').select('id, totalAmount, paymentMethod, paymentStatus, status, voided_at, paidAmount, shopId, date, updated_at, customerInfo, items, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
        _client.from('expenses').select('id, amount, category, note, payment_method, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
        _client.from('client_payments').select('id, amount, payment_method, notes, client_id, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
        _client.from('purchases').select('id, total_amount, payment_type, supplier_id, created_at').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId).eq('date', date),
        _client.from('supplier_payments').select('id, amount, payment_method, purchase_id, supplier_name, created_at')
            .eq('tenant_id', tenantId).eq('date', date).isFilter('deleted_at', null),
      ]);
      sales = (results[0] as List).cast<Map<String, dynamic>>();
      expenses = (results[1] as List).cast<Map<String, dynamic>>();
      collections = (results[2] as List).cast<Map<String, dynamic>>();
      purchases = (results[3] as List).cast<Map<String, dynamic>>();
      supplierPayments = (results[4] as List).cast<Map<String, dynamic>>();
      try {
        saleLedger = ((await _client
                .from('account_transactions')
                .select('id, amount, mode, direction, ref_id, date, note, created_at')
                .eq('tenant_id', tenantId)
                .eq('ref_type', 'SALE')
                .eq('date', date)) as List)
            .cast<Map<String, dynamic>>();
      } catch (e) {
        debugPrint('[daybook] cash book unreadable, using the bills: $e');
      }
      try {
        refunds = ((await _client
                .from('client_refunds')
                .select('id, client_id, return_id, amount, method, notes, created_at')
                .eq('tenant_id', tenantId)
                .eq('date', date)
                .isFilter('deleted_at', null)) as List)
            .cast<Map<String, dynamic>>();
      } catch (e) {
        // An older server has no client_refunds table: no refunds exist.
        final missing = e is PostgrestException &&
            (e.code == '42P01' || e.code == 'PGRST205');
        if (missing) refunds = const [];
        debugPrint('[daybook] refunds unreadable: $e');
      }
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
        final extra = queuedCreditPayments(sales).where((p) => !haveIds.contains(p['id'])).toList();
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

    // A row collected today can belong to a bill voided on an earlier day,
    // which the day's sales do not hold. For the "Voided" label only.
    final voidedBillIds = saleLedger == null
        ? const <String>{}
        : await _readVoidedBillIds(tenantId, billIdsToCheck(saleLedger, sales));

    return computeDayBookLedger(
      voidedBillIds: voidedBillIds,
      date: date,
      openingBal: openingBal,
      isLocked: isLocked,
      rec: rec,
      hasOpening: hasOpening,
      prevClosing: prevClosing,
      prevCounted: prevCounted,
      sales: sales,
      expenses: expenses,
      collections: collections,
      purchases: purchases,
      supplierPayments: supplierPayments,
      saleLedger: saleLedger,
      refunds: refunds,
      servedFromCache: servedFromCache,
      unsynced: unsynced,
      stamp: stamp,
      dayUnknown: dayUnknown,
    );
  }

  /// The voided ones among [ids]. Read straight from the server and never
  /// cached; nothing read here feeds a total. A failed read marks nothing.
  Future<Set<String>> _readVoidedBillIds(String tenantId, List<String> ids) async {
    const perRead = 100; // keeps the request address short
    final found = <String>{};
    try {
      for (var i = 0; i < ids.length; i += perRead) {
        final data = await _client
            .from('sales')
            .select('id')
            .eq('tenant_id', tenantId)
            .or(voidedBillFilter)
            .inFilter('id', ids.sublist(i, i + perRead > ids.length ? ids.length : i + perRead));
        found.addAll((data as List).map((s) => '${(s as Map)['id']}'));
      }
    } catch (e) {
      debugPrint('[daybook] could not check for voided bills: $e');
    }
    return found;
  }

  /// Saves the opening, the cash count or the close through the server's own
  /// rule (`save_day_book`, 20270269): a closed day is refused, [opId] sent
  /// again is written once, and a close posts its cash difference with it. The
  /// phone has no store picker, so it writes the all-stores day.
  Future<void> saveDay(Map<String, dynamic> request, {required String opId}) =>
      _client.rpc('save_day_book', params: {
        ...request,
        'p_location_id': allStoresLocationId,
        'p_op_id': opId,
      });
}


/// The day's figures and log from rows already read. Pure, so it can be
/// tested: [DaybookRepository.buildLedger] reads, this adds up.
DayBookLedger computeDayBookLedger({
  required String date,
  required double openingBal,
  required bool isLocked,
  required DayBookRecord? rec,
  required bool hasOpening,
  required double? prevClosing,
  bool prevCounted = false,
  required List<Map<String, dynamic>> sales,
  required List<Map<String, dynamic>> expenses,
  required List<Map<String, dynamic>> collections,
  required List<Map<String, dynamic>> purchases,
  List<Map<String, dynamic>> supplierPayments = const [],
  required List<Map<String, dynamic>>? saleLedger,
  required List<Map<String, dynamic>>? refunds,
  bool servedFromCache = false,
  int unsynced = 0,
  String? stamp,
  Set<String> voidedBillIds = const {},
  bool dayUnknown = false,
}) {
  const bankMethods = dayBookBankMethods;

  // Sale money per bill on this day, from the cash book.
  final ledgerBySale = <String, double>{};
  final ledgerModeBySale = <String, String>{};
  // The cash part of it (mode CASH, as the totals read it).
  final ledgerCashBySale = <String, double>{};
  for (final r in saleLedger ?? const <Map<String, dynamic>>[]) {
    // A reversed collection is its own money-out line (below), never
    // netted into what a bill took; a later collection is its own line too
    // (its own mode), so the running balance adds each once.
    if (isCollectionReversal(r) || isLaterCollection(r)) continue;
    final id = (r['ref_id'] ?? '').toString();
    ledgerBySale[id] = addUp([ledgerBySale[id] ?? 0, signedLedgerAmount(r)]);
    ledgerModeBySale[id] = (r['mode'] ?? 'CASH').toString().toUpperCase();
    if (ledgerModeBySale[id] == 'CASH') {
      ledgerCashBySale[id] = addUp([ledgerCashBySale[id] ?? 0, signedLedgerAmount(r)]);
    }
  }
  bool pendingSale(Map<String, dynamic> s) => s['_sync'] == 'pending';
  // What a bill put in the drawer today: its cash-book rows when they were
  // read (a queued bill is not in the books yet), else the bill's own
  // figure less any receipt money on it.
  double takings(Map<String, dynamic> s) =>
      saleLedger != null && !pendingSale(s)
          ? (ledgerBySale[s['id']] ?? 0)
          : offlineSaleTakings(s);

  // Compute aggregates
  double cashSales = 0, bankSales = 0, creditSales = 0;
  double cashReversed = 0, bankReversed = 0;
  if (saleLedger != null) {
    final byMode = saleReceiptsByMode(saleLedger);
    cashSales = byMode.cash;
    bankSales = byMode.bank;
    cashReversed = byMode.cashReversed;
    bankReversed = byMode.bankReversed;
  }
  for (final s in sales) {
    final method = ((s['paymentMethod'] as String?) ?? '').toUpperCase();
    // A voided bill is owed by nobody and was not a sale.
    if (method == 'CREDIT' && isVoidedBill(s)) continue;
    if (method == 'CREDIT') {
      creditSales = addUp([creditSales, (s['totalAmount'] as num?)?.toDouble() ?? 0]);
      continue;
    }
    if (saleLedger != null && !pendingSale(s)) continue; // counted above
    final amt = takings(s);
    if (bankMethods.contains(method)) { bankSales = addUp([bankSales, amt]); }
    else { cashSales = addUp([cashSales, amt]); }
  }

  double cashCollect = 0, bankCollect = 0;
  for (final p in collections) {
    final method = ((p['payment_method'] as String?) ?? '').toUpperCase();
    final amt = (p['amount'] as num?)?.toDouble() ?? 0;
    if (bankMethods.contains(method)) { bankCollect = addUp([bankCollect, amt]); }
    else { cashCollect = addUp([cashCollect, amt]); }
  }

  // Only CASH expenses leave the drawer; UPI/bank ones are listed but do not
  // move it (same rule as the web). No method on the row = cash (legacy).
  double totalExpenses = 0, cashExpenses = 0;
  for (final e in expenses) {
    final amt = (e['amount'] as num?)?.toDouble() ?? 0;
    totalExpenses = addUp([totalExpenses, amt]);
    final m = ((e['payment_method'] as String?) ?? 'CASH').toUpperCase();
    if (m == 'CASH') cashExpenses = addUp([cashExpenses, amt]);
  }

  // The web's rule (dayBookView.js): a purchase is cash or bank by its payment
  // type, and one on credit is neither.
  double cashPurchPaid = 0, bankPurchPaid = 0;
  for (final p in purchases) {
    final amt = (p['total_amount'] as num?)?.toDouble() ?? 0;
    if (_isCash(p['payment_type'])) { cashPurchPaid = addUp([cashPurchPaid, amt]); }
    else if (isBankMethod(p['payment_type'] as String?)) { bankPurchPaid = addUp([bankPurchPaid, amt]); }
  }

  // Money paid to suppliers: cash, else bank.
  double cashSupPay = 0, bankSupPay = 0;
  for (final p in supplierPayments) {
    final amt = (p['amount'] as num?)?.toDouble() ?? 0;
    if (_isCash(p['payment_method'])) { cashSupPay = addUp([cashSupPay, amt]); }
    else { bankSupPay = addUp([bankSupPay, amt]); }
  }

  // Refunds: cash ones leave the drawer; UPI and bank ones do not.
  double cashRefunds = 0, bankRefunds = 0;
  for (final r in refunds ?? const <Map<String, dynamic>>[]) {
    final amt = (r['amount'] as num?)?.toDouble() ?? 0;
    if (((r['method'] as String?) ?? 'CASH').toUpperCase() == 'CASH') {
      cashRefunds = addUp([cashRefunds, amt]);
    } else {
      bankRefunds = addUp([bankRefunds, amt]);
    }
  }

  final cashIn = addUp([cashSales, cashCollect]);
  final bankIn = addUp([bankSales, bankCollect]);
  final cashOut = addUp([cashExpenses, cashPurchPaid, cashSupPay, cashRefunds, cashReversed]);
  final totalPurchPaid = addUp([cashPurchPaid, bankPurchPaid, cashSupPay, bankSupPay]);
  final closingBal = addUp([openingBal, cashIn, -cashOut]);

  // Lines of a voided bill are marked (the web's rule, dayBookView.js).
  final voidedIds = <String>{
    for (final s in sales)
      if (isVoidedBill(s)) '${s['id']}',
    ...voidedBillIds,
  };

  // Build entries list sorted by createdAt. Each line's drawer effect (cash
  // in +, cash out −) is kept beside it by the same rule as the totals, so
  // the running balance ends at the closing on every day.
  final entries = <DayBookEntry>[];
  final effect = Map<DayBookEntry, double>.identity();
  void add(DayBookEntry e, double cash) { entries.add(e); effect[e] = cash; }

  for (final s in sales) {
    // A voided bill has no line, unless the cash book still holds money for
    // it: that money is in the totals, so its line stays.
    if (isVoidedBill(s) && !ledgerBySale.containsKey(s['id'])) continue;
    final method = ((s['paymentMethod'] as String?) ?? 'CASH').toUpperCase();
    final isCredit = method == 'CREDIT';
    final amt = (s['totalAmount'] as num?)?.toDouble() ?? 0;
    final custInfo = s['customerInfo'] as Map?;
    final custName = custInfo?['name'] as String? ?? custInfo?['customerName'] as String?;
    final items = s['items'] as List?;
    final itemSummary = items != null && items.isNotEmpty
        ? (items.take(2).map((i) => (i as Map?)?['name'] ?? '').where((n) => n.isNotEmpty).join(', '))
        : null;
    final at = DateTime.tryParse(s['created_at'] as String? ?? '') ?? DateTime.now();
    final inBook = saleLedger != null && !pendingSale(s);
    final saleCash = isCredit
        ? 0.0
        : inBook
            ? (ledgerCashBySale[s['id']] ?? 0)
            : (bankMethods.contains(method) ? 0.0 : takings(s));
    // Nobody owes the rest of a voided bill: what was paid, and no due.
    final voided = isVoidedBill(s);
    final got = isCredit
        ? (saleLedger != null ? (ledgerBySale[s['id']] ?? 0) : 0.0)
        : takings(s);
    final paidOf = voided && amt - got > 0.004
        ? 'Paid ${dayBookMoney(got)} of ${dayBookMoney(amt)}'
        : null;
    final noteParts = [s['_note'], itemSummary, paidOf]
        .whereType<String>()
        .where((p) => p.isNotEmpty);
    add(DayBookEntry(
      id: s['id'] as String? ?? '',
      voided: voided,
      type: isCredit ? EntryType.creditSale : EntryType.income,
      category: 'Sale',
      title: custName != null ? 'Sale to $custName' : 'Sale',
      note: noteParts.isEmpty ? null : noteParts.join(' · '),
      method: methodKindFromString(method),
      methodLabel: method,
      amount: isCredit ? amt : takings(s),
      createdAt: at,
    ), saleCash);
    // Money paid at the counter on a credit bill is in the cash book too.
    final paidOnCredit = isCredit && saleLedger != null && !pendingSale(s)
        ? (ledgerBySale[s['id']] ?? 0)
        : 0.0;
    // A credit bill of NO client taking money at the counter has no cash-book
    // row on the server (a client's is a client payment, in the collections).
    // Show it, marked, and move nothing: same as the web.
    final walkInCounter = isCredit && paidOnCredit.abs() <= 0.004
        ? walkInCreditCounterMoney(s)
        : 0.0;
    if (walkInCounter > 0.004) {
      add(DayBookEntry(
        id: '${s['id']}-paid',
        type: EntryType.income,
        category: 'Sale',
        title: 'Paid on credit bill',
        note: 'Bill #${(s['id'] as String? ?? '').split('-').last} · not in the cash book',
        method: MethodKind.cash,
        methodLabel: 'CASH',
        amount: walkInCounter,
        createdAt: at,
      ), 0);
    }
    if (paidOnCredit.abs() > 0.004) {
      add(DayBookEntry(
        id: '${s['id']}-paid',
        voided: voided,
        type: EntryType.income,
        category: 'Sale',
        title: custName != null ? 'Paid by $custName' : 'Paid on credit bill',
        note: 'Bill #${(s['id'] as String? ?? '').split('-').last}',
        method: methodKindFromString(ledgerModeBySale[s['id']]),
        methodLabel: ledgerModeBySale[s['id']] ?? 'CASH',
        amount: paidOnCredit,
        createdAt: at,
      ), ledgerCashBySale[s['id']] ?? 0);
    }
  }

  // Cash-book money today for a bill dated another day: a collection made
  // the old way (before receipts). Counted in the totals above, so listed.
  final todaysSaleIds = {for (final s in sales) s['id']};
  for (final r in saleLedger ?? const <Map<String, dynamic>>[]) {
    final id = (r['ref_id'] ?? '').toString();
    final mode = (r['mode'] ?? 'CASH').toString().toUpperCase();
    // A later collection taken back off a bill (20270230), whatever day the
    // bill is from: money out, its own line, slate like a refund (a UPI or
    // bank one does not leave the drawer).
    if (isCollectionReversal(r)) {
      add(DayBookEntry(
        id: (r['id'] ?? id).toString(),
        voided: voidedIds.contains(id),
        type: EntryType.refund,
        category: 'Collection reversed',
        title: 'Collection reversed',
        note: 'Bill #${id.split('-').last} · taken back off the bill',
        method: mode == 'CASH' ? MethodKind.cash : MethodKind.bank,
        methodLabel: mode,
        amount: _amount(r['amount']),
        createdAt: DateTime.tryParse('${r['created_at'] ?? ''}') ?? DateTime.now(),
      ), mode == 'CASH' ? -_amount(r['amount']) : 0);
      continue;
    }
    // A bill of today: its till money is on the bill's line; a later
    // collection on it gets its own line below.
    if (todaysSaleIds.contains(id) && !isLaterCollection(r)) continue;
    add(DayBookEntry(
      id: (r['id'] ?? id).toString(),
      voided: voidedIds.contains(id),
      type: EntryType.income,
      category: 'Collection',
      title: 'Payment Received',
      note: 'Bill #${id.split('-').last} · collected later',
      method: methodKindFromString(mode),
      methodLabel: mode,
      amount: signedLedgerAmount(r),
      createdAt: DateTime.tryParse('${r['created_at'] ?? ''}') ?? DateTime.now(),
    ), mode == 'CASH' ? signedLedgerAmount(r) : 0);
  }

  for (final e in expenses) {
    add(DayBookEntry(
      id: e['id'] as String? ?? '',
      type: EntryType.expense,
      category: (e['category'] as String?) ?? 'Expense',
      title: (e['category'] as String?) ?? 'Expense',
      note: e['note'] as String?,
      method: methodKindFromString(e['payment_method'] as String?),
      methodLabel: ((e['payment_method'] as String?) ?? 'CASH').toUpperCase(),
      amount: (e['amount'] as num?)?.toDouble() ?? 0,
      createdAt: DateTime.tryParse(e['created_at'] as String? ?? '') ?? DateTime.now(),
    ), ((e['payment_method'] as String?) ?? 'CASH').toUpperCase() == 'CASH'
        ? -((e['amount'] as num?)?.toDouble() ?? 0)
        : 0);
  }

  for (final p in collections) {
    final pm = ((p['payment_method'] as String?) ?? '').toUpperCase();
    add(DayBookEntry(
      id: p['id'] as String? ?? '',
      type: EntryType.income,
      category: 'Collection',
      title: 'Payment Received',
      note: p['notes'] as String?,
      method: methodKindFromString(p['payment_method'] as String?),
      methodLabel: ((p['payment_method'] as String?) ?? 'CASH').toUpperCase(),
      amount: (p['amount'] as num?)?.toDouble() ?? 0,
      createdAt: DateTime.tryParse(p['created_at'] as String? ?? '') ?? DateTime.now(),
    ), bankMethods.contains(pm) ? 0 : ((p['amount'] as num?)?.toDouble() ?? 0));
  }

  for (final p in purchases) {
    add(DayBookEntry(
      id: p['id'] as String? ?? '',
      type: EntryType.expense,
      category: 'Purchase',
      title: 'Purchase Payment',
      note: null,
      method: methodKindFromString(p['payment_type'] as String?),
      methodLabel: ((p['payment_type'] as String?) ?? 'CASH').toUpperCase(),
      amount: (p['total_amount'] as num?)?.toDouble() ?? 0,
      createdAt: DateTime.tryParse(p['created_at'] as String? ?? '') ?? DateTime.now(),
    ), _isCash(p['payment_type']) ? -((p['total_amount'] as num?)?.toDouble() ?? 0) : 0);
  }

  for (final p in supplierPayments) {
    final name = (p['supplier_name'] as String?) ?? '';
    final amt = (p['amount'] as num?)?.toDouble() ?? 0;
    add(DayBookEntry(
      id: p['id'] as String? ?? '',
      type: EntryType.expense,
      category: 'Supplier Payment',
      title: name.isNotEmpty ? 'Supplier — $name' : 'Supplier Payment',
      note: p['purchase_id'] != null ? 'Order settlement' : 'On-account',
      method: methodKindFromString(p['payment_method'] as String?),
      methodLabel: ((p['payment_method'] as String?) ?? 'CASH').toUpperCase(),
      amount: amt,
      createdAt: DateTime.tryParse(p['created_at'] as String? ?? '') ?? DateTime.now(),
    ), _isCash(p['payment_method']) ? -amt : 0);
  }

  for (final r in refunds ?? const <Map<String, dynamic>>[]) {
    final method = ((r['method'] as String?) ?? 'CASH').toUpperCase();
    add(DayBookEntry(
      id: r['id'] as String? ?? '',
      type: EntryType.refund,
      category: 'Refund',
      title: 'Refund paid',
      note: r['client_id'] == null ? 'Walk-in' : (r['notes'] as String?),
      method: method == 'CASH' ? MethodKind.cash : MethodKind.bank,
      methodLabel: method,
      amount: (r['amount'] as num?)?.toDouble() ?? 0,
      createdAt: DateTime.tryParse(r['created_at'] as String? ?? '') ?? DateTime.now(),
    ), method == 'CASH' ? -((r['amount'] as num?)?.toDouble() ?? 0) : 0);
  }

  entries.sort((a, b) => a.createdAt.compareTo(b.createdAt));

  // Running balance: each line's drawer effect, the same figures the totals
  // add up, so the last balance is the closing on every day.
  double running = openingBal;
  for (final e in entries) {
    running = addUp([running, effect[e] ?? 0]);
    e.runningBalance = running;
  }

  return DayBookLedger(
    dayUnknown: dayUnknown,
    // A day whose sale cash book or refunds could not be read is not complete
    // either: the same state, so it cannot be closed.
    fromCache: servedFromCache || saleLedger == null || refunds == null,
    unsyncedEntries: unsynced,
    stamp: stamp,
    date: date,
    openingBal: openingBal,
    cashSales: cashSales, bankSales: bankSales, creditSales: creditSales,
    cashCollect: cashCollect, bankCollect: bankCollect,
    cashIn: cashIn, bankIn: bankIn,
    totalExpenses: totalExpenses,
    cashPurchPaid: cashPurchPaid, bankPurchPaid: bankPurchPaid,
    cashSupPay: cashSupPay, bankSupPay: bankSupPay,
    totalPurchPaid: totalPurchPaid, cashOut: cashOut,
    cashRefunds: cashRefunds, bankRefunds: bankRefunds,
    cashReversed: cashReversed, bankReversed: bankReversed,
    refundsRead: refunds != null,
    closingBal: closingBal,
    isLocked: isLocked, closedAt: rec?.closedAt,
    hasOpening: hasOpening,
    savedPhysicalCash: rec?.physicalCash,
    savedVariance: rec?.variance,
    prevClosing: prevClosing, prevCounted: prevCounted,
    entries: entries,
  );
}

/// Bill ids the day's cash-book rows name that the day's sales do not.
List<String> billIdsToCheck(
    List<Map<String, dynamic>> saleRows, List<Map<String, dynamic>> sales) {
  final have = {for (final s in sales) '${s['id']}'};
  return {
    for (final r in saleRows)
      if ('${r['ref_id'] ?? ''}'.isNotEmpty && !have.contains('${r['ref_id']}'))
        '${r['ref_id']}',
  }.toList();
}

/// No method on a row reads as cash, as on the web.
bool _isCash(dynamic method) {
  final m = (method ?? '').toString().toUpperCase();
  return m.isEmpty || m == 'CASH';
}

double _amount(dynamic v) =>
    v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;
