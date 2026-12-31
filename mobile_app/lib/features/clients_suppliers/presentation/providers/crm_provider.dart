import 'dart:collection';
import 'package:mobile_app/core/database/sync_errors.dart' show requestNeverLeft;
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/features/reports/data/read_all_rows.dart';
import 'package:drift/drift.dart' show OrderingTerm;
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/supplier.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

/// The server's `order by name`: case-insensitive, lower case before upper
/// on a tie, no name last, then id so equal names keep a fixed order.
int compareClientRows(Map<String, dynamic> a, Map<String, dynamic> b) {
  final x = a['name'] as String?, y = b['name'] as String?;
  if (x == null || y == null) {
    if (x != y) return x == null ? 1 : -1;
  } else {
    final c = x.toLowerCase().compareTo(y.toLowerCase());
    if (c != 0) return c;
    final e = y.compareTo(x); // 'a' (97) before 'A' (65)
    if (e != 0) return e;
  }
  return '${a['id']}'.compareTo('${b['id']}');
}

// Clients: the delta sync keeps the phone's copy current, fetching only the
// clients that changed (delta_sync.dart). With no network the synced copy is
// shown; failing that the local Drift cache (populated by the offline cache
// round). Never an empty list for "could not tell" (shop_list.dart): no shop
// yet, a zero-row answer from a lapsed session, or offline with nothing
// saved all leave the last good list on screen or show the error state.
final clientsProvider = FutureProvider<List<Client>>((ref) async {
  final ctx = await requireShop(ref, 'clientsProvider');
  final delta = ref.read(deltaSyncProvider);
  List<Client> fromRows(List<Map<String, dynamic>> rows) =>
      (rows..sort(compareClientRows)).map(Client.fromJson).toList();

  return loadShopList<Client>(
    tag: 'clientsProvider',
    online: () async {
      final held = await delta.listOrNull(ctx.tenantId, DeltaSpec.clients);
      if (held != null) return fromRows(held);
      final response = await supabase
          .from('clients')
          .select().isFilter('deleted_at', null)
          .eq('tenant_id', ctx.tenantId)
          .order('name', ascending: true);
      SyncMeter.count((response as List).length);
      return response.map((data) => Client.fromJson(data)).toList();
    },
    held: () async {
      final held = await delta.heldOrNull(ctx.tenantId, DeltaSpec.clients);
      return held == null ? null : fromRows(held);
    },
    cache: () async {
      final db = ref.read(databaseProvider);
      final rows = await (db.select(db.clients)
            ..where((t) => t.tenantId.equals(ctx.tenantId))
            ..orderBy([(t) => OrderingTerm(expression: t.name)]))
          .get();
      return rows
          .map((r) => Client.fromJson({
                'id': r.id,
                'tenant_id': r.tenantId,
                'name': r.name,
                'email': r.email,
                'phone': r.phone,
                'address': r.address,
                'balance': r.balance,
                'outstanding_balance': r.outstandingBalance,
              }))
          .toList();
    },
  );
});

final suppliersProvider = FutureProvider<List<Supplier>>((ref) async {
  final ctx = await requireShop(ref, 'suppliersProvider');
  return loadShopList<Supplier>(
    tag: 'suppliersProvider',
    online: () async {
      final response = await supabase
          .from('suppliers')
          .select().isFilter('deleted_at', null)
          .eq('tenant_id', ctx.tenantId)
          .order('name', ascending: true);
      return (response as List).map((data) => Supplier.fromJson(data)).toList();
    },
    cache: () async {
      final db = ref.read(databaseProvider);
      final rows = await (db.select(db.suppliers)
            ..where((t) => t.tenantId.equals(ctx.tenantId))
            ..orderBy([(t) => OrderingTerm(expression: t.name)]))
          .get();
      return rows
          .map((r) => Supplier.fromJson({
                'id': r.id,
                'tenant_id': r.tenantId,
                'name': r.name,
                'contact_person': r.contactPerson,
                'phone': r.phone,
                'balance': r.balance,
              }))
          .toList();
    },
  );
});

