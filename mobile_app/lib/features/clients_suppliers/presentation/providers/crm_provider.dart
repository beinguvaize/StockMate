import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:mobile_app/features/clients_suppliers/data/supplier_owed.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart' show OrderingTerm;
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/supplier.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

// Cache-first clients provider.
// Tries Supabase first; on any network / server failure falls back to the
// local Drift cache (populated by SyncService.pullSync()). UI stays usable
// offline as long as a previous online session warmed the cache.
/// The order the server gave (`order by name`): case-insensitive, then exact.
int compareClientNames(Client a, Client b) {
  final x = (a.name ?? '').toLowerCase(), y = (b.name ?? '').toLowerCase();
  final c = x.compareTo(y);
  return c != 0 ? c : (a.name ?? '').compareTo(b.name ?? '');
}

final clientsProvider = FutureProvider<List<Client>>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];

  try {
    final held = await ref
        .read(deltaSyncProvider)
        .listOrNull(ctx.tenantId, DeltaSpec.clients);
    if (held != null) {
      return held.map(Client.fromJson).toList()..sort(compareClientNames);
    }
    final response = await supabase
        .from('clients')
        .select().isFilter('deleted_at', null)
        .eq('tenant_id', ctx.tenantId)
        .order('name', ascending: true);
    SyncMeter.count((response as List).length);
    return response.map((data) => Client.fromJson(data)).toList();
  } catch (e) {
    debugPrint('[clientsProvider] online failed, using Drift cache: $e');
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
  }
});

final suppliersProvider = FutureProvider<List<Supplier>>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];

  try {
    final response = await supabase
        .from('suppliers')
        .select().isFilter('deleted_at', null)
        .eq('tenant_id', ctx.tenantId)
        .order('name', ascending: true);
    return (response as List).map((data) => Supplier.fromJson(data)).toList();
  } catch (e) {
    debugPrint('[suppliersProvider] online failed, using Drift cache: $e');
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
  }
});

/// What the shop owes each supplier: the supplier ledger's closing balance,
/// the one figure web uses everywhere (src/lib/supplierOwed.js, ported in
/// data/supplier_owed.dart). Every bill, less what was paid at it and every
/// later payment, less purchase returns, less money paid on account.
/// Purchases, returns and payments with no supplier_id are matched by the
/// supplier's name, as web does. Below 0 is money paid in advance.
///
/// It used to be `SUM(max(total - paid, 0)) - on-account payments` by
/// supplier_id only, so returns and name-only bills were missing and the
/// phone and web showed different "You owe" for the same supplier.
///
/// Returns null when it cannot be computed (offline, or a read failed).
/// Callers fall back to the stored column then: supplier_payments is not
/// cached locally, so the ledger cannot be built offline.
final supplierOutstandingProvider =
    FutureProvider<Map<String, double>?>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return null;

  Future<List<Map<String, dynamic>>> all(String table, String sel) async {
    const page = 1000;
    final out = <Map<String, dynamic>>[];
    for (var from = 0;; from += page) {
      final rows = await supabase
          .from(table)
          .select(sel)
          .eq('tenant_id', ctx.tenantId)
          .isFilter('deleted_at', null)
          .order('id')
          .range(from, from + page - 1);
      out.addAll((rows as List).cast<Map<String, dynamic>>());
      if (rows.length < page) break;
    }
    return out;
  }

  try {
    final r = await Future.wait([
      all('suppliers', 'id, name'),
      all('purchases',
          'id, bill_id, supplier_id, supplier_name, date, created_at, payment_type, total_amount, paid_amount'),
      all('purchase_returns', 'id, supplier_id, supplier_name, date, total_amount'),
      all('supplier_payments', 'id, supplier_id, supplier_name, purchase_id, date, created_at, amount'),
    ]);
    return closingBySupplier(
      [for (final s in r[0]) (id: s['id'] as String, name: s['name'] as String?)],
      purchases: r[1],
      purchaseReturns: r[2],
      supplierPayments: r[3],
    );
  } catch (e) {
    debugPrint('[supplierOutstanding] falling back to suppliers.balance: $e');
    return null;
  }
});

/// Outstanding for one supplier. Derived when available; the stored column only
/// as the offline fallback. A supplier absent from a loaded map genuinely owes
/// nothing -- do not read the column in that case, that is the stale path.
double supplierOutstanding(Supplier s, Map<String, double>? derived) =>
    derived == null ? (s.balance ?? 0) : (derived[s.id] ?? 0);

final clientPaymentsProvider = FutureProvider<List<ClientPayment>>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  try {
    final response = await supabase
        .from('client_payments')
        .select()
        .eq('tenant_id', ctx.tenantId)
        .isFilter('deleted_at', null)
        .order('created_at', ascending: false)
        .limit(500);
    return (response as List).map((d) => ClientPayment.fromJson(d as Map<String, dynamic>)).toList();
  } catch (e) {
    debugPrint('[clientPaymentsProvider] online failed, using Drift cache: $e');
    final rows = await cachedClientPayments(ref.read(databaseProvider), ctx.tenantId);
    return rows.map(ClientPayment.fromJson).toList();
  }
});

final clientPaymentsForClientProvider =
    FutureProvider.family<List<ClientPayment>, String>((ref, clientId) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  try {
    final response = await supabase
        .from('client_payments')
        .select()
        .eq('client_id', clientId)
        .eq('tenant_id', ctx.tenantId)
        .isFilter('deleted_at', null)
        .order('date', ascending: true);
    return (response as List).map((d) => ClientPayment.fromJson(d as Map<String, dynamic>)).toList();
  } catch (e) {
    debugPrint('[clientPaymentsForClient] online failed, using Drift cache: $e');
    final rows = await cachedClientPayments(
        ref.read(databaseProvider), ctx.tenantId, clientId: clientId);
    return rows.map(ClientPayment.fromJson).toList();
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
/// no client column. Returns [] on any failure so the statement falls back to
/// the single credit on the sale's date rather than rendering empty — still
/// correct whenever nothing was collected late, which is the ordinary case.
final saleReceiptsForClientProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((ref, clientId) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  final sales = await ref.watch(recentSalesProvider.future);
  final saleIds = sales
      .where((s) => s.shopId == clientId)
      .map((s) => s.id)
      .toList();
  if (saleIds.isEmpty) return [];
  try {
    final res = await supabase
        .from('account_transactions')
        .select('id, date, amount, mode, ref_type, ref_id, note')
        .eq('tenant_id', ctx.tenantId)
        .eq('ref_type', 'SALE')
        .inFilter('ref_id', saleIds);
    return (res as List).cast<Map<String, dynamic>>();
  } catch (e) {
    debugPrint('[saleReceiptsForClient] failed, statement falls back to sale dates: $e');
    return [];
  }
});

/// How old each supplier's unpaid bills are, keyed by supplier id. Null when
/// it cannot be worked out (offline, or the query failed).
final supplierAgingProvider =
    FutureProvider<Map<String, PartyAging>?>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return null;
  try {
    final bills = await supabase
        .from('purchases')
        .select('supplier_id, total_amount, paid_amount, date')
        .eq('tenant_id', ctx.tenantId)
        .isFilter('deleted_at', null)
        .limit(10000);
    return supplierAging(
        (bills as List).cast<Map<String, dynamic>>(), DateTime.now());
  } catch (e) {
    debugPrint('[supplierAging] could not load: $e');
    return null;
  }
});
