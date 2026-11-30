// The shop's sync_mode and send_bills_mode, read and cached exactly like
// 'text_style' (lib/core/utils/shop_text_style.dart): one key/value row each
// in the `settings` table, the cached copy first (offline start), then the
// server row. A failed read keeps the cached or default value.
//
// Other phones pick up a change at their next refresh (RealtimeSync.refreshAll
// invalidates [shopSyncSettingsProvider]) and on app start.
//
// Writes: the phone checks the same role matrix the web uses for Settings
// (canEdit('settings')) and refuses early with a plain reason. The server has
// the last word: its refusal is surfaced, never swallowed.

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'package:mobile_app/core/auth/feature_gate.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/backstop_pacer.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/sync_modes.dart';

export 'package:mobile_app/core/sync/sync_modes.dart';

String syncCacheKey(String tenantId, String key) => 'bl_$key:$tenantId';

/// The pacing for a sync mode. Live is only reachable when unlocked.
PacingPlan pacingPlanFor(SyncMode m) => switch (m) {
      SyncMode.live => PacingPlan.live,
      SyncMode.tenMinutes => PacingPlan.tenMinutes,
      SyncMode.hour => PacingPlan.hour,
      SyncMode.manual => PacingPlan.manual,
    };

/// Where the two rows live. The default is Supabase; tests hand in a fake.
abstract class ShopSettingsStore {
  /// key → value for the given keys (missing keys absent).
  Future<Map<String, Object?>> read(String tenantId, List<String> keys);
  Future<void> write(String tenantId, String key, String value);
}

class SupabaseShopSettingsStore implements ShopSettingsStore {
  const SupabaseShopSettingsStore();

  @override
  Future<Map<String, Object?>> read(String tenantId, List<String> keys) async {
    final rows = await supabase
        .from('settings')
        .select('key, value')
        .eq('tenant_id', tenantId)
        .inFilter('key', keys)
        .timeout(const Duration(seconds: 15));
    return {for (final r in rows as List) (r['key'] as String): r['value']};
  }

  @override
  Future<void> write(String tenantId, String key, String value) => supabase
      .from('settings')
      .upsert({'key': key, 'value': value, 'tenant_id': tenantId},
          onConflict: 'key,tenant_id')
      .timeout(const Duration(seconds: 15));
}

final shopSettingsStoreProvider =
    Provider<ShopSettingsStore>((ref) => const SupabaseShopSettingsStore());

ShopSyncSettings _fromCache(SharedPreferences prefs, String tenantId) =>
    ShopSyncSettings.fromValues(prefs.getString(syncCacheKey(tenantId, syncModeKey)),
        prefs.getString(syncCacheKey(tenantId, sendBillsModeKey)));

/// The cached value (if any), then the server's. Testable without Riverpod.
Stream<ShopSyncSettings> loadShopSyncSettings(
    String? tenantId, ShopSettingsStore store) async* {
  if (tenantId == null) {
    yield ShopSyncSettings.defaults;
    return;
  }
  SharedPreferences? prefs;
  var current = ShopSyncSettings.defaults;
  try {
    prefs = await SharedPreferences.getInstance();
    current = _fromCache(prefs, tenantId);
  } catch (e) {
    debugPrint('[syncSettings] cache read failed: $e');
  }
  yield current;
  try {
    final row = await store.read(tenantId, const [syncModeKey, sendBillsModeKey]);
    final server = ShopSyncSettings.fromValues(row[syncModeKey], row[sendBillsModeKey]);
    await prefs?.setString(
        syncCacheKey(tenantId, syncModeKey), syncModeValue(server.storedSyncMode));
    await prefs?.setString(syncCacheKey(tenantId, sendBillsModeKey),
        sendBillsModeValue(server.sendBillsMode));
    if (server != current) yield server;
  } catch (e) {
    debugPrint('[syncSettings] could not read the shop sync settings; keeping $current: $e');
  }
}

/// The open shop's settings. Cached first, then the server row.
final shopSyncSettingsProvider = StreamProvider<ShopSyncSettings>((ref) async* {
  final ctx = await ref.watch(tenantContextProvider.future);
  yield* loadShopSyncSettings(ctx?.tenantId, ref.watch(shopSettingsStoreProvider));
});

/// The settings as they stand right now (defaults until loaded).
final currentShopSyncSettingsProvider = Provider<ShopSyncSettings>(
    (ref) => ref.watch(shopSyncSettingsProvider).valueOrNull ?? ShopSyncSettings.defaults);

/// A refused settings change, with the sentence to show.
class SettingsWriteRefused implements Exception {
  const SettingsWriteRefused(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

/// Whether [ctx]'s user may change shop settings (the web's Settings rule).
bool canChangeShopSettings(TenantContext? ctx) =>
    ctx != null &&
    canEdit('settings', roles: ctx.userProfile.roles, permissions: ctx.permissions);

class ShopSyncSettingsRepository {
  ShopSyncSettingsRepository(this.store, {this.onChanged});
  final ShopSettingsStore store;

  /// Called after a successful write (re-read the provider).
  final void Function()? onChanged;

  static const kNotAllowed = 'Ask the owner to change this.';

  Future<void> setSyncMode(TenantContext? ctx, SyncMode mode) async {
    if (mode == SyncMode.live && kLiveSyncLocked) {
      throw const SettingsWriteRefused('Live is locked for now.');
    }
    return _write(ctx, syncModeKey, syncModeValue(mode));
  }

  Future<void> setSendBillsMode(TenantContext? ctx, SendBillsMode mode) =>
      _write(ctx, sendBillsModeKey, sendBillsModeValue(mode));

  Future<void> _write(TenantContext? ctx, String key, String value) async {
    if (ctx == null) throw const SettingsWriteRefused('No shop is open.');
    if (!canChangeShopSettings(ctx)) throw const SettingsWriteRefused(kNotAllowed);
    try {
      await store.write(ctx.tenantId, key, value);
    } on PostgrestException catch (e) {
      debugPrint('[syncSettings] server refused $key=$value: $e');
      final code = e.code ?? '';
      throw SettingsWriteRefused(code == '42501'
          ? 'The server did not allow this change for this shop. $kNotAllowed'
          : 'The server did not save this change: ${e.message}');
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(syncCacheKey(ctx.tenantId, key), value);
    } catch (_) {/* the server copy is the truth */}
    onChanged?.call();
  }
}

final shopSyncSettingsRepositoryProvider = Provider<ShopSyncSettingsRepository>((ref) =>
    ShopSyncSettingsRepository(ref.watch(shopSettingsStoreProvider),
        onChanged: () => ref.invalidate(shopSyncSettingsProvider)));
