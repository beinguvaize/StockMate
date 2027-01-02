// A bill held under a later setting, and then the setting becomes "At once"
// while the server cannot be reached. Nothing used to send it again: no timer,
// no reconnect, no restart. Real outbox on a file, real BillSender, real
// settings; the server is the fake one. "Killed" opens a copy of the file as
// it stands at that moment, with the first app left hanging.

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase, SyncMutation;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_sync_transport.dart';

/// Each shop's own row on the server.
class _Settings implements ShopSettingsStore {
  final mode = <String, String>{};
  bool reachable = true;
  @override
  Future<Map<String, Object?>> read(String tenantId, List<String> keys) async {
    if (!reachable) throw const SocketException('down');
    return {if (mode[tenantId] != null) sendBillsModeKey: mode[tenantId]};
  }

  @override
  Future<void> write(String tenantId, String key, String value) async {}
  @override
  Future<dynamic> setViaRpc(String tenantId, String key, String value) async => null;
}

/// Commits, and then never answers the call named in [hang].
class _Server extends FakeSyncTransport {
  _Server() : super(online: true);
  String? hang;
  Future<void> _maybeHang(String what) =>
      what == hang ? Completer<void>().future : Future.value();
  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    final r = await super.rpc(name, params);
    await _maybeHang('$name:${params['p_id']}');
    return r;
  }

  @override
  Future<void> update(String table, String id, Map<String, dynamic> fields) async {
    await super.update(table, id, fields);
    await _maybeHang('update:$id');
  }
}

TenantContext _shop(String id) => TenantContext(
      userProfile: UserProfile(id: 'U1', email: '', name: 'A', roles: const ['OWNER'], tenantId: id),
      tenant: Tenant(id: id, name: 'Shop', slug: 'shop', plan: 'ENTERPRISE', status: 'ACTIVE'),
    );

final _open = StateProvider<String?>((ref) => 'T1');

class _Phone {
  _Phone(this.file, this.net, this.settings, {String? shop = 'T1'})
      : db = AppDatabase.connect(NativeDatabase(file)) {
    svc = SyncService(db, transport: net); // listens for the internet coming back
    c = ProviderContainer(overrides: [
      _open.overrideWith((ref) => shop),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      shopSettingsStoreProvider.overrideWithValue(settings),
      tenantContextProvider.overrideWith((ref) async {
        final id = ref.watch(_open);
        return id == null ? null : _shop(id);
      }),
    ]);
  }
  final File file;
  final AppDatabase db;
  final _Server net;
  final _Settings settings;
  late final SyncService svc;
  late final ProviderContainer c;

  BillSender get sender => c.read(billSenderProvider);

  /// What the app does when a shop is opened (main.dart).
  Future<void> start() async {
    await c.read(tenantContextProvider.future);
    c.listen(billSenderProvider, (_, _) {});
    unawaited(svc.sync());
    await rest();
  }

  /// The settings are read again (the next refresh of the lists).
  Future<void> readSettings() async {
    c.invalidate(shopSyncSettingsProvider);
    await rest();
  }

  Future<void> open(String? shop) async {
    c.read(_open.notifier).state = shop;
    await rest();
  }

  Future<void> sell(String id, {String shop = 'T1'}) async {
    await svc.sendSale({...saleParams(id), 'p_tenant_id': shop});
    await svc.updateOnlineOrQueue('sales', id, {'amount_received': 100});
  }

  Future<List<SyncMutation>> jobs() =>
      (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();

  Future<List<String>> states() async => [for (final j in await jobs()) j.status];

  Future<void> close() async {
    c.dispose();
    svc.dispose();
    await db.close();
  }
}

Future<void> rest() => Future<void>.delayed(const Duration(milliseconds: 60));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late _Server net;
  late _Settings settings;
  final phones = <_Phone>[];

  _Phone phone({File? file, String? shop = 'T1'}) {
    final p = _Phone(file ?? File('${dir.path}/a.sqlite'), net, settings, shop: shop);
    phones.add(p);
    return p;
  }