/// What each supplier is still owed, derived from the bills.
///
/// `suppliers.balance` is a cached aggregate and it has drifted from the
/// transactions before: HASSAN KOUSER read Rs 36,400 against Rs 34,010 of
/// actual open bills, because a payment larger than the amount owed was clamped
/// at zero and the surplus thrown away. The web app has always derived this
/// figure from the bills; mobile reading the column is why the two surfaces
/// showed different numbers for the same supplier.
///
///   outstanding = SUM(max(total - paid, 0)) - money paid but not yet on a bill
///
/// which is the same invariant the database now maintains.
///
/// Returns null when it cannot be computed (offline, or the query failed).
/// Callers fall back to the stored column in that case -- it is the best thing
/// available without a network, and `supplier_payments` is not cached locally
/// so advances cannot be subtracted offline.
final supplierOutstandingProvider =
    FutureProvider<Map<String, double>?>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return null;

  try {
    final out = <String, double>{};

    final bills = await readAllRows(
        'purchases',
        (from, to) => supabase
            .from('purchases')
            .select('supplier_id, total_amount, paid_amount')
            .eq('tenant_id', ctx.tenantId)
            .isFilter('deleted_at', null)
            .order('id')
            .range(from, to));
    for (final row in bills) {
      final sid = row['supplier_id'] as String?;
      if (sid == null) continue;
      final due = ((row['total_amount'] as num?)?.toDouble() ?? 0) -
                  ((row['paid_amount'] as num?)?.toDouble() ?? 0);
      if (due > 0) out[sid] = (out[sid] ?? 0) + due;
    }

    // Money already paid that is not tied to a bill reduces what is owed.
    final advances = await readAllRows(
        'supplier payments',
        (from, to) => supabase
            .from('supplier_payments')
            .select('supplier_id, amount')
            .eq('tenant_id', ctx.tenantId)
            .isFilter('deleted_at', null)
            .isFilter('purchase_id', null)
            .order('id')
            .range(from, to));
    for (final row in advances) {
      final sid = row['supplier_id'] as String?;
      if (sid == null) continue;
      out[sid] = (out[sid] ?? 0) - ((row['amount'] as num?)?.toDouble() ?? 0);
    }

    return out;
  } catch (e) {
    debugPrint('[supplierOutstanding] falling back to suppliers.balance: $e');
    return StoredSupplierOwed(offline: requestNeverLeft(e));
  }
});

/// Stands for [supplierOutstandingProvider] when its read failed: the stored
/// column is used, and the screen says so.
class StoredSupplierOwed extends UnmodifiableMapView<String, double> {
  final bool offline;
  StoredSupplierOwed({required this.offline}) : super(const {});
}

/// The line to show by what is owed to suppliers; null when it was worked out.
String? supplierOwedNote(Map<String, double>? owed) => owed is StoredSupplierOwed
    ? (owed.offline
        ? 'Offline: what you owe is the last saved figure.'
        : 'Could not read all bills: what you owe is the last saved figure.')
    : null;

/// Outstanding for one supplier. Derived when available; the stored column only
/// as the offline fallback. A supplier absent from a loaded map genuinely owes
/// nothing -- do not read the column in that case, that is the stale path.
double supplierOutstanding(Supplier s, Map<String, double>? derived) =>
    derived == null || derived is StoredSupplierOwed
        ? (s.balance ?? 0)
        : (derived[s.id] ?? 0);

final clientPaymentsProvider = FutureProvider<List<ClientPayment>>((ref) async {
  final ctx = await requireShop(ref, 'clientPaymentsProvider');
  Object? failed;
  return loadShopList<ClientPayment>(
    tag: 'clientPaymentsProvider',
    online: () async {
      try {
        // To the end: the screen totals what was collected.
        final rows = await readAllRows(
            'payments received',
            (from, to) => supabase
                .from('client_payments')
                .select()
                .eq('tenant_id', ctx.tenantId)
                .isFilter('deleted_at', null)
                .order('created_at', ascending: false)
                .order('id')
                .range(from, to));
        return rows.map(ClientPayment.fromJson).toList();
      } catch (e) {
        failed = e;
        rethrow;
      }
    },
    cache: () async {
      final rows = await cachedClientPayments(ref.read(databaseProvider), ctx.tenantId);
      return PartialPayments(rows.map(ClientPayment.fromJson).toList(),
          offline: failed != null && requestNeverLeft(failed!));
    },
  );
});

