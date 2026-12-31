import 'dart:async';

import 'package:mobile_app/core/update/distribution.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/offline_reads.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart' show ProfileSource, kRegistrationPending, registrationKnown;
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:mobile_app/features/logistics/data/models/route.dart';
import 'package:mobile_app/features/logistics/data/models/route_stop.dart';
import 'package:mobile_app/features/logistics/data/models/van_stock.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;

/// What New sale and the slip need of the profile.
const _saleColumns =
    'currencySymbol, name, address, phone, country, upi_id, bank_name, account_no, ifsc_code, tax_mode, bill_settings, gst_no, state, state_code';

// ── Tenant business profile (currency symbol, etc.) ──────────────────────────
/// Reads the row New sale and the slip use; its own provider so a test can
/// stand in.
final saleProfileReaderProvider =
    Provider<Future<Map<String, dynamic>?> Function(String tenantId)>((_) => (tenantId) => supabase
        .from('business_profile')
        // tax_mode + bill_settings are required by the checkout sheet so it
        // can back tax out of the price on INCLUSIVE tenants. They were
        // missing from this select, so _taxMode always fell back to
        // EXCLUSIVE and an INCLUSIVE tenant's checkout added tax on top of
        // a price that already contained it.
        // address + phone: the slip printed offline is built from this copy.
        .select(_saleColumns)
        .eq('tenant_id', tenantId)
        .maybeSingle()
        .timeout(const Duration(seconds: 8)));

/// The current shop's profile. The value carries its `tenant_id` and is never
/// another shop's: a provider keeps its previous value while it loads and after
/// it fails, and New sale takes the GST mode from that value.
final tenantProfileProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  var live = true;
  ref.onDispose(() => live = false);
  void dropOther(String? tenantId) {
    final held = ref.state.valueOrNull;
    if (held == null || held['tenant_id'] == tenantId) return;
    ref.state = const AsyncData(null);
    ref.state = const AsyncLoading();
  }

  // Before anything can read it, when the shop is already known.
  final now = ref.read(tenantContextProvider);
  if (!now.isLoading) dropOther(now.valueOrNull?.tenantId);

  // The shop comes from the verified tenant context (public.users). It used
  // to be read from user_metadata only, which most accounts do not carry: for
  // them the profile came back null, so checkout lost the shop's tax mode
  // (an INCLUSIVE shop was taxed again on top) and its UPI ID (no QR, and the
  // UPI bill was then voided as "not received").
  final ctx = await ref.watch(tenantContextProvider.future);
  final tenantId = ctx?.tenantId ??
      (supabase.auth.currentSession?.user.userMetadata?['tenant_id'] as String?);
  dropOther(tenantId);
  if (tenantId == null) return null;

  // A read goes on after the shop changed or a newer read began. From then on
  // it writes nothing: its shop, or its GST mode, is no longer the right one.
  // Asked again after every wait.
  bool current() =>
      live && ref.container.read(tenantContextProvider).valueOrNull?.tenantId == ctx?.tenantId;

  Map<String, dynamic> named(Map<String, dynamic> row) =>
      // Mirror `name` into `businessName` so existing call sites that read
      // either key keep working — the source-of-truth column on the table
      // is `name`; older code still reads `businessName`.
      {...row, 'tenant_id': tenantId, 'businessName': row['name']};
  // Gives New sale [row] now, with the read still marked as running and the
  // registration type as not yet read.
  void handOver(Map<String, dynamic> row, ProfileSource from) {
    ref.state = AsyncData({...named(row), kRegistrationPending: from});
    ref.state = const AsyncLoading();
  }

  final memory = ref.read(profileMemoryProvider);
  // New sale never waits for the server when this phone has a copy: the read
  // runs behind it, and what the server says takes its place.
  final earlier = ref.state.valueOrNull;
  Map<String, dynamic>? saved;
  if (earlier == null) {
    saved = await OfflineContextCache.loadBusinessProfile(tenantId);
    if (!current()) return null;
    if (saved != null) handOver({...saved}..remove('gst_registration_type'), ProfileSource.phone);
  }
  // A row the server sent with a save goes on top of what this phone has. With
  // no GST mode in either, New sale's row is read.
  final held = earlier ?? saved;
  var given = memory.takeGiven(tenantId, ProfileCopy.sale);
  if (held == null && given?.row.containsKey('tax_mode') == false) given = null;
  final started = given?.startedAt ?? memory.startRead(tenantId);
  // With no copy a slow read is not left unsaid.
  final slow = Timer(const Duration(seconds: 3), () {
    if (current() && ref.state.valueOrNull == null) memory.noProfile(tenantId);
  });
  ref.onDispose(slow.cancel);
  try {
    final read = given == null
        ? await ref.read(saleProfileReaderProvider)(tenantId)
        // Only what New sale keeps: this copy is saved on the phone.
        : {
            for (final c in _saleColumns.split(', '))
              if (given.row.containsKey(c)) c: given.row[c] else if (held?.containsKey(c) ?? false) c: held![c],
          };
    slow.cancel();
    if (!current()) return null;
    final row = read == null ? null : memory.withConfirmed(tenantId, read, started);
    // The GST mode is here: New sale has it before the second read below. A
    // registration type this app already read stays on show until then.
    if (row != null) {
      handOver({
        ...row,
        if (earlier != null && registrationKnown(earlier))
          'gst_registration_type': earlier['gst_registration_type'],
      }, ProfileSource.server);
    }
    // A row without the GST mode says nothing about it.
    if (given?.row.containsKey('tax_mode') ?? true) memory.readOk(tenantId, ProfileCopy.sale, started);
    if (row == null) {
      // The server has no profile for this shop: New sale has no mode either.
      memory.noProfile(tenantId);
      return null;
    }
    const typeColumn = 'gst_registration_type';
    final Map<String, dynamic> type;
    if (given != null && given.row.containsKey(typeColumn)) {
      type = {typeColumn: ?given.row[typeColumn]};
    } else if (given != null && earlier?[typeColumn] != null) {
      type = {typeColumn: earlier![typeColumn]};
    } else {
      type = await ref.read(registrationTypeReaderProvider)(tenantId);
    }
    if (!current()) return null;
    // Again: a save may have been confirmed during that wait.
    final whole = memory.withConfirmed(tenantId, {...row, ...type}, started);
    await OfflineContextCache.saveBusinessProfile(tenantId, whole);
    return named(whole);
  } catch (e) {
    slow.cancel();
    // Offline: the checkout still needs tax_mode and the UPI id. Without this
    // an INCLUSIVE shop's offline checkout added tax on top of the price.
    final cached = await OfflineContextCache.loadBusinessProfile(tenantId);
    if (!current()) return null;
    unawaited(memory.readFailed(tenantId, ProfileCopy.sale,
        nothing: cached == null && ref.state.valueOrNull == null));
    if (cached == null) rethrow;
    debugPrint('[tenantProfileProvider] offline, using cached profile: $e');
    return named(cached);
  }
});

