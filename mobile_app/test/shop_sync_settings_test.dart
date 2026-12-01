// The shop's sync_mode / send_bills_mode: defaults, unknown values, the
// locked Live mapping, the cached copy used offline, a change picked up at
// the next refresh, and a write refused for someone who may not change shop
// settings.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class FakeStore implements ShopSettingsStore {
  final rows = <String, Object?>{};
  bool offline = false;
  Object? writeError;
  int reads = 0;
  final writes = <String>[];

  @override
  Future<Map<String, Object?>> read(String tenantId, List<String> keys) async {
    reads++;
    if (offline) throw Exception('Failed host lookup');
    return {for (final k in keys) if (rows.containsKey(k)) k: rows[k]};
  }

  @override
  Future<void> write(String tenantId, String key, String value) async {
    if (writeError != null) throw writeError!;
    writes.add('$key=$value');
    direct.add('$key=$value');
    rows[key] = value;
  }

  /// set_shop_setting: false = not on this server (production today).
  bool rpcExists = true;
  Object? rpcError;
  int rpcCalls = 0;
  final direct = <String>[];

  @override
  Future<dynamic> setViaRpc(String tenantId, String key, String value) async {
    rpcCalls++;
    if (!rpcExists) {
      throw const PostgrestException(
          message: 'Could not find the function public.set_shop_setting(p_key, p_tenant_id, p_value) in the schema cache',
          code: 'PGRST202');
    }
    if (rpcError != null) throw rpcError!;
    if (writeError != null) throw writeError!;
    writes.add('$key=$value');
    rows[key] = value;
    return {'ok': true, 'key': key, 'value': value};
  }
}

