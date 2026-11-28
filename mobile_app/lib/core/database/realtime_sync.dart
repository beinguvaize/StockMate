// Supabase realtime subscriptions — keeps providers fresh when another
// device / web user mutates rows. One channel per tenant; lifecycle bound
// to the tenant being resolved.
//
// On INSERT/UPDATE/DELETE for a watched table we invalidate the matching
// Riverpod provider; the provider then fetches only the changed rows
// (delta_sync.dart).
//
// The backstop: realtime can miss events (cellular networks drop the
// websocket), so a timer asks the server whether anything changed. It used
// to re-download every list every 60 s, about 5 s of database time per phone
// per minute. Now each round is one probe call, and a list is fetched (only
// its changed rows) and its screen refreshed only when the probe says it moved.
//   realtime healthy: every ~5 min      realtime down: every ~60 s
//   both jittered ±20 % so phones do not fire together
//   no rounds while the app is in the background

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/finance/presentation/providers/finance_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/settings/data/backup_status.dart';

/// How long until the next backstop round.
@visibleForTesting
Duration nextBackstopDelay({required bool realtimeHealthy, required Random random}) {
  final base = realtimeHealthy
      ? RealtimeSync.healthyInterval
      : RealtimeSync.downInterval;
  final factor = 0.8 + 0.4 * random.nextDouble();
  return Duration(milliseconds: (base.inMilliseconds * factor).round());
}

/// Whether coming back to the app should sync. [away] null: the app was
/// never in the background (only inactive: a dialog, the notification
/// shade), so no. A cold start syncs from [RealtimeSync.start], not here.
@visibleForTesting
bool shouldSyncOnResume(Duration? away) =>
    away != null && away >= RealtimeSync.resumeQuietFor;

/// Which screens a backstop round has to refresh. Names, so it can be tested
/// without providers: sales, clients, products, expenses, telemetry.
@visibleForTesting
Set<String> screensToRefresh(RoundResult r, {required bool dayRolled}) {
  if (r.restored) {
    return {'sales', 'clients', 'products', 'expenses', 'telemetry'};
  }
  final tables = r.changedTables;
  final out = tables.intersection(const {'sales', 'clients', 'products', 'expenses'});
  // The dashboard figures read sales, clients, products, expenses, purchases,
  // the day book and staff, and the signal tables; "today" moves at
  // midnight even when nothing was written.
  const dashboard = {
    'sales', 'clients', 'products', 'expenses', 'purchases', 'day_book', 'employees'
  };
  if (tables.any(dashboard.contains) || r.signalsChanged || dayRolled) {
    out.add('telemetry');
  }
  // The period totals (sales_period_summary) read sales only.
  if (dayRolled) out.add('sales');
  return out;
}

class RealtimeSync {
  RealtimeSync(this._ref, {Random? random}) : _random = random ?? Random();

  /// The PROVIDER's ref, which lives exactly as long as this object does.
  ///
  /// This used to be the WidgetRef of whichever screen called [start]. That
  /// screen is the tenant gate, and the gate is disposed whenever the app
  /// shows anything else in its place — after which every invalidation threw
  /// "Cannot use ref after the widget was disposed". The throw was caught and
  /// logged, so nothing crashed; live refresh simply stopped. And because
  /// [start] returns early for a tenant it is already running for, the gate
  /// coming back did not replace the dead ref: it stayed broken until the app
  /// was restarted.
  final Ref _ref;
  final Random _random;

  RealtimeChannel? _channel;
  String?          _tenantId;
  Timer?           _backstopTimer;
  bool             _healthy = false;
  bool             _everHealthy = false;
  bool             _paused = false;
  String?          _day;
  DateTime?        _dueAt;
  DateTime?        _pausedAt;
  Future<void>     _ready = Future.value();

  static const Duration healthyInterval = Duration(minutes: 5);
  static const Duration downInterval = Duration(seconds: 60);

  void start(String tenantId) {
    if (_tenantId == tenantId && _channel != null) return;
    stop();
    _tenantId = tenantId;
    _day = _today();
    final ref = _ref;

    // A different shop from the one this phone last synced: reload it in
    // full rather than trust watermarks from an earlier visit.
    _ready = _checkShopSwitch(tenantId);
    _ref.read(deltaSyncProvider).onRestored = _legacyRefresh;

    final channel = supabase.channel('tenant-realtime-$tenantId');

    void on(String table, void Function() onChange) {
      channel.onPostgresChanges(
        event: PostgresChangeEvent.all,
        schema: 'public',
        table: table,
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'tenant_id',
          value: tenantId,
        ),
        callback: (payload) {
          debugPrint('[realtime] $table ${payload.eventType.name}');
          try { onChange(); } catch (e) { debugPrint('[realtime] invalidate error: $e'); }
        },
      );
    }