/// The whole profile, for a caller that needs the registration type too:
/// waits past what New sale is given early.
Future<Map<String, dynamic>?> wholeTenantProfile(WidgetRef ref) async {
  var p = await ref.read(tenantProfileProvider.future);
  while (p?[kRegistrationPending] != null) {
    p = await ref.read(tenantProfileProvider.future);
  }
  return p;
}

/// Reads the registration type; its own provider so a test can stand in.
final registrationTypeReaderProvider =
    Provider<Future<Map<String, dynamic>> Function(String tenantId)>((_) => _registrationType);

/// business_profile.gst_registration_type (REGULAR / COMPOSITION /
/// UNREGISTERED), read on its own: the column arrives with 20270162 and is
/// missing before it, which must not break the profile. Empty when missing
/// or unset; PurchaseGstShop.fromProfile then falls back to tax mode and
/// GSTIN, as the server does.
Future<Map<String, dynamic>> _registrationType(String tenantId) async {
  try {
    final r = await supabase
        .from('business_profile')
        .select('gst_registration_type')
        .eq('tenant_id', tenantId)
        .maybeSingle()
        .timeout(const Duration(seconds: 8));
    final v = r?['gst_registration_type'];
    return v == null ? const {} : {'gst_registration_type': v};
  } catch (e) {
    debugPrint('[tenantProfileProvider] no registration type: $e');
    return const {};
  }
}

/// Convenience: just the currency symbol, falls back to empty string.
final currencySymbolProvider = Provider<AsyncValue<String>>((ref) {
  return ref.watch(tenantProfileProvider).whenData(
    (profile) => (profile?['currencySymbol'] as String?) ?? '',
  );
});

// ── Current driver's employee id ─────────────────────────────────────────────
// Routes are dispatched with the driver's EMPLOYEE id, but the app logs in as
// an auth USER. employees.user_id links the two — resolve it here.
final driverEmployeeIdProvider = FutureProvider<String?>((ref) async {
  final userId = supabase.auth.currentUser?.id;
  if (userId == null) return null;
  try {
    final row = await supabase
        .from('employees')
        .select('id').isFilter('deleted_at', null)
        .eq('user_id', userId)
        .maybeSingle();
    return row?['id']?.toString();
  } catch (e) {
    // Returning null here reads as "this user is not a driver", which hides the
    // route entirely. A driver with no signal is the normal case, not the edge.
    debugPrint('[driverEmployeeId] online failed, using Drift cache: $e');
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) return null;
      final rows = await cachedEmployees(ref.read(databaseProvider), ctx.tenantId);
      final me = rows.where((e) => e['user_id'] == userId);
      return me.isEmpty ? null : me.first['id']?.toString();
    } catch (_) {
      return null;
    }
  }
});