TenantContext ctxFor(List<String> roles, {Map<dynamic, dynamic>? permissions}) => TenantContext(
      userProfile: UserProfile(
          id: 'U1', email: '', name: 'A', roles: roles, tenantId: 'T1', permissions: permissions),
      tenant: const Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'ENTERPRISE', status: 'ACTIVE'),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('values', () {
    test('no value: every 10 minutes, at once', () {
      const s = ShopSyncSettings.defaults;
      expect(s.syncMode, SyncMode.tenMinutes);
      expect(s.sendBillsMode, SendBillsMode.atOnce);
      expect(ShopSyncSettings.fromValues(null, null), s);
    });

    test('unknown values fall back to the defaults', () {
      final s = ShopSyncSettings.fromValues('every_second', 'weekly');
      expect(s.syncMode, SyncMode.tenMinutes);
      expect(s.sendBillsMode, SendBillsMode.atOnce);
    });

    test('every stored value parses, and round-trips', () {
      for (final m in SyncMode.values) {
        expect(parseSyncMode(syncModeValue(m)), m);
      }
      for (final m in SendBillsMode.values) {
        expect(parseSendBillsMode(sendBillsModeValue(m)), m);
      }
      expect(parseSyncMode(' HOUR '), SyncMode.hour);
    });

    test('a stored live runs as every 10 minutes while Live is locked', () {
      final s = ShopSyncSettings.fromValues('live', null);
      expect(kLiveSyncLocked, isTrue);
      expect(s.isLiveLocked, isTrue);
      expect(s.storedSyncMode, SyncMode.live);
      expect(s.syncMode, SyncMode.tenMinutes);
      expect(effectiveSyncMode(SyncMode.live, liveLocked: false), SyncMode.live);
    });
  });

  group('reading', () {
    test('cached first, then the server; the server copy is cached', () async {
      final store = FakeStore()..rows.addAll({syncModeKey: 'hour', sendBillsModeKey: 'end_of_day'});
      final got = await loadShopSyncSettings('T1', store).toList();
      expect(got.first, ShopSyncSettings.defaults);
      expect(got.last.syncMode, SyncMode.hour);
      expect(got.last.sendBillsMode, SendBillsMode.endOfDay);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(syncCacheKey('T1', syncModeKey)), 'hour');
    });

    test('offline start: the cached value is used and kept', () async {
      SharedPreferences.setMockInitialValues({
        syncCacheKey('T1', syncModeKey): 'manual',
        syncCacheKey('T1', sendBillsModeKey): 'ten_minutes',
      });
      final store = FakeStore()..offline = true;
      final got = await loadShopSyncSettings('T1', store).toList();
      expect(got, hasLength(1));
      expect(got.single.syncMode, SyncMode.manual);
      expect(got.single.sendBillsMode, SendBillsMode.tenMinutes);
    });

    test('no shop open: defaults, nothing read', () async {
      final store = FakeStore();
      expect(await loadShopSyncSettings(null, store).toList(), [ShopSyncSettings.defaults]);
      expect(store.reads, 0);
    });

    test('a change made elsewhere is picked up at the next refresh', () async {
      final store = FakeStore()..rows[sendBillsModeKey] = 'at_once';
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => ctxFor(['OWNER'])),
        shopSettingsStoreProvider.overrideWithValue(store),
      ]);
      addTearDown(c.dispose);
      final seen = <SendBillsMode>[];
      c.listen<AsyncValue<ShopSyncSettings>>(shopSyncSettingsProvider, (_, n) {
        final v = n.valueOrNull;
        if (v != null) seen.add(v.sendBillsMode);
      }, fireImmediately: true);
      await c.read(shopSyncSettingsProvider.future);
      await pumpEventQueue();
      expect(c.read(currentShopSyncSettingsProvider).sendBillsMode, SendBillsMode.atOnce);

      store.rows[sendBillsModeKey] = 'hour'; // the owner changed it on the web
      c.invalidate(shopSyncSettingsProvider); // what RealtimeSync.refreshAll does
      await pumpEventQueue();
      expect(c.read(currentShopSyncSettingsProvider).sendBillsMode, SendBillsMode.hour);
      expect(seen.last, SendBillsMode.hour);
    });
  });

  group('writing', () {
    test('the owner can change both', () async {
      final store = FakeStore();
      var changed = 0;
      final repo = ShopSyncSettingsRepository(store, onChanged: () => changed++);
      await repo.setSyncMode(ctxFor(['OWNER']), SyncMode.hour);
      await repo.setSendBillsMode(ctxFor(['OWNER']), SendBillsMode.endOfDay);
      expect(store.writes, ['sync_mode=hour', 'send_bills_mode=end_of_day']);
      expect(changed, 2);
    });

    test('staff without Settings permission are refused before anything is sent', () async {
      final store = FakeStore();
      final repo = ShopSyncSettingsRepository(store);
      for (final roles in [['STAFF'], ['SALES'], ['DRIVER'], ['INVENTORY'], ['CUSTOM']]) {
        await expectLater(repo.setSendBillsMode(ctxFor(roles), SendBillsMode.hour),
            throwsA(isA<SettingsWriteRefused>()
                .having((e) => e.reason, 'reason', ShopSyncSettingsRepository.kNotAllowed)));
      }
      expect(store.writes, isEmpty);
      expect(canChangeShopSettings(ctxFor(['STAFF'])), isFalse);
    });

    test('a custom role with Settings edit may change it', () async {
      final store = FakeStore();
      await ShopSyncSettingsRepository(store).setSyncMode(
          ctxFor(['CUSTOM'], permissions: {'settings': {'view': true, 'edit': true}}),
          SyncMode.manual);
      expect(store.writes, ['sync_mode=manual']);
    });

    test('the server refusing is surfaced, not swallowed', () async {
      final store = FakeStore()
        ..writeError = const PostgrestException(
            message: 'new row violates row-level security policy', code: '42501');
      await expectLater(
          ShopSyncSettingsRepository(store).setSyncMode(ctxFor(['OWNER']), SyncMode.hour),
          throwsA(isA<SettingsWriteRefused>()
              .having((e) => e.reason, 'reason', contains('did not allow'))));
    });

    test('set_shop_setting: success goes through the server function', () async {
      final store = FakeStore();
      await ShopSyncSettingsRepository(store).setSyncMode(ctxFor(['OWNER']), SyncMode.hour);
      expect(store.rpcCalls, 1);
      expect(store.direct, isEmpty);
      expect(store.writes, ['sync_mode=hour']);
    });

    test('set_shop_setting: forbidden shows the server sentence after the code', () async {
      final store = FakeStore()
        ..rpcError = const PostgrestException(
            message: 'SHOP_SETTING_FORBIDDEN: Only the owner or someone allowed to change Settings can do this.',
            code: 'P0001');
      await expectLater(
          ShopSyncSettingsRepository(store).setSendBillsMode(ctxFor(['OWNER']), SendBillsMode.hour),
          throwsA(isA<SettingsWriteRefused>().having((e) => e.reason, 'reason',
              'Only the owner or someone allowed to change Settings can do this.')));
      expect(store.direct, isEmpty, reason: 'a refusal never falls back');
    });

    test('set_shop_setting missing: direct write once, remembered for the session', () async {
      final store = FakeStore()..rpcExists = false;
      final repo = ShopSyncSettingsRepository(store);
      await repo.setSyncMode(ctxFor(['OWNER']), SyncMode.hour);
      await repo.setSendBillsMode(ctxFor(['OWNER']), SendBillsMode.endOfDay);
      expect(store.rpcCalls, 1, reason: 'not asked again this session');
      expect(store.direct, ['sync_mode=hour', 'send_bills_mode=end_of_day']);
      expect(repo.rpcMissing, isTrue);
    });

    test('lost reply: "could not confirm", never "not saved"; the setting is re-read', () async {
      final store = FakeStore()..rpcError = TimeoutException('reply lost');
      var reread = 0;
      await expectLater(
          ShopSyncSettingsRepository(store, onChanged: () => reread++)
              .setSyncMode(ctxFor(['OWNER']), SyncMode.hour),
          throwsA(isA<SettingsWriteUnconfirmed>()));
      expect(reread, 1);
      expect(SettingsWriteUnconfirmed.reason, contains('Could not confirm'));
      expect(SettingsWriteUnconfirmed.reason.toLowerCase(), isNot(contains('not saved')));
      // A 5xx from the gateway is the same: it may have committed.
      store.rpcError = const PostgrestException(message: 'Bad gateway', code: '502');
      await expectLater(
          ShopSyncSettingsRepository(store).setSyncMode(ctxFor(['OWNER']), SyncMode.hour),
          throwsA(isA<SettingsWriteUnconfirmed>()));
    });

    test('refusalText reads the sentence after any SHOP_SETTING_ code', () {
      expect(refusalText('SHOP_SETTING_BAD_VALUE: That is not a choice.'), 'That is not a choice.');
      expect(refusalText('SHOP_SETTING_UNKNOWN_KEY: No such setting.'), 'No such setting.');
      expect(refusalText('SHOP_SETTING_FORBIDDEN:'), isNull);
      expect(refusalText('something else'), isNull);
    });

    test('Live cannot be chosen while it is locked', () async {
      final store = FakeStore();
      await expectLater(
          ShopSyncSettingsRepository(store).setSyncMode(ctxFor(['OWNER']), SyncMode.live),
          throwsA(isA<SettingsWriteRefused>()));
      expect(store.writes, isEmpty);
    });
  });
}
