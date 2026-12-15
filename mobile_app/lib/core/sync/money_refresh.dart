// After a bill, a receipt or a client is changed or deleted on the server,
// bring every local copy that shows it up to date before the screens re-read.
//
// A bill is held twice (sales, and invoices as INV-<sale id>), in a screen
// list and in the offline cache, and a receipt changes the paid figures of
// the bills it is spread over. A screen that re-reads within a few seconds of
// the last sync round reads the phone's copy without asking the server
// (DeltaSync.freshFor), so a deleted bill would still show. One sync round
// over exactly the copies this phone already holds fixes that: deletions
// arrive as soft-deletes (deleted_at), the round drops them, and the screens
// then read the new copy.
//
// The cash book (account_transactions) is never copied to the phone: the
// statement and the Day Book read it from the server each time, so a removed
// entry cannot linger here and needs no tombstone.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

/// The synced copies a money correction can change.
const moneyCopyKeys = {
  'sales',
  'm.sales',
  'm.invoices',
  'm.client_payments',
  'clients',
  'm.clients',
};

/// Re-sync the copies this phone holds, then make the screens re-read.
/// Never throws: offline, the screens show what is held and say so.
Future<void> refreshMoneyCopies(WidgetRef ref, {String? clientId}) async {
  try {
    final ctx = ref.read(tenantContextProvider).valueOrNull;
    final delta = ref.read(deltaSyncProvider);
    if (ctx != null && !delta.unsupported) {
      final held = (await delta.store.marks(ctx.tenantId)).keys.toSet();
      final keys = moneyCopyKeys.where(held.contains).toSet();
      if (keys.isNotEmpty) {
        await delta
            .sync(ctx.tenantId, tables: keys)
            .timeout(const Duration(seconds: 12));
      }
    }
  } catch (e) {
    debugPrint('[money] re-sync after a correction failed: $e');
  }
  invalidateMoneyScreens(ref, clientId: clientId);
}

void invalidateMoneyScreens(WidgetRef ref, {String? clientId}) {
  if (clientId != null) {
    ref.invalidate(clientPaymentsForClientProvider(clientId));
    ref.invalidate(saleReceiptsForClientProvider(clientId));
    ref.invalidate(clientMoneyBackProvider(clientId));
  }
  // Returns and refunds are read from the server, never synced: re-read.
  final tenantId = ref.read(tenantContextProvider).valueOrNull?.tenantId;
  if (tenantId != null) ref.invalidate(returnRefundsProvider(tenantId));
  ref.invalidate(clientPaymentsProvider);
  ref.invalidate(recentSalesProvider);
  ref.invalidate(salesHistoryProvider);
  ref.invalidate(invoicesProvider);
  ref.invalidate(clientsProvider);
}