// ── Active route for the logged-in driver ────────────────────────────────────
// Streams all routes, filters client-side for ACTIVE or IN_TRANSIT belonging
// to the current driver. A route's driverId may be the auth user id OR the
// linked employee id — match against both.
final activeRouteProvider = StreamProvider<LogisticRoute?>((ref) {
  final userId = supabase.auth.currentUser?.id;
  if (userId == null) return Stream.value(null);

  final empId = ref.watch(driverEmployeeIdProvider).asData?.value;
  final driverIds = <String>{userId, if (empId != null) empId};

  const activeStatuses = {'ACTIVE', 'IN_TRANSIT'};

  return supabase
      .from('routes')
      .stream(primaryKey: ['id'])
      .map((rows) {
        final match = rows.where((r) {
          final status = (r['status'] as String?)?.toUpperCase() ?? '';
          final driverId = (r['driver_id'] ?? r['driverId'])?.toString();
          return activeStatuses.contains(status) && driverIds.contains(driverId);
        }).toList();
        if (match.isEmpty) return null;
        return LogisticRoute.fromJson(match.first);
      });
});

// ── Route stops for active route ─────────────────────────────────────────────
final routeStopsProvider = StreamProvider.family<List<RouteStop>, String>((ref, routeId) async* {
  // Cache first, then live. A stream that never connects simply never emits, so
  // without this the driver stares at a spinner instead of the stops they were
  // given before losing signal.
  try {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx != null) {
      final cached = await cachedRouteStops(
          ref.read(databaseProvider), ctx.tenantId, routeId: routeId);
      if (cached.isNotEmpty) yield cached.map(RouteStop.fromJson).toList();
    }
  } catch (e) {
    debugPrint('[routeStops] cache preload failed: $e');
  }

  yield* supabase
      .from('route_stops')
      .stream(primaryKey: ['id'])
      .eq('route_id', routeId)
      .order('sequence')
      .map((rows) => rows.map(RouteStop.fromJson).toList());
});

/// Van stock when this phone knows of no stock location for the vehicle: the
/// same empty list on screen, told apart (by identity) in what a scan says.
final noVanSaved = <VanStockItem>[];

// ── Van stock for active route's vehicle ─────────────────────────────────────
// StreamProvider: live-updates whenever inventory_balances change so VanSaleScreen
// always shows fresh quantities after a sale without needing a manual refresh.
final vanStockProvider = StreamProvider.family<List<VanStockItem>, String>((ref, vehicleId) async* {
  // 1. Resolve the inventory_location id for this vehicle (one-time lookup).
  // This await is what breaks the whole stream offline — it throws before a
  // single item is yielded, so the van shows nothing rather than last-known stock.
  String? locationId;
  try {
    final locRes = await supabase
        .from('inventory_locations')
        .select('id').isFilter('deleted_at', null)
        .eq('type', 'VEHICLE')
        .eq('reference_id', vehicleId)
        .maybeSingle();
    locationId = locRes?['id'] as String?;
  } catch (e) {
    debugPrint('[vanStock] location lookup failed, using Drift cache: $e');
  }

  if (locationId == null) {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) { yield []; return; }
    final locs = await cachedInventoryLocations(
        ref.read(databaseProvider), ctx.tenantId, type: 'VEHICLE');
    final match = locs.where((l) => l['reference_id'] == vehicleId);
    if (match.isEmpty) { yield noVanSaved; return; }
    locationId = match.first['id'] as String;
    final locId = locationId;

    // Serve last-known van stock from the cache, then still try the live stream
    // below in case the connection comes back mid-route.
    final balances = await cachedInventoryBalances(
        ref.read(databaseProvider), ctx.tenantId, locationId: locationId);
    final withStock =
        balances.where((r) => ((r['quantity'] as num?)?.toDouble() ?? 0) > 0).toList();
    // Saved, and all of it at 0: an empty van, not one still loading.
    if (balances.isNotEmpty && withStock.isEmpty) yield [];
    if (withStock.isNotEmpty) {
      final db = ref.read(databaseProvider);
      final prods = await db.select(db.products).get();
      final byId = {for (final p in prods) p.id: p};
      yield withStock.map((r) {
        final pid = r['product_id'] as String;
        return VanStockItem(
          productId:    pid,
          productName:  byId[pid]?.name ?? pid,
          quantity:     (r['quantity'] as num?)?.toDouble() ?? 0,
          sellingPrice: byId[pid]?.sellingPrice ?? 0,
          locationId:   locId,
        );
      }).toList()
        ..sort((a, b) => a.productName.compareTo(b.productName));
    }
  }

  // 2. Stream inventory_balances for this location; re-fetch products on every change
  final liveLocationId = locationId;
  await for (final rows in supabase
      .from('inventory_balances')
      .stream(primaryKey: ['product_id', 'location_id'])
      .eq('location_id', liveLocationId)) {

    final withStock = (rows).where((r) => ((r['quantity'] as num?)?.toDouble() ?? 0) > 0).toList();
    if (withStock.isEmpty) { yield []; continue; }

    // Fetch product details in one round-trip
    final productIds = withStock.map((r) => r['product_id'] as String).toList();
    final prodRes = await supabase
        .from('products')
        .select('id, name, "sellingPrice"').isFilter('deleted_at', null)
        .inFilter('id', productIds);

    final prodMap = <String, Map<String, dynamic>>{
      for (final p in prodRes as List) (p['id'] as String): p as Map<String, dynamic>,
    };

    yield withStock.map((r) {
      final prod = prodMap[r['product_id'] as String];
      return VanStockItem(
        productId:    r['product_id'] as String,
        productName:  prod?['name'] as String? ?? r['product_id'] as String,
        quantity:     (r['quantity'] as num?)?.toDouble() ?? 0,
        sellingPrice: (prod?['sellingPrice'] as num?)?.toDouble() ?? 0,
        locationId:   liveLocationId,
      );
    }).toList()
      ..sort((a, b) => a.productName.compareTo(b.productName));
  }
});

