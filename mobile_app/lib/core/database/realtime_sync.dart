// Keeps the phone's lists fresh when another device / web user changes rows.
//
// Since 1.7.42 how is the shop's sync_mode (lib/core/sync/sync_modes.dart):
//   ten_minutes (default) / hour: NO realtime connection; a full refresh every
//     10 min / hour (±20 %), only in the foreground, one on resume after 30 s.
//   manual: no connection, no timed or resume refresh; pull-to-refresh and the
//     refresh after the user's own writes still work.
//   live (locked for now, kLiveSyncLocked): one realtime channel per tenant;
//     on INSERT/UPDATE/DELETE for a watched table the matching provider is
//     invalidated, with the 10 min / 60 s backstop. Kept so unlocking is a flag.

import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:mobile_app/core/database/backstop_pacer.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/finance/presentation/providers/finance_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';

/// Opens and closes the realtime channel. The default talks to Supabase;
/// tests count calls on a fake to prove no connection is opened.
abstract class RealtimeConnector {
  /// Subscribe to [tables] for [tenantId]. [onChange] gets the table name;
  /// [onStatus] whether the channel is subscribed.
  Object open(String tenantId, List<String> tables,
      void Function(String table) onChange, void Function(bool healthy) onStatus);
  void close(Object handle);
}

class SupabaseRealtimeConnector implements RealtimeConnector {
  const SupabaseRealtimeConnector();

  @override
  Object open(String tenantId, List<String> tables,
      void Function(String table) onChange, void Function(bool healthy) onStatus) {
    final channel = supabase.channel('tenant-realtime-$tenantId');
    for (final table in tables) {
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
          onChange(table);
        },
      );
    }
    channel.subscribe((status, error) {
      debugPrint('[realtime] channel status=$status error=$error');
      onStatus(status == RealtimeSubscribeStatus.subscribed);
    });
    return channel;
  }

  @override
  void close(Object handle) => supabase.removeChannel(handle as RealtimeChannel);
}

final realtimeConnectorProvider =
    Provider<RealtimeConnector>((ref) => const SupabaseRealtimeConnector());

class RealtimeSync {
  RealtimeSync(this._ref,
      {RealtimeConnector? connector,
      Random? random,
      DateTime Function()? now,
      this.liveLocked = kLiveSyncLocked,
      void Function()? onRound})
      : _connector = connector ?? const SupabaseRealtimeConnector(),
        _clock = now ?? DateTime.now {
    // [onRound]: tests count rounds instead of re-reading real providers.
    _pacer = BackstopPacer(
        onTick: onRound ?? refreshAll,
        random: random,
        now: now,
        plan: pacingPlanFor(_mode));
  }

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
  final RealtimeConnector _connector;
  final DateTime Function() _clock;

  /// When this phone last brought in the lists (start, a timed round, a
  /// resume refresh, pull-to-refresh). The home line reads it.
  final ValueNotifier<DateTime?> lastRefresh = ValueNotifier<DateTime?>(null);

  /// Live updates locked (the shipped value): a Live mode runs as
  /// ten_minutes. Tests pass false to cover the live path.
  final bool liveLocked;

  Object?  _channel;
  String?  _tenantId;
  SyncMode _mode = effectiveSyncMode(kDefaultSyncMode);

  /// The safety-net refresh (backstop_pacer.dart), paced by the sync mode.
  late final BackstopPacer _pacer;

  SyncMode get mode => _mode;
  bool get hasRealtimeConnection => _channel != null;
  BackstopPacer get pacer => _pacer;

  /// When the lists were last refreshed by this pacer (or pull-to-refresh
  /// reported through [noteRefreshed]).
  DateTime? get lastRefreshAt => _pacer.lastRoundAt;
  DateTime? get nextRefreshAt => _pacer.nextRoundAt;

  static const watchedTables = [
    'sales', 'invoices', 'products', 'clients', 'expenses', 'purchases'
  ];

