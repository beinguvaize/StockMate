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
import 'package:mobile_app/core/sync/sync_control.dart'
    show billFollowUpCountProvider, refusedBillCountProvider;
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/settings/presentation/settings_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'shop_sync_settings_test.dart' show FakeStore;
import 'support/fake_sync_transport.dart';
import 'sync_settings_ui_test.dart' show FakeBillSender, QuietSyncService;

/// As in the app, where each opened sheet has a store, and so a queue, of its
/// own: a save from a new sheet does not wait for the one before it.
class SheetStores extends BillSettingsStore {
  SheetStores({required super.writeProfile})
      : super(read: (_) async => null, write: (_, _) async => false, writeTaxMode: (_, _) async => false);

  @override
  Future<Map<String, dynamic>> setProfile(String tenantId, Map<String, dynamic> columns) =>
      BillSettingsStore(read: read, write: write, writeTaxMode: writeTaxMode, writeProfile: writeProfile)
          .setProfile(tenantId, columns);
}

void main() {
  final shop = StateProvider((_) => 'A');
  late AppDatabase db;
  late QuietSyncService svc;
  late ProviderContainer app;
  late Map<String, Map<String, dynamic>> server;
  late List<(String, Map<String, dynamic>)> sent;
  late Future<Map<String, dynamic>?> Function(String id, Map<String, dynamic> columns) answer;
  late List<String> reads;
  late bool readsWork;
  var saleReads = true;
  Completer<void>? hold; // reads begun while it is set wait for it, with the old row
  const wanted = {
    'gst_registration_type': 'COMPOSITION',
    'upi_id': 'shop@upi',
    'account_no': '000',
    'bill_settings': {'showUpi': true},
  };

  Future<Map<String, dynamic>?> take(String id, Map<String, dynamic> columns) async {
    server[id]!.addAll(columns);
    return {...server[id]!};
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openSheet(WidgetTester t) async {
    await t.tap(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == 'Edit business profile'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
  }

  /// [saved]: New sale has only the copy on this phone, its own read fails.
  Future<void> start(WidgetTester t, {Map<String, dynamic>? saved, Map<String, dynamic> more = const {}}) async {
    SharedPreferences.setMockInitialValues({});
    saleReads = saved == null;
    if (saved != null) await OfflineContextCache.saveBusinessProfile('A', saved);
    t.view.physicalSize = const Size(900, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    server = {
      for (final id in ['A', 'B'])
        id: {'tenant_id': id, 'name': 'Shop $id', 'phone': '111', 'address': 'Old Street', 'tax_mode': 'NONE', 'logo_url': 'big', ...wanted, ...more},
    };
    sent = [];
    readsWork = true;
    answer = take;
    reads = [];
    Future<Map<String, dynamic>?> read(String? id, String what) async {
      reads.add(what);
      if (!readsWork || (what == 'sale' && !saleReads)) throw const SocketException('Failed host lookup');
      final row = {...server[id]!};
      await hold?.future;
      return row;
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
      billFollowUpCountProvider.overrideWith((ref) => Stream.value(0)),
      profileRowReaderProvider.overrideWithValue((id) => read(id, 'whole')),
      saleProfileReaderProvider.overrideWithValue((id) async =>
          (await read(id, 'sale'))?..remove('gst_registration_type')..remove('logo_url')),
      registrationTypeReaderProvider.overrideWithValue((id) async {
        reads.add('type');
        return {'gst_registration_type': server[id]!['gst_registration_type']};
      }),
    ]);
    final store = SheetStores(
      writeProfile: (id, columns) {
        sent.add((id, columns));
        return answer(id, columns);
      },
    );
    await t.pumpWidget(UncontrolledProviderScope(
        container: app,
        child: MaterialApp(
          initialRoute: '/settings',
          routes: {'/': (_) => const Text('menu'), '/settings': (_) => Scaffold(body: SettingsScreen(store: store))},
        )));
    app.listen(tenantProfileProvider, (_, _) {});
    await t.pump();
    await settle(t);
    await openSheet(t);
    reads.clear();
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

  final sheet = find.byType(BlField); // the button hides its words while it saves
  const done = 'Business profile updated.';

  testWidgets('saved: the sheet closes, and Settings, the slip and the saved copy have it', (t) async {
    await start(t);
    await save(t);
    await settle(t);
    expect(sheet, findsNothing);
    expect(find.text(done), findsOneWidget);
    expect(sent.single.$1, 'A');
    expect(sent.single.$2, {'name': 'New name', 'phone': '222'});
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
    expect(app.read(tenantProfileProvider).valueOrNull?['phone'], '222');
    // The row that came back fills them all: nothing is read again.
    expect(reads, isEmpty);
    expect(app.read(tenantProfileProvider).valueOrNull?['gst_registration_type'], 'COMPOSITION');
    final kept = (await OfflineContextCache.loadBusinessProfile('A'))!;
    expect((kept['name'], kept['tax_mode'], kept['gst_registration_type']), ('New name', 'NONE', 'COMPOSITION'));
    expect(kept.containsKey('logo_url'), isFalse); // only what New sale needs
    // The next read is a real one.
    server['A']!['name'] = 'Changed on the web';
    unawaited(refreshProfiles(app));
    await settle(t);
    expect(reads..sort(), ['sale', 'type', 'whole']);
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'Changed on the web');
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
    ('the server changed no row', () async => null, 'Not saved: the server refused it. Only the owner can change this.'),
    ('the server refused', () async => throw const PostgrestException(message: 'permission denied', code: '42501'), 'Not saved: the server refused it.'),
    ('no internet', () async => throw const SocketException('Failed host lookup'), 'Not saved: the server could not be reached. Check your internet and try again.'),
    ('no answer', () => Completer<Map<String, dynamic>?>().future, 'No answer came back, so it may or may not have saved. Check the profile before trying again.'),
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
        // Only with no answer is there anything to find out, and one read does.
        expect(reads, name == 'no answer' ? ['whole'] : isEmpty);
        if (open) {
          // What was typed is still there, and can be sent again.
          expect(t.widget<EditableText>(field('Business name')).controller.text, 'New name');
          answer = take;
          await t.tap(find.text('Save changes'));
          await settle(t);
          expect(find.text(done), findsOneWidget);
          expect(sheet, findsNothing);
        }
        await stop(t);
      });
    }
  }

  testWidgets('no answer, but it was saved: the one read shows it everywhere', (t) async {
    await start(t);
    answer = (id, columns) {
      server[id]!.addAll(columns);
      return Completer<Map<String, dynamic>?>().future;
    };
    await save(t);
    await t.pump(const Duration(seconds: 16));
    await settle(t);
    expect(find.textContaining('may or may not have saved'), findsOneWidget);
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
    expect(app.read(tenantProfileProvider).valueOrNull?['phone'], '222');
    expect(reads, ['whole']);
    await stop(t);
  });

  for (final saves in [true, false]) {
    testWidgets('the answer (${saves ? 'saved' : 'refused'}) lands while the sheet slides out: Settings stays, and it is said', (t) async {
      await start(t);
      final reply = Completer<void>();
      answer = (id, columns) async {
        await reply.future;
        return saves ? take(id, columns) : null;
      };
      await save(t);
      Navigator.of(t.element(sheet.first)).pop();
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      expect(sheet, findsWidgets); // still sliding
      reply.complete();
      await settle(t);
      expect(sheet, findsNothing);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.text(saves ? done : 'Not saved: the server refused it. Only the owner can change this.'), findsOneWidget);
      await stop(t);
    });
  }

  testWidgets('something opened over the sheet stays; the sheet under it goes', (t) async {
    await start(t);
    final reply = Completer<void>();
    answer = (id, columns) async {
      await reply.future;
      return take(id, columns);
    };
    await save(t);
    unawaited(showDialog<void>(context: t.element(find.byType(SettingsScreen)), builder: (_) => const Text('over it')));
    await settle(t);
    reply.complete();
    await settle(t);
    expect(find.text('over it'), findsOneWidget);
    expect(sheet, findsNothing);
    await stop(t);
  });

  testWidgets('two taps before the next frame send once', (t) async {
    await start(t);
    answer = (id, columns) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return take(id, columns);
    };
    await t.enterText(field('Business name'), 'New name');
    await t.tap(find.text('Save changes'));
    await t.tap(find.text('Save changes'), warnIfMissed: false);
    await settle(t);
    expect(sent, hasLength(1));
    expect(find.text(done), findsOneWidget);
    await stop(t);
  });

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

  // A save whose answer takes [seconds], sent now and taken by the server at once.
  void slow(int seconds, {Map<String, dynamic> Function(Map<String, dynamic> row)? cut}) {
    answer = (id, columns) async {
      final row = (await take(id, columns))!;
      await Future<void>.delayed(Duration(seconds: seconds));
      return cut == null ? row : cut(row);
    };
  }

  Future<List<Object?>> modes() async => [
        app.read(businessProfileProvider).valueOrNull?.taxMode,
        app.read(tenantProfileProvider).valueOrNull?['tax_mode'],
        (await OfflineContextCache.loadBusinessProfile('A'))?['tax_mode'],
      ];

  for (final (name, landed) in [('has landed', true), ('is still running', false)]) {
    testWidgets('the GST mode changed on the web while a slow save was out, and a newer read $name: the older answer does not undo it', (t) async {
      await start(t);
      slow(3);
      await save(t);
      server['A']!['tax_mode'] = 'INCLUSIVE';
      if (landed) {
        unawaited(refreshProfiles(app));
        await settle(t);
        expect(await modes(), everyElement('INCLUSIVE'));
        expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
        reads.clear();
        await t.pump(const Duration(seconds: 2));
      } else {
        await t.pump(const Duration(milliseconds: 2900));
        hold = Completer<void>();
        unawaited(refreshProfiles(app));
        await t.pump(const Duration(milliseconds: 50));
        final held = hold!;
        hold = null;
        reads.clear();
        await t.pump(const Duration(milliseconds: 100));
        await settle(t);
        held.complete();
      }
      await settle(t);
      expect(find.text(done), findsOneWidget);
      expect(await modes(), everyElement('INCLUSIVE'));
      expect(app.read(tenantProfileProvider).valueOrNull?['name'], 'New name');
      expect(reads, ['whole']); // one read settles it
      await stop(t);
    });
  }

  testWidgets('only New sale was read again meanwhile: the older answer does not undo that either', (t) async {
    await start(t);
    slow(3);
    await save(t);
    server['A']!['tax_mode'] = 'INCLUSIVE';
    app.invalidate(tenantProfileProvider);
    await settle(t);
    expect(app.read(tenantProfileProvider).valueOrNull?['tax_mode'], 'INCLUSIVE');
    reads.clear();
    await t.pump(const Duration(seconds: 2));
    await settle(t);
    expect(await modes(), everyElement('INCLUSIVE'));
    expect(reads, ['whole']);
    await stop(t);
  });

  test('a copy asked for again while a row is handed out is read, not given that row twice', () async {
    final memory = ProfileMemory();
    await memory.handOut('A', {'name': 'x'}, 1, () async {
      expect(memory.takeGiven('B', ProfileCopy.sale), isNull);
      expect(memory.takeGiven('A', ProfileCopy.sale)?.row, {'name': 'x'});
      expect(memory.takeGiven('A', ProfileCopy.sale), isNull);
      expect(memory.takeGiven('A', ProfileCopy.settings)?.startedAt, 1);
    });
    expect(memory.takeGiven('A', ProfileCopy.settings), isNull);
  });

  testWidgets('a newer read landed and the settling read fails: the newer GST mode and the saved name both stay', (t) async {
    await start(t);
    answer = (id, columns) async {
      await Future<void>.delayed(const Duration(seconds: 3));
      return take(id, columns); // the newer read still had the old name
    };
    await save(t);
    server['A']!['tax_mode'] = 'INCLUSIVE';
    unawaited(refreshProfiles(app));
    await settle(t);
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'Shop A');
    readsWork = false;
    await t.pump(const Duration(seconds: 2));
    await settle(t);
    expect(await modes(), everyElement('INCLUSIVE'));
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'New name');
    expect(app.read(tenantProfileProvider).valueOrNull?['name'], 'New name');
    await stop(t);
  });

  testWidgets('the row that came back lacks columns: nothing this phone has is blanked', (t) async {
    await start(t);
    slow(0, cut: (row) => {'tenant_id': 'A', 'name': row['name']});
    await save(t);
    await settle(t);
    expect(find.text(done), findsOneWidget);
    expect(await modes(), everyElement('NONE'));
    final settings = app.read(businessProfileProvider).valueOrNull!;
    expect((settings.name, settings.phone, settings.address), ('New name', '222', 'Old Street'));
    for (final copy in [app.read(tenantProfileProvider).valueOrNull!, (await OfflineContextCache.loadBusinessProfile('A'))!]) {
      expect({for (final k in wanted.keys) k: copy[k]}, wanted);
      expect(copy['name'], 'New name');
      expect(copy['phone'], '222');
    }
    expect((await OfflineContextCache.loadBusinessProfile('A'))!.keys, isNot(contains('_registration_pending')));
    expect(reads, isEmpty);
    await stop(t);
  });

  testWidgets('another shop opened while the save is out: its profile is neither filled nor read again', (t) async {
    await start(t);
    slow(3);
    await save(t);
    app.read(shop.notifier).state = 'B';
    await settle(t);
    reads.clear();
    await t.pump(const Duration(seconds: 2));
    await settle(t);
    expect(find.text(done), findsOneWidget);
    expect(reads, isEmpty);
    expect(app.read(businessProfileProvider).valueOrNull?.name, 'Shop B');
    expect(app.read(tenantProfileProvider).valueOrNull?['name'], 'Shop B');
    expect((await OfflineContextCache.loadBusinessProfile('B'))?['name'], 'Shop B');
    await stop(t);
  });

  for (final settles in [true, false]) {
    testWidgets('two saves, the first answered last${settles ? '' : ', and the settling read fails'}: the second one stays', (t) async {
      await start(t);
      slow(4);
      await save(t, name: 'First');
      Navigator.of(t.element(sheet.first)).pop();
      await settle(t);
      expect(sheet, findsNothing);
      // The GST mode is changed on the web between the two.
      server['A']!['tax_mode'] = 'INCLUSIVE';
      await openSheet(t);
      answer = (id, columns) async {
        final row = await take(id, columns);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return row;
      };
      await save(t, name: 'Second');
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      Future<void> second() async {
        expect(await modes(), everyElement('INCLUSIVE'));
        expect(app.read(businessProfileProvider).valueOrNull?.name, 'Second');
        expect(app.read(tenantProfileProvider).valueOrNull?['name'], 'Second');
        expect((await OfflineContextCache.loadBusinessProfile('A'))?['name'], 'Second');
      }

      await second();
      expect(reads, isEmpty); // the newest save's own row is enough
      expect(find.text(done), findsOneWidget);
      readsWork = settles;
      await t.pump(const Duration(seconds: 2));
      await settle(t);
      expect(sent.map((x) => x.$2['name']), ['First', 'Second']);
      await second();
      if (settles) expect(reads, ['whole']);
      await stop(t);
    });
  }

  testWidgets('a row without the GST mode: New sale still says its GST setting may be old', (t) async {
    await start(t, saved: {'name': 'Shop A', 'tax_mode': 'NONE'});
    String? line() => app.read(profileMemoryProvider).notice('A', online: true);
    expect(line(), 'GST setting may have changed. Check before billing.');
    slow(0, cut: (row) => {'tenant_id': 'A', 'name': row['name']});
    await save(t);
    await settle(t);
    expect(app.read(tenantProfileProvider).valueOrNull?['name'], 'New name');
    expect(line(), isNotNull);
    // With the mode in the row there is nothing left to say.
    slow(0);
    await openSheet(t);
    await save(t, name: 'Newer name');
    await settle(t);
    expect(line(), isNull);
    await stop(t);
  });

  testWidgets('a row without the GST mode does not settle a doubt about it for Settings either', (t) async {
    await start(t);
    final memory = app.read(profileMemoryProvider)..unsure('A');
    memory.readOk('A', ProfileCopy.sale, memory.startRead('A'));
    slow(0, cut: (row) => {'tenant_id': 'A', 'name': row['name']});
    await save(t);
    await settle(t);
    expect(find.text(done), findsOneWidget);
    expect(memory.notice('A'), isNotNull);
    await stop(t);
  });

  Future<void> type(WidgetTester t, String label, String text) async {
    await t.enterText(field(label), text);
    await t.tap(find.text('Save changes'));
    await t.pump();
  }

  const nothing = 'Nothing was changed, so there is nothing to save.';

  testWidgets('reopened before the first save is answered, only the phone changed: the new name stays', (t) async {
    await start(t);
    answer = (id, columns) async {
      final row = await take(id, columns);
      await Future<void>.delayed(const Duration(seconds: 4));
      return row;
    };
    await type(t, 'Business name', 'First');
    Navigator.of(t.element(sheet.first)).pop();
    await settle(t);
    await openSheet(t);
    expect(t.widget<EditableText>(field('Business name')).controller.text, 'Shop A'); // still the old one
    answer = take;
    await type(t, 'Phone', '222');
    await settle(t);
    await t.pump(const Duration(seconds: 3));
    await settle(t);
    expect([for (final (_, columns) in sent) columns], [{'name': 'First'}, {'phone': '222'}]);
    expect((server['A']!['name'], server['A']!['phone']), ('First', '222'));
    for (final copy in [app.read(tenantProfileProvider).valueOrNull!, (await OfflineContextCache.loadBusinessProfile('A'))!]) {
      expect((copy['name'], copy['phone']), ('First', '222'));
    }
    final settings = app.read(businessProfileProvider).valueOrNull!;
    expect((settings.name, settings.phone), ('First', '222'));
    await stop(t);
  });

  const full = {'gst_no': '29ABCDE1234F1Z5', 'email': 'a@shop.in', 'currency': '\u20B9'};
  for (final (label, column) in [
    ('Business name', 'name'),
    ('GSTIN', 'gst_no'),
    ('Address', 'address'),
    ('Phone', 'phone'),
    ('Email', 'email'),
    ('Currency symbol', 'currency'),
  ]) {
    testWidgets('$label alone: only that is sent, and so is emptying it', (t) async {
      await start(t, more: full);
      await type(t, label, 'New');
      await settle(t);
      expect(find.text(done), findsOneWidget);
      expect(sent.single.$2, {column: 'New'});
      await openSheet(t);
      await type(t, label, ' ');
      await settle(t);
      if (column == 'name') {
        expect(find.text('Business name is required.'), findsOneWidget);
        expect(sent, hasLength(1));
      } else {
        expect(sent.last.$2, {column: null});
        expect(server['A']![column], isNull);
      }
      await stop(t);
    });
  }

  testWidgets('nothing changed, or changed back: no request, and it is said', (t) async {
    await start(t, more: {...full, 'address': 'old street'});
    // Leaving the address sets its capitals; that is not a change made here.
    await t.tap(field('Address'));
    await t.pump();
    await t.tap(field('Phone'));
    await t.pump();
    expect(t.widget<EditableText>(field('Address')).controller.text, 'Old Street');
    await t.tap(find.text('Save changes'));
    await settle(t);
    expect(find.text(nothing), findsOneWidget);
    await t.enterText(field('Phone'), '222');
    await type(t, 'Phone', '111 ');
    await settle(t);
    expect(find.text(nothing), findsOneWidget);
    expect(sent, isEmpty);
    expect(reads, isEmpty);
    expect(sheet, findsWidgets);
    // Typed on purpose, the capitals are a change.
    await t.enterText(field('Address'), '');
    await type(t, 'Address', 'Old Street');
    await settle(t);
    expect(sent.single.$2, {'address': 'Old Street'});
    await stop(t);
  });

  testWidgets('no answer, then typed back: sent all the same, the server may hold the other', (t) async {
    await start(t);
    answer = (id, columns) {
      server[id]!.addAll(columns);
      return Completer<Map<String, dynamic>?>().future;
    };
    await type(t, 'Phone', '222');
    await t.pump(const Duration(seconds: 16));
    await settle(t);
    answer = take;
    await type(t, 'Phone', '111');
    await settle(t);
    expect(sent.last.$2, {'phone': '111'});
    expect(server['A']!['phone'], '111');
    await stop(t);
  });
}
