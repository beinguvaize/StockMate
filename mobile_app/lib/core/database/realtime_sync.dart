// Keeps the phone's lists fresh when another device / web user changes rows.
//
// Since 1.7.42 how is the shop's sync_mode (lib/core/sync/sync_modes.dart):
//   ten_minutes (default) / hour: NO realtime connection; a full refresh every
//     10 min / hour (±20 %), only in the foreground, one on resume after 30 s.
//   manual: no connection, no timed or resume refresh; pull-to-refresh and the
//     refresh after the user's own writes still work.
//   live (locked for now, kLiveSyncLocked): one realtime channel per tenant;
//     an INSERT/UPDATE/DELETE on a watched table starts a round (debounced),
//     with the 10 min / 60 s backstop. Kept so unlocking is a flag.
//
// Since 1.7.43 the mode still decides WHEN a round runs, and the delta sync
// (delta_sync.dart) decides WHAT it fetches: one phone_sync_probe call for
// every list and offline-cache table the phone holds, then only the changed
// rows of the tables that moved, and only the screens whose data moved are
// refreshed. An idle round is that one request.

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:mobile_app/core/database/backstop_pacer.dart';
import 'package:mobile_app/core/database/delta_sync.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/finance/presentation/providers/finance_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

/// Every screen a round can refresh.
const kAllScreens = {'sales', 'clients', 'products', 'expenses', 'telemetry'};

/// The offline cache keys (mirror_tables.dart), part of every round.
final Set<String> kMirrorKeys = {for (final m in mirrorSpecs) m.key};

/// Which screens a round has to refresh. Names, so it can be tested without
/// providers: sales, clients, products, expenses, telemetry.
@visibleForTesting
Set<String> screensToRefresh(RoundResult r, {required bool dayRolled}) {
  if (r.restored) return kAllScreens;
  final tables = r.changedTables;
  final out = tables.intersection(const {'sales', 'clients', 'products', 'expenses'});
  // The home figures (telemetry_provider.dart) read sales, expenses,
  // purchases and the day book; "today" moves at midnight even when nothing
  // was written.
  const dashboard = {'sales', 'expenses', 'purchases', 'day_book'};
  if (tables.any(dashboard.contains) || r.signalsChanged || dayRolled) {
    out.add('telemetry');
  }
  // The period totals follow the recent sales list.
  if (dayRolled) out.add('sales');
  return out;
}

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

  /// The day the last round ran in, so "today" figures refresh at midnight.
  String? _day;

  /// When the shop's sync settings were last re-read.
  DateTime? _settingsReadAt;

  /// Another phone's change of sync mode lands within this. Not every round:
  /// settings are not in the probe, and an idle round is one request.
  static const settingsEvery = Duration(minutes: 45);

  Timer? _liveDebounce;
  static const liveDebounce = Duration(seconds: 1);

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

  /// Live: a change on a watched table starts the same delta round as the
  /// timer (debounced, so a burst of events is one round).
  void _onChange(String table) {
    _liveDebounce?.cancel();
    _liveDebounce = Timer(liveDebounce, refreshAll);
  }

  void start(String tenantId) {
    if (_tenantId == tenantId) return;
    stop();
    _tenantId = tenantId;
    _day = _today();
    // Read as the shop opens (realtimeSyncProvider listens to it).
    _settingsReadAt = _clock();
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

  /// One round (the pacer's timed round, a live event). Safe to call before
  /// a tenant is started.
  void refreshAll() {
    if (_tenantId == null) return;
    unawaited(syncNow());
  }

  String _today() {
    final n = _clock();
    return '${n.year}-${n.month}-${n.day}';
  }

  /// One round: a probe for every list and offline-cache table the phone
  /// holds, then only the changed rows, then only the screens whose data
  /// moved. Returns whether it reached the server. A failed round leaves
  /// every list and the cache as they were (and every watermark where it
  /// was), is logged, and does not move "Updated ..." on the home line.
  ///
  /// [cache]: the shop just opened or the app came back; on a server with no
  /// probe this also runs the old full pull of the offline cache, as 1.7.42
  /// did at those moments.
  Future<bool> syncNow({bool cache = false}) async {
    final tenant = _tenantId;
    if (tenant == null) return false;
    final today = _today();
    final dayRolled = _day != null && _day != today;
    _day = today;
    final delta = _ref.read(deltaSyncProvider);
    delta.onRestored ??= () => _invalidate(kAllScreens);
    if (delta.unsupported) return _legacyRound(cache: cache);
    try {
      final r = await delta.sync(tenant, tables: kMirrorKeys, loaded: true, signals: true);
      if (_tenantId != tenant) return false;
      if (r.unprobed.isNotEmpty) {
        // A server whose probe does not know these tables: the old full pull
        // for them alone, and every screen re-reads.
        final legacy = _ref.read(syncServiceProvider);
        for (final k in r.unprobed) {
          final spec = DeltaSpec.byKey(k);
          if (spec != null && spec.mirror != null) await legacy.pullTable(spec.table);
        }
        _invalidate(kAllScreens);
      } else {
        _invalidate(screensToRefresh(r, dayRolled: dayRolled));
      }
      _maybeRereadSettings();
      lastRefresh.value = _clock();
      debugPrint('[sync-meter] requests=${SyncMeter.requests} rows=${SyncMeter.rows} '
          'changed=${r.changed} signals=${r.signalsChanged}');
      return true;
    } on DeltaUnsupported {
      return _legacyRound(cache: cache);
    } on DeltaNetError catch (e) {
      // Offline or the server busy: the screens keep what they show.
      debugPrint('[sync] round failed, lists unchanged: ${e.cause}');
      if (dayRolled) _invalidate(const {'telemetry', 'sales'});
      return false;
    } catch (e) {
      // The local sync store cannot be used: refresh the old way so the
      // lists are still current (each list then fetches in full).
      debugPrint('[sync] local sync store failed, full refresh instead: $e');
      return _legacyRound(cache: cache);
    }
  }

  /// 1.7.42's round: every screen re-reads in full (the lists use their old
  /// fetch when the delta sync cannot answer), plus the offline cache pull
  /// at the moments 1.7.42 ran it.
  Future<bool> _legacyRound({required bool cache}) async {
    if (cache) {
      try {
        await _ref.read(syncServiceProvider).pullSync();
      } catch (e) {
        debugPrint('[sync] cache pull failed: $e');
      }
    }
    _invalidate(kAllScreens);
    _rereadSettings();
    lastRefresh.value = _clock();
    return true;
  }

  void _maybeRereadSettings() {
    final at = _settingsReadAt;
    if (at == null || _clock().difference(at) >= settingsEvery) _rereadSettings();
  }

  void _rereadSettings() {
    _settingsReadAt = _clock();
    try {
      _ref.invalidate(shopSyncSettingsProvider);
    } catch (e) {
      debugPrint('[realtime] settings re-read error: $e');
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

  void stop() {
    _liveDebounce?.cancel();
    _liveDebounce = null;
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
    if (next == null) {
      svc.stop();
      // The next sign-in, to this shop or another, starts from a full
      // reload; the rows are kept per shop and are never read for another.
      try {
        unawaited(ref.read(deltaSyncProvider).store.forgetAll().catchError((Object e) {
          debugPrint('[realtime] forget watermarks failed: $e');
        }));
      } catch (e) {
        debugPrint('[realtime] forget watermarks failed: $e');
      }
    }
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