  void _onChange(String table) {
    final ref = _ref;
    try {
      switch (table) {
        case 'sales':
          ref.invalidate(recentSalesProvider);
          ref.invalidate(telemetryProvider);
        case 'invoices':
        case 'purchases':
          ref.invalidate(telemetryProvider);
        case 'products':
          ref.invalidate(productsProvider);
        case 'clients':
          ref.invalidate(clientsProvider);
        case 'expenses':
          ref.invalidate(expensesProvider);
          ref.invalidate(telemetryProvider);
      }
    } catch (e) {
      debugPrint('[realtime] invalidate error: $e');
    }
  }

  void start(String tenantId) {
    if (_tenantId == tenantId) return;
    stop();
    _tenantId = tenantId;
    lastRefresh.value = _clock(); // the lists load as the shop opens
    _run();
  }

  void _run() {
    final tenantId = _tenantId;
    if (tenantId == null) return;
    final plan = pacingPlanFor(_mode);
    _pacer.setPlan(plan);
    // Started before subscribing so the channel's first status lands on a
    // running pacer.
    _pacer.start();
    if (!plan.realtime) return; // no live-updates connection at all
    late final Object handle;
    handle = _connector.open(tenantId, watchedTables, _onChange, (healthy) {
      // A late callback from a channel already replaced must not touch the
      // pacing of the current one.
      if (!identical(_channel, handle)) return;
      _pacer.setRealtimeHealthy(healthy);
    });
    _channel = handle;
  }

  void _closeChannel() {
    final c = _channel;
    _channel = null;
    if (c != null) _connector.close(c);
  }

  /// The shop's sync mode (already mapped: a locked Live arrives as
  /// ten_minutes). Takes effect at once.
  void applySyncMode(SyncMode mode) {
    final m = effectiveSyncMode(mode, liveLocked: liveLocked);
    if (m == _mode) return;
    _mode = m;
    if (_tenantId == null) {
      _pacer.setPlan(pacingPlanFor(m));
      return;
    }
    _closeChannel();
    _run();
  }

  /// The app left the foreground: no backstop rounds until it comes back.
  void pause() => _pacer.background();

  /// The app is back. Returns whether the caller should run its one resume
  /// refresh (away 30 s or more; never in manual mode).
  bool resume() => _pacer.foreground();

  /// A refresh the user asked for (pull-to-refresh): counts as a round.
  void noteRefreshed() {
    _pacer.noteRound();
    lastRefresh.value = _clock();
  }

  /// Force-refresh every provider the channel watches. Safe to call from
  /// pull-to-refresh handlers and app-lifecycle resume. Also re-reads the
  /// shop's sync settings, so a change made on another phone lands here.
  void refreshAll() {
    // Nothing is being watched until a tenant has been started.
    if (_tenantId == null) return;
    lastRefresh.value = _clock();
    try {
      _ref.invalidate(productsProvider);
      _ref.invalidate(clientsProvider);
      _ref.invalidate(recentSalesProvider);
      _ref.invalidate(expensesProvider);
      _ref.invalidate(telemetryProvider);
      _ref.invalidate(shopSyncSettingsProvider);
    } catch (e) {
      debugPrint('[realtime] refreshAll error: $e');
    }
  }

  void stop() {
    _pacer.stop();
    _closeChannel();
    _tenantId = null;
  }
}

/// Provider exposing a single long-lived RealtimeSync instance.
final realtimeSyncProvider = Provider<RealtimeSync>((ref) {
  final svc = RealtimeSync(ref, connector: ref.watch(realtimeConnectorProvider));
  // Signing out ends the subscription. Nothing did before, so the channel for
  // the shop just left stayed open with its 60s timer running; and a sign-in
  // to the same shop then found it "already running" and never restarted it.
  ref.listen<String?>(userIdProvider, (previous, next) {
    if (next == null) svc.stop();
  });
  // The shop's sync mode: applied as soon as it is known and whenever it
  // changes (another phone's change arrives with the next refresh).
  ref.listen<AsyncValue<ShopSyncSettings>>(shopSyncSettingsProvider, (_, next) {
    final v = next.valueOrNull;
    if (v != null) svc.applySyncMode(v.syncMode);
  }, fireImmediately: true);
  ref.onDispose(svc.stop);
  return svc;
});