  /// The phone as it is on disk now, started again. The old app stays hanging.
  Future<_Phone> killed(_Phone p) async {
    final copy = await p.file.copy('${dir.path}/after-kill-${phones.length}.sqlite');
    p.svc.dispose();
    net.hang = null;
    return phone(file: copy, shop: p.c.read(_open));
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('held');
    net = _Server();
    settings = _Settings()..mode['T1'] = 'hour';
  });
  tearDown(() async {
    for (final p in phones) {
      await p.close();
    }
    phones.clear();
    await dir.delete(recursive: true);
  });

  const once = ['process_sale:A', 'update:A'];

  /// "Every hour", no internet, bill A; then the setting becomes At once.
  Future<_Phone> stuck() async {
    final p = phone();
    await p.start();
    expect(p.sender.mode, SendBillsMode.hour);
    net.online = false;
    await p.sell('A');
    expect(await p.svc.waitingBillCount(), 1);
    settings.mode['T1'] = 'at_once';
    await p.readSettings();
    expect(p.sender.mode, SendBillsMode.atOnce);
    expect(net.calls, isEmpty);
    return p;
  }

  test('reconnect: it goes by itself, once, the amount received behind it', () async {
    final p = await stuck();
    net.goOnline();
    await rest();
    expect(net.calls, once);
    expect(net.recorded.keys, ['A'], reason: 'the same bill number');
    expect(await p.states(), ['SUCCESS', 'SUCCESS']);
    net.goOffline();
    net.goOnline();
    await p.readSettings();
    expect(net.calls, once);
  });

  test('start: it goes by itself after the app was closed, settings unreadable', () async {
    final p = await stuck();
    final again = await killed(p);
    net.online = true;
    settings.reachable = false; // only the saved copy of the setting
    await again.start();
    expect(net.calls, once);
  });

  test('start: a bill left held by the version before this one goes too', () async {
    final p = phone();
    p.svc.sendBillsMode = SendBillsMode.hour;
    await p.sell('A');
    settings.mode['T1'] = 'at_once';
    await p.start();
    expect(net.calls, once);
  });

  test('the next sync: it goes by itself', () async {
    final p = await stuck();
    net.online = true; // no reconnect was heard
    await p.svc.sync(force: true);
    await rest();
    expect(net.calls, once);
  });

  test('several bills: in the order they were made, each followed by its own', () async {
    final p = phone();
    await p.start();
    net.online = false;
    for (final id in ['A', 'B', 'C']) {
      await p.sell(id);
    }
    settings.mode['T1'] = 'at_once';
    await p.readSettings();
    await p.sell('D'); // made at once, still no internet
    net.goOnline();
    await rest();
    expect(net.calls, [for (final i in ['A', 'B', 'C', 'D']) ...['process_sale:$i', 'update:$i']]);
  });

  test('a send was running when the setting changed: the bill is not held again', () async {
    final p = phone();
    await p.start();
    net.online = false;
    await p.sell('A');
    settings.mode['T1'] = 'at_once';
    final sending = p.sender.flushNow();
    await p.readSettings();
    await sending;
    await rest();
    expect(await p.svc.waitingBillCount(), 0);
    net.goOnline();
    await rest();
    expect(net.calls, once);
  });

  group('the app is killed', () {
    test('after the setting changed, before the bill was handed on', () async {
      final p = phone();
      await p.start();
      net.online = false;
      await p.sell('A');
      final again = await killed(p);
      settings.mode['T1'] = 'at_once';
      net.online = true;
      await again.start();
      expect(net.calls, once);
    });

    test('when the server has the bill and the phone does not know it', () async {
      final p = await stuck();
      net.hang = 'process_sale:A';
      net.goOnline();
      await rest();
      expect(net.calls, ['process_sale:A']);
      expect(await p.states(), ['PROCESSING', 'PENDING']);
      final again = await killed(p);
      await again.start();
      expect(net.calls, ['process_sale:A', ...once], reason: 'asked again under the same number');
      expect(net.recorded.keys, ['A'], reason: 'one bill on the server');
      expect(await again.states(), ['SUCCESS', 'SUCCESS']);
    });

    test('between the bill and its amount received', () async {
      final p = await stuck();
      net.hang = 'update:A';
      net.goOnline();
      await rest();
      expect(await p.states(), ['SUCCESS', 'PROCESSING']);
      final again = await killed(p);
      await again.start();
      expect(net.calls, [...once, 'update:A']);
      expect(net.recorded.keys, ['A']);
      expect(net.saleFields['A'], {'amount_received': 100});
      expect(await again.states(), ['SUCCESS', 'SUCCESS']);
    });
  });

  test('refused: asked once, then left for the owner', () async {
    final p = await stuck();
    net.refuse['A'] = 'No stock';
    net.goOnline();
    await rest();
    expect(net.calls, ['process_sale:A']);
    for (var i = 0; i < 3; i++) {
      net.goOffline();
      net.goOnline();
      await p.readSettings();
    }
    final again = await killed(p);
    await again.start();
    expect(net.calls, ['process_sale:A']);
    expect(await again.states(), ['FAILED', 'PENDING']);
  });

  for (final m in ['ten_minutes', 'hour', 'end_of_day']) {
    test('$m still holds: reconnect, start, sync and a new read send nothing', () async {
      settings.mode['T1'] = m;
      final p = phone();
      await p.start();
      await p.sell('A');
      net.goOffline();
      net.goOnline();
      await p.readSettings();
      await p.svc.sync(force: true);
      final again = await killed(p);
      await again.start();
      settings.reachable = false;
      await again.readSettings();
      await again.svc.sync(force: true);
      expect(net.calls, isEmpty);
      expect(await again.svc.waitingBillCount(), 1);
      expect((await again.sender.flushNow()).sent, 1);
      expect(net.calls, once);
    });
  }

  test('the setting was never read: "At once" is only a guess, the bill stays', () async {
    final p = phone();
    p.svc.sendBillsMode = SendBillsMode.hour;
    await p.sell('A');
    settings.reachable = false;
    await p.start();
    await p.readSettings();
    expect(p.sender.mode, SendBillsMode.atOnce);
    expect(net.calls, isEmpty);
    expect(await p.svc.waitingBillCount(), 1);
  });

  test('two shops: opening one at once does not send what the other holds', () async {
    settings.mode['T2'] = 'at_once';
    final p = phone();
    await p.start();
    await p.sell('A'); // T1 holds: every hour
    await p.open(null); // signed out
    await p.open('T2');
    await p.sell('B', shop: 'T2');
    expect(net.calls, ['process_sale:B', 'update:B']);
    expect(await p.svc.waitingBillCount(), 1);
    await p.open('T1');
    expect(net.calls, hasLength(2), reason: 'T1 still sends every hour');

    settings.mode['T1'] = 'at_once';
    await p.open('T2');
    expect(net.calls, hasLength(2), reason: 'T1 is not open');
    await p.open('T1');
    expect(net.calls, ['process_sale:B', 'update:B', ...once]);
  });

  test('and back to every hour: new bills are held again', () async {
    final p = await stuck();
    net.goOnline();
    await rest();
    settings.mode['T1'] = 'hour';
    await p.readSettings();
    await p.sell('B');
    await p.svc.sync(force: true);
    expect(net.calls, once);
    expect(await p.svc.waitingBillCount(), 1);
  });
}