/// The payments this phone holds, standing in for a read that failed: some
/// may be missing.
class PartialPayments extends UnmodifiableListView<ClientPayment> {
  final bool offline;
  PartialPayments(super.source, {this.offline = false});
}

final clientPaymentsForClientProvider =
    FutureProvider.autoDispose.family<List<ClientPayment>, String>((ref, clientId) async {
  final ctx = await requireShop(ref, 'clientPaymentsForClient');
  try {
    final rows = await readAllRows(
        'payments',
        (from, to) => supabase
            .from('client_payments')
            .select()
            .eq('client_id', clientId)
            .eq('tenant_id', ctx.tenantId)
            .isFilter('deleted_at', null)
            .order('date', ascending: true)
            .order('id')
            .range(from, to));
    return rows.map(ClientPayment.fromJson).toList();
  } on ReportReadIncomplete {
    rethrow;
  } catch (e) {
    // One client with no payments is ordinary, so an empty cache here is
    // shown as empty (the statement still lists the bills).
    debugPrint('[clientPaymentsForClient] online failed, using Drift cache: $e');
    final rows = await cachedClientPayments(
        ref.read(databaseProvider), ctx.tenantId, clientId: clientId);
    return PartialPayments(rows.map(ClientPayment.fromJson).toList());
  }
});

/// Sale ledger rows for one client's sales — one per payment event, each
/// carrying the date the money actually arrived.
///
/// The statement used to credit a sale's whole paidAmount on the BILL's date.
/// That is wrong the moment part of it was collected later: a 10 Aug bill
/// showed the full 4,960 on the 10th, though 1,185 of it was not handed over
/// until the 31st. post_sale_to_ledger writes one row per payment event, so
/// these rows decide the dates. Web does the same (ClientSettlement.jsx).
///
/// Queried by sale id because account_transactions references the SALE and has
/// no client column. A failed read is an error: the statement then credits each
/// sale on its own date and says it is not complete.
final saleReceiptsForClientProvider =
    FutureProvider.autoDispose.family<List<Map<String, dynamic>>, String>((ref, clientId) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  final sales = await ref.watch(clientSalesProvider(clientId).future);
  final saleIds = sales.map((s) => s.id).toList();
  final out = <Map<String, dynamic>>[];
  // A group of ids a request, so the address stays short.
  for (var i = 0; i < saleIds.length; i += 100) {
    final ids = saleIds.skip(i).take(100).toList();
    out.addAll(await readAllRows(
        'sale receipts',
        (from, to) => supabase
            .from('account_transactions')
            .select('id, date, direction, amount, mode, ref_type, ref_id, note')
            .eq('tenant_id', ctx.tenantId)
            .eq('ref_type', 'SALE')
            .inFilter('ref_id', ids)
            .order('date')
            .order('id')
            .range(from, to)));
  }
  return out;
});

/// How old each supplier's unpaid bills are, keyed by supplier id. Null when
/// it cannot be worked out (offline, or the query failed).
final supplierAgingProvider =
    FutureProvider<Map<String, PartyAging>?>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return null;
  try {
    final bills = await readAllRows(
        'purchases',
        (from, to) => supabase
            .from('purchases')
            .select('supplier_id, total_amount, paid_amount, date')
            .eq('tenant_id', ctx.tenantId)
            .isFilter('deleted_at', null)
            .order('id')
            .range(from, to));
    return supplierAging(bills, DateTime.now());
  } catch (e) {
    debugPrint('[supplierAging] could not load: $e');
    return null;
  }
});