// ── Update a stop status ──────────────────────────────────────────────────────
Future<void> updateStopStatus(
  String stopId,
  String status, {
  double? cashCollected,
  String? notes,
  String? tenantId,
}) async {
  final updates = <String, dynamic>{
    'status':     status,
    'visited_at': DateTime.now().toIso8601String(),
    if (cashCollected != null) 'cash_collected': cashCollected,
    if (notes != null) 'notes': notes,
  };
  await supabase.from('route_stops').update(updates).eq('id', stopId);

  // Mirror to invoice delivery_status
  final stop = await supabase
      .from('route_stops')
      .select('invoice_id')
      .eq('id', stopId)
      .maybeSingle();

  final invId = stop?['invoice_id'] as String?;
  if (invId != null) {
    final invStatus = status == 'DELIVERED'
        ? 'DELIVERED'
        : status == 'NO_SALE'
            ? 'PENDING'
            : 'IN_TRANSIT';
    await supabase.from('invoices').update({'delivery_status': invStatus}).eq('id', invId);
  }
}

// ── Van sale — calls process_sale with van's location_id ─────────────────────
/// [saleId] is made once per van bill by the screen (ActionId('VAN')) and
/// resent unchanged on a retry: process_sale treats an id it already has as
/// this same sale landing again, so a retry after a lost reply is not a
/// second sale.
Future<({bool success, String? error})> placeVanSale({
  required String saleId,
  required String userId,
  required String tenantId,
  required String vehicleId,
  required String? clientId,
  required List<Map<String, dynamic>> items,  // [{id, name, quantity}]
  required double totalAmount,
  required String paymentMethod,
  String? routeId,
}) async {
  // Resolve van inventory location
  final locRes = await supabase
      .from('inventory_locations')
      .select('id').isFilter('deleted_at', null)
      .eq('type', 'VEHICLE')
      .eq('reference_id', vehicleId)
      .maybeSingle();

  if (locRes == null) {
    return (success: false, error: 'Van inventory location not found');
  }
  final locationId = locRes['id'] as String;

  try {
    await supabase.rpc('process_sale', params: {
      'p_id':             saleId,
      'p_shop_id':        clientId,
      'p_items':          items,
      'p_total_amount':   totalAmount,
      'p_payment_method': paymentMethod,
      'p_payment_status': paymentMethod == 'CREDIT' ? 'PENDING' : 'PAID',
      'p_date':           todayIst(),
      'p_user_id':        userId,
      'p_location_id':    locationId,
      'p_tenant_id':      tenantId,
      'p_route_id':       routeId,
      'p_source_app':     'VAN',
    });

    // Record the tender, matching the POS path in add_sale_screen.dart. Van
    // sales went through process_sale only, so amount_received was never
    // written for them — leaving cash reporting to infer collection from
    // payment status. A credit sale hands over nothing at the van; anything
    // else is settled on the spot.
    final tendered = paymentMethod == 'CREDIT' ? 0.0 : totalAmount;
    try {
      await supabase.from('sales')
          .update({'amount_received': tendered}).eq('id', saleId);
    } catch (e) {
      // Non-fatal: the sale is already recorded. Logged, never swallowed —
      // a silent failure here is how the column stayed empty in the first place.
      debugPrint('[VAN SALE] amount_received save failed: $e');
    }

    return (success: true, error: null);
  } catch (e) {
    return (success: false, error: withoutUpgradeAsk(e.toString()));
  }
}
