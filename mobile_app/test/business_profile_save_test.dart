// "Edit business profile": saved only when the server returned the row, and
// how it ended is always said.
import 'dart:async';
import 'dart:io' show SocketException;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider, pendingSyncCountProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_control.dart' show refusedBillCountProvider;
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/settings/presentation/settings_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'shop_sync_settings_test.dart' show FakeStore;
import 'support/fake_sync_transport.dart';
import 'sync_settings_ui_test.dart' show FakeBillSender, QuietSyncService;

void main() {
  final shop = StateProvider((_) => 'A');
  late AppDatabase db;
  late QuietSyncService svc;
  late ProviderContainer app;
  late Map<String, Map<String, dynamic>> server;
  late List<(String, Map<String, dynamic>)> sent;
  late Future<bool> Function(String id, Map<String, dynamic> columns) answer;
  late bool readsWork;

  Future<bool> take(String id, Map<String, dynamic> columns) async {
    server[id]!.addAll(columns);
    return true;
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> start(WidgetTester t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.physicalSize = const Size(900, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    server = {
      for (final id in ['A', 'B'])
        id: {'tenant_id': id, 'name': 'Shop $id', 'phone': '111', 'address': 'Old Street', 'tax_mode': 'NONE'},
    };
    sent = [];
    readsWork = true;
    answer = take;
    Future<Map<String, dynamic>?> read(String? id) async {
      if (!readsWork) throw const SocketException('Failed host lookup');
      return {...server[id]!};
    }

    db = AppDatabase.connect(NativeDatabase.memory());
    addTearDown(db.close);
    svc = QuietSyncService(db, transport: FakeSyncTransport(online: true), autoStart: false);
    app = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async {
        final id = ref.watch(shop);
        return TenantContext(
            userProfile: UserProfile(id: 'u', email: '', name: 'A', roles: const ['OWNER'], tenantId: id),
            tenant: Tenant(id: id, name: id, slug: 's', plan: 'GROWTH', status: 'ACTIVE'));
      }),
      shopSettingsStoreProvider.overrideWithValue(FakeStore()),
      shopSyncSettingsProvider.overrideWith((ref) => Stream.value(ShopSyncSettings.defaults)),
      databaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(svc),
      billSenderProvider.overrideWith((ref) => FakeBillSender(svc)),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      pendingSyncCountProvider.overrideWith((ref) => Stream.value(0)),
      refusedBillCountProvider.overrideWith((ref) => Stream.value(0)),
      profileRowReaderProvider.overrideWithValue(read),
      saleProfileReaderProvider.overrideWithValue(read),
      registrationTypeReaderProvider.overrideWithValue((_) async => const {}),
    ]);
    final store = BillSettingsStore(
      read: (_) async => null,
      write: (_, _) async => false,
      writeTaxMode: (_, _) async => false,
      writeProfile: (id, columns) {
        sent.add((id, columns));
        return answer(id, columns);
      },
    );
    await t.pumpWidget(UncontrolledProviderScope(
        container: app, child: MaterialApp(home: Scaffold(body: SettingsScreen(store: store)))));
    app.listen(tenantProfileProvider, (_, _) {});
    await t.pump();
    await settle(t);
    await t.tap(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == 'Edit business profile'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
  }

  Finder field(String label) => find.descendant(
      of: find.byWidgetPredicate((w) => w is BlField && w.label == label), matching: find.byType(EditableText));

  Future<void> save(WidgetTester t, {String name = 'New name'}) async {
    await t.enterText(field('Business name'), name);
    await t.enterText(field('Phone'), '222');
    await t.tap(find.text('Save changes'));
    await t.pump();
  }

  Future<void> stop(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    app.dispose();
    svc.dispose();
    await t.pump(const Duration(seconds: 40));
  }

  final sheet = find.text('Save changes');
  const done = 'Business profile updated.';

  testWidgets('saved: the sheet closes, and Settings, the slip and the saved copy have it', (t) async {
    await start(t);
    await save(t);
    await settle(t);
    expect(sheet, findsNothing);
    expect(find.text(done), findsOneWidget);
    expect(sent.single.$1, 'A');
    expect(sent.single.$2, {'name': 'New name', 'gst_no': null, 'address': 'Old Street', 'phone': '222', 'email': null, 'currency': null});
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
    expect(app.read(tenantProfileProvider).valueOrNull?['phone'], '222');
    expect((await OfflineContextCache.loadBusinessProfile('A'))?['name'], 'New name');
    await stop(t);
  });

  testWidgets('saved, then every read fails: the new name is on this phone all the same', (t) async {
    await start(t);
    answer = (id, columns) {
      readsWork = false;
      return take(id, columns);
    };
    await save(t);
    await settle(t);
    expect(find.text(done), findsOneWidget);
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
    expect(app.read(tenantProfileProvider).valueOrNull?['name'], 'New name');
    await stop(t);
  });

  for (final (name, fails, said) in [
    ('the server changed no row', () async => false, 'Not saved: the server refused it. Only the owner can change this.'),
    ('the server refused', () async => throw const PostgrestException(message: 'permission denied', code: '42501'), 'Not saved: the server refused it.'),
    ('no internet', () async => throw const SocketException('Failed host lookup'), 'Not saved: the server could not be reached. Check your internet and try again.'),
    ('no answer', () => Completer<bool>().future, 'No answer came back, so it may or may not have saved. Check the profile before trying again.'),
  ]) {
    for (final open in [true, false]) {
      testWidgets('$name, sheet ${open ? 'open' : 'swiped away'}: the reason is said, nothing looks saved', (t) async {
        await start(t);
        answer = (_, _) async {
          if (!open) await Future<void>.delayed(const Duration(seconds: 1));
          return fails();
        };
        await save(t);
        if (!open) {
          Navigator.of(t.element(find.byType(BlField).first)).pop();
          await settle(t);
        }
        if (name == 'no answer') await t.pump(const Duration(seconds: 16));
        await settle(t);
        expect(find.text(said), findsOneWidget);
        expect(find.text(done), findsNothing);
        expect(app.read(businessProfileProvider).valueOrNull?.name, 'Shop A');
        expect((await OfflineContextCache.loadBusinessProfile('A'))?['name'], 'Shop A');
        if (open) {
          // What was typed is still there, and can be sent again.
          expect(t.widget<EditableText>(field('Business name')).controller.text, 'New name');
          answer = take;
          await t.tap(sheet);
          await settle(t);
          expect(find.text(done), findsOneWidget);
          expect(sheet, findsNothing);
        }
        await stop(t);
      });
    }
  }

  testWidgets('swiped away while saving, then saved: said too', (t) async {
    await start(t);
    answer = (id, columns) async {
      await Future<void>.delayed(const Duration(seconds: 1));
      return take(id, columns);
    };
    await save(t);
    Navigator.of(t.element(find.byType(BlField).first)).pop();
    await settle(t);
    await settle(t);
    expect(find.text(done), findsOneWidget);
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
    // Only the sheet closed, not Settings behind it.
    expect(find.byType(SettingsScreen), findsOneWidget);
    await stop(t);
  });

  testWidgets('another shop opened under the sheet: one shop\'s details are never sent to the other', (t) async {
    await start(t);
    app.read(shop.notifier).state = 'B';
    await settle(t);
    await save(t);
    await settle(t);
    expect(sent, isEmpty);
    expect(find.textContaining('Not saved: this is not the shop open now.'), findsOneWidget);
    expect(server['B']!['name'], 'Shop B');
    await stop(t);
  });
}