    on('sales', () {
      ref.invalidate(recentSalesProvider);
      ref.invalidate(telemetryProvider);
    });
    on('invoices', () {
      // invoicesProvider lives inside invoices_screen.dart — invalidate via name lookup
      // but it's a top-level provider so we use it directly when known.
      // Best-effort: invalidate the telemetry which reads invoices indirectly.
      ref.invalidate(telemetryProvider);
    });
    on('products', () {
      ref.invalidate(productsProvider);
    });
    on('clients', () {
      ref.invalidate(clientsProvider);
    });
    on('expenses', () {
      ref.invalidate(expensesProvider);
      ref.invalidate(telemetryProvider);
    });
    on('purchases', () {
      ref.invalidate(telemetryProvider);
    });

    channel.subscribe((status, error) {
      debugPrint('[realtime] channel status=$status error=$error');
      final was = _healthy;
      _healthy = status == RealtimeSubscribeStatus.subscribed;
      if (_healthy == was) return;
      if (_healthy && _everHealthy) {
        // Back after a drop: events in the gap were missed. Catch up now.
        unawaited(backstop());
      }
      _everHealthy = _everHealthy || _healthy;
      _schedule(onlyIfSooner: true); // the interval depends on the channel's health
    });

    _channel = channel;
    _schedule();
  }

  Future<void> _checkShopSwitch(String tenantId) async {
    try {
      final store = _ref.read(deltaSyncProvider).store;
      final last = await store.activeTenant();
      if (last == tenantId) return;
      await store.setActiveTenant(tenantId);
      // last == null: first start since sign-in or this update; nothing held
      // can be stale, the providers are loading in full already.
      if (last != null) {
        await store.forgetTenant(tenantId);
        _legacyRefresh();
      }
    } catch (e) {
      debugPrint('[realtime] shop switch check failed: $e');
    }
  }

  /// [onlyIfSooner]: a health change only ever brings the round forward, so
  /// a flapping channel cannot keep pushing it back.
  void _schedule({bool onlyIfSooner = false}) {
    if (_paused || _tenantId == null) {
      _backstopTimer?.cancel();
      _backstopTimer = null;
      return;
    }
    final d = nextBackstopDelay(realtimeHealthy: _healthy, random: _random);
    final due = DateTime.now().add(d);
    if (onlyIfSooner && _backstopTimer != null && _dueAt != null && !due.isBefore(_dueAt!)) {
      return;
    }
    _backstopTimer?.cancel();
    _dueAt = due;
    _backstopTimer = Timer(d, () async {
      _backstopTimer = null;
      await backstop();
      _schedule();
    });
  }

  static String _today() {
    final n = DateTime.now();
    return '${n.year}-${n.month}-${n.day}';
  }

  /// One round: ask the server what changed, fetch only that, refresh only
  /// the screens that show it.
  Future<void> backstop() async {
    final tenant = _tenantId;
    if (tenant == null || _paused) return;
    final today = _today();
    final dayRolled = _day != today;
    _day = today;
    final delta = _ref.read(deltaSyncProvider);
    if (delta.unsupported) {
      _legacyRefresh();
      return;
    }
    try {
      final r = await delta.sync(tenant, signals: true);
      if (_tenantId != tenant) return;
      _invalidate(screensToRefresh(r, dayRolled: dayRolled));
      debugPrint('[sync-meter] requests=${SyncMeter.requests} rows=${SyncMeter.rows} '
          'changed=${r.changed} signals=${r.signalsChanged}');
    } on DeltaUnsupported {
      _legacyRefresh();
    } catch (e) {
      // Offline or the server busy: the screens keep what they show.
      debugPrint('[realtime] backstop failed: $e');
      if (dayRolled) _invalidate(const {'telemetry', 'sales'});
    }
  }

  void _invalidate(Set<String> screens) {
    try {
      if (screens.contains('sales')) _ref.invalidate(recentSalesProvider);
      if (screens.contains('clients')) _ref.invalidate(clientsProvider);
      if (screens.contains('products')) _ref.invalidate(productsProvider);
      if (screens.contains('expenses')) _ref.invalidate(expensesProvider);
      if (screens.contains('telemetry')) _ref.invalidate(telemetryProvider);
    } catch (e) {
      debugPrint('[realtime] invalidate error: $e');
    }
  }

  /// A server with no phone_sync_probe: the old behaviour (every screen
  /// refetches), at the new, slower cadence.
  void _legacyRefresh() =>
      _invalidate(const {'sales', 'clients', 'products', 'expenses', 'telemetry'});

  /// Away for less than this: coming back does nothing.
  static const Duration resumeQuietFor = Duration(seconds: 30);

  /// Coming back to the app. Away less than [resumeQuietFor]: nothing is
  /// fetched. Otherwise one probe covers the screens' lists and the 18-table
  /// offline cache, and only what moved is fetched. Returns whether it synced.
  bool resume() {
    final pausedAt = _pausedAt;
    _pausedAt = null;
    _paused = false;
    if (_tenantId == null) return false;
    _schedule();
    if (!shouldSyncOnResume(pausedAt == null ? null : DateTime.now().difference(pausedAt))) {
      return false;
    }
    unawaited(syncOfflineCache());
    // The backup notice rides the same pacing: one re-read per real resume,
    // never on its own timer. A server without backup_status answers null.
    try {
      _ref.invalidate(backupStatusProvider);
    } catch (_) {}
    return true;
  }

  /// The offline cache (mirror_tables.dart) and every loaded list, in one
  /// round. Replaces the old 18-table full pullSync; falls back to it, per
  /// table, on a server whose probe cannot answer.
  Future<void> syncOfflineCache() async {
    // A shop switch forgets its watermarks first, so this round is full.
    await _ready;
    final tenant = _tenantId;
    if (tenant == null) return;
    final today = _today();
    final dayRolled = _day != today;
    _day = today;
    final delta = _ref.read(deltaSyncProvider);
    final legacy = _ref.read(syncServiceProvider);
    if (delta.unsupported) {
      await legacy.pullSync();
      _legacyRefresh();
      return;
    }
    try {
      final r = await delta.sync(tenant,
          tables: {for (final m in mirrorSpecs) m.key}, loaded: true, signals: true);
      if (_tenantId != tenant) return;
      for (final k in r.unprobed) {
        await legacy.pullTable(DeltaSpec.byKey(k)!.table);
      }
      _invalidate(r.unprobed.isEmpty
          ? screensToRefresh(r, dayRolled: dayRolled)
          : const {'sales', 'clients', 'products', 'expenses', 'telemetry'});
      debugPrint('[sync-meter] resume requests=${SyncMeter.requests} rows=${SyncMeter.rows} '
          'changed=${r.changed} unprobed=${r.unprobed}');
    } on DeltaUnsupported {
      await legacy.pullSync();
      _legacyRefresh();
    } catch (e) {
      // Offline: the cache keeps what it holds; the outbox is untouched.
      debugPrint('[realtime] resume sync failed: $e');
    }
  }

  /// Pull-to-refresh: reload every list in full.
  void fullReload() {
    final tenant = _tenantId;
    if (tenant == null) return;
    _ref.read(deltaSyncProvider).requestFull(tenant);
    _legacyRefresh();
    unawaited(syncOfflineCache());
  }

  /// The app went to the background: no rounds until it comes back.
  void pause() {
    _paused = true;
    _pausedAt ??= DateTime.now();
    _backstopTimer?.cancel();
    _backstopTimer = null;
  }

  void stop() {
    _backstopTimer?.cancel();
    _backstopTimer = null;
    if (_channel != null) {
      supabase.removeChannel(_channel!);
      _channel = null;
    }
    _tenantId = null;
    _healthy = false;
    _everHealthy = false;
  }
}

/// Provider exposing a single long-lived RealtimeSync instance.
final realtimeSyncProvider = Provider<RealtimeSync>((ref) {
  final svc = RealtimeSync(ref);
  // Signing out ends the subscription. Nothing did before, so the channel for
  // the shop just left stayed open with its 60s timer running; and a sign-in
  // to the same shop then found it "already running" and never restarted it.
  ref.listen<String?>(userIdProvider, (previous, next) {
    if (next == null) {
      svc.stop();
      // The next sign-in starts from a full reload.
      unawaited(ref.read(deltaSyncProvider).store.forgetAll().catchError((Object e) {
        debugPrint('[realtime] forget watermarks failed: $e');
      }));
    }
  });
  ref.onDispose(svc.stop);
  return svc;
});
