// The phone's "Invoice Template" switches save where the bill is drawn from:
// business_profile.bill_settings, one key at a time.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/invoice_template_screen.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeRow {
  Object? settings;
  String taxMode = 'EXCLUSIVE';
  bool exists = true, refuse = false;
  int writes = 0;
  FakeRow(this.settings);

  BillSettingsStore get store => BillSettingsStore(
        read: (_) async {
          final now = settings;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return exists ? (settings: now) : null;
        },
        write: (_, next) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          if (refuse) return false;
          writes++;
          settings = next;
          return true;
        },
        writeTaxMode: (_, mode) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          if (refuse) return false;
          writes++;
          taxMode = mode;
          return true;
        },
      );
}

void main() {
  test('only the changed key moves; the web\'s other choices stay', () async {
    final row = FakeRow({'show_upi': true, 'paper_width': '58', 'bill_title': 'Order slip', 'labels': {'phone': 'Call'}});
    await row.store.setKey('t1', 'show_upi', false);
    expect(row.settings, {'show_upi': false, 'paper_width': '58', 'bill_title': 'Order slip', 'labels': {'phone': 'Call'}});
  });

  test('a shop that never saved any starts with just this one', () async {
    final row = FakeRow(null);
    await row.store.setKey('t1', 'show_phone', false);
    expect(row.settings, {'show_phone': false});
  });

  test('two quick taps both stay', () async {
    final row = FakeRow(<String, dynamic>{});
    final store = row.store;
    await Future.wait([store.setKey('t1', 'show_phone', false), store.setKey('t1', 'show_address', false)]);
    expect(row.settings, {'show_phone': false, 'show_address': false});
  });

  test('a save the server did not take is an error, and the next one still runs', () async {
    final row = FakeRow(<String, dynamic>{})..refuse = true;
    final store = row.store;
    await expectLater(store.setKey('t1', 'show_phone', false), throwsStateError);
    row.refuse = false;
    await store.setKey('t1', 'show_address', false);
    expect(row.settings, {'show_address': false});
  });

  test('no profile, or settings that are not an object, are never overwritten', () async {
    final gone = FakeRow(null)..exists = false;
    await expectLater(gone.store.setKey('t1', 'show_phone', false), throwsStateError);
    final odd = FakeRow('text');
    await expectLater(odd.store.setKey('t1', 'show_phone', false), throwsStateError);
    expect((gone.writes, odd.writes, odd.settings), (0, 0, 'text'));
  });

  group('a connection that never answers', () {
    const short = Duration(milliseconds: 20);
    Future<T> never<T>() => Completer<T>().future;

    test('the read gives up, says nothing was saved, and the next tap runs', () async {
      var hang = true;
      Object? saved;
      final store = BillSettingsStore(limit: short,
          read: (_) => hang ? never() : Future.value((settings: null)),
          write: (_, next) async { saved = next; return true; }, writeTaxMode: (_, _) => never());
      await expectLater(store.setKey('t1', 'show_phone', false),
          throwsA(isA<TimeoutException>().having((e) => e.message, 'message', startsWith('Not saved'))));
      expect(saved, isNull);
      hang = false;
      await store.setKey('t1', 'show_address', false);
      expect(saved, {'show_address': false});
    });

    test('the write gives up and does not claim either way', () async {
      final store = BillSettingsStore(limit: short, read: (_) async => (settings: null), write: (_, _) => never(), writeTaxMode: (_, _) => never());
      await expectLater(store.setKey('t1', 'show_phone', false),
          throwsA(isA<TimeoutException>().having((e) => e.message, 'message', contains('may or may not have saved'))));
      await expectLater(store.setTaxMode('t1', 'NONE'),
          throwsA(isA<TimeoutException>().having((e) => e.message, 'message', contains('may or may not have saved'))));
    });
  });

  group('the screen', () {
    late FakeRow server;
    late bool offline;
    late ProviderContainer app;
    late List<String?> newSaleSaw; // every mode New sale was given, in order

    String? newSaleMode() => app.read(tenantProfileProvider).valueOrNull?['tax_mode'] as String?;
    Future<String?> savedMode() async => (await OfflineContextCache.loadBusinessProfile('t1'))?['tax_mode'] as String?;
    Map<String, dynamic> row() =>
        {'tenant_id': 't1', 'name': 'Sample Traders', 'phone': '0000000000', 'bill_settings': server.settings, 'tax_mode': server.taxMode};

    /// Home, with New sale's copy of the profile already read, then the screen.
    Future<void> open(WidgetTester tester, FakeRow row_, {String role = 'OWNER', BillSettingsStore? store}) async {
      server = row_;
      offline = false;
      newSaleSaw = [];
      SharedPreferences.setMockInitialValues({});
      await OfflineContextCache.saveBusinessProfile('t1', {'name': 'Sample Traders', 'upi_id': 'a@b', 'tax_mode': server.taxMode});
      tester.view.physicalSize = const Size(1200, 3200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      app = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => TenantContext(
              userProfile: UserProfile(id: 'u1', email: '', name: 'A', roles: [role], tenantId: 't1'),
              tenant: const Tenant(id: 't1', name: 'Sample Traders', slug: 's', plan: 'GROWTH', status: 'ACTIVE'),
            )),
        profileRowReaderProvider.overrideWithValue((_) async => offline ? throw Exception('Failed host lookup') : row()),
        // As the real one: the server, else the copy saved on the phone.
        tenantProfileProvider.overrideWith((ref) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          final p = offline ? await OfflineContextCache.loadBusinessProfile('t1') : row();
          newSaleSaw.add(p?['tax_mode'] as String?);
          return p;
        }),
      ]);
      addTearDown(app.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: app,
        child: MaterialApp(
          home: Consumer(builder: (context, ref, _) {
            ref.watch(tenantContextProvider);
            ref.watch(tenantProfileProvider);
            return Scaffold(
              body: TextButton(
                onPressed: () => Navigator.push(context,
                    MaterialPageRoute<void>(builder: (_) => InvoiceTemplateScreen(store: store ?? server.store))),
                child: const Text('open template'),
              ),
            );
          }),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('open template'));
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, String label) async {
      await tester.tap(find.bySemanticsLabel(label));
      await tester.pump(const Duration(milliseconds: 1));
    }

    final template = find.byType(InvoiceTemplateScreen);

    /// Waits [ms] before the server takes the mode.
    BillSettingsStore slow(FakeRow r, int ms) => BillSettingsStore(
          read: (_) async => (settings: r.settings),
          write: (_, next) async {
            await Future<void>.delayed(Duration(milliseconds: ms));
            if (r.refuse) return false;
            r.settings = next;
            return true;
          },
          writeTaxMode: (_, mode) async {
            await Future<void>.delayed(Duration(milliseconds: ms));
            if (r.refuse) return false;
            r.taxMode = mode;
            return true;
          },
        );

    testWidgets('shows what the web saved and saves a tap into bill_settings', (tester) async {
      await open(tester, FakeRow({'show_phone': false, 'paper_width': '58'}));
      expect(find.text('7 of 8 on'), findsOneWidget);
      expect(find.textContaining('0000000000'), findsNothing);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pumpAndSettle();
      final want = {'show_phone': false, 'paper_width': '58', 'show_upi': false};
      expect(server.settings, want);
      expect(find.text('6 of 8 on'), findsOneWidget);
      // The copy the offline slip prints from has it too, and kept the rest.
      final saved = await OfflineContextCache.loadBusinessProfile('t1');
      expect(saved!['bill_settings'], want);
      expect(saved['upi_id'], 'a@b');
    });

    testWidgets('a refused save says so and puts the switch back', (tester) async {
      await open(tester, FakeRow(<String, dynamic>{})..refuse = true);
      await tap(tester, 'UPI QR');
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Not saved: the server refused it. Only the owner can change this.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('8 of 8 on'), findsOneWidget);
    });

    testWidgets('a confirmed GST mode reaches the screen, New sale and the saved copy', (tester) async {
      await open(tester, FakeRow(null));
      await tap(tester, 'GST included');
      // On its way: said so, and the old mode still shows.
      expect(find.text('Saving…'), findsOneWidget);
      expect(find.textContaining('GST is added on top'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('Saving…'), findsNothing);
      expect(find.textContaining('already has GST in it'), findsOneWidget);
      expect((server.taxMode, newSaleMode(), await savedMode()), ('INCLUSIVE', 'INCLUSIVE', 'INCLUSIVE'));
    });

    testWidgets('confirmed, then the internet drops: New sale still gets the new mode', (tester) async {
      final r = FakeRow(null);
      await open(tester, r, store: BillSettingsStore(
          read: (_) async => null,
          write: (_, _) async => false,
          writeTaxMode: (_, mode) async { r.taxMode = mode; offline = true; return true; }));
      await tap(tester, 'GST included');
      await tester.pumpAndSettle();
      expect((newSaleMode(), await savedMode()), ('INCLUSIVE', 'INCLUSIVE'));
      expect(find.textContaining('already has GST in it'), findsOneWidget);
    });

    testWidgets('a refused GST mode is never shown as chosen', (tester) async {
      await open(tester, FakeRow(null)..refuse = true);
      await tap(tester, 'No GST');
      await tester.pumpAndSettle(const Duration(milliseconds: 20));
      expect(find.text('Not saved: the server refused it. Only the owner can change this.'), findsOneWidget);
      expect(find.textContaining('GST is added on top'), findsOneWidget);
      expect((newSaleMode(), await savedMode()), ('EXCLUSIVE', 'EXCLUSIVE'));
    });

    for (final label in ['GST included', 'UPI QR']) {
      testWidgets('back is held until "$label" and New sale\'s copy have settled', (tester) async {
        final r = FakeRow(null);
        await open(tester, r, store: slow(r, 3000));
        await tap(tester, label);
        // Another phone changed the mode meanwhile: the re-read brings it.
        if (label == 'UPI QR') r.taxMode = 'INCLUSIVE';
        await tester.binding.handlePopRoute();
        await tester.pump(const Duration(milliseconds: 500));
        expect(template, findsOneWidget);
        expect(find.text('Still saving. One moment.'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('Back'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(template, findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        final seen = newSaleSaw.length;
        expect(newSaleMode(), 'INCLUSIVE');
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(template, findsNothing);
        // Nothing arrives after leaving, so no open checkout can change mode.
        await tester.pump(const Duration(minutes: 1));
        expect(newSaleSaw.length, seen);
      });
    }

    testWidgets('screen taken away mid-save: New sale still gets the mode, nothing throws', (tester) async {
      final r = FakeRow(null);
      await open(tester, r, store: slow(r, 3000));
      await tap(tester, 'GST included');
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(template, findsNothing);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect((newSaleMode(), await savedMode()), ('INCLUSIVE', 'INCLUSIVE'));
    });

    testWidgets('screen taken away before a refusal: it is still said', (tester) async {
      final r = FakeRow(null)..refuse = true;
      await open(tester, r, store: slow(r, 3000));
      await tap(tester, 'UPI QR');
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      expect(find.text('Not saved: the server refused it. Only the owner can change this.'), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('saved but never answered: the screen and New sale agree on what the server holds', (tester) async {
      final r = FakeRow(null);
      await open(tester, r, store: BillSettingsStore(
          read: (_) async => null,
          write: (_, _) async => false,
          writeTaxMode: (_, mode) { r.taxMode = mode; return Completer<bool>().future; }));
      await tap(tester, 'GST included');
      await tester.pump(const Duration(seconds: 16));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('may or may not have saved'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.textContaining('already has GST in it'), findsOneWidget);
      expect(newSaleMode(), 'INCLUSIVE');
    });

    testWidgets('no internet: the screen keeps what it had and reads again when reopened', (tester) async {
      final r = FakeRow({'show_phone': false});
      await open(tester, r, store: BillSettingsStore(
          read: (_) async => throw Exception('Failed host lookup'),
          write: (_, _) async => false,
          writeTaxMode: (_, _) async => throw Exception('Failed host lookup')));
      offline = true;
      await tap(tester, 'UPI QR');
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(find.textContaining('Could not load'), findsNothing);
      expect(find.text('7 of 8 on'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      // Back online, and the web changed both meanwhile.
      offline = false;
      r..settings = {'show_phone': false, 'show_address': false}..taxMode = 'NONE';
      await tester.tap(find.text('open template'));
      await tester.pumpAndSettle();
      expect(find.text('6 of 8 on'), findsOneWidget);
      expect(find.textContaining('Bills carry no GST'), findsOneWidget);
      expect(newSaleMode(), 'NONE');
    });

    testWidgets('a login the server would refuse sees the switches off limits', (tester) async {
      await open(tester, FakeRow(<String, dynamic>{}), role: 'STAFF');
      expect(find.text('Only the owner can change these.'), findsNWidgets(2));
      await tester.tap(find.bySemanticsLabel('No GST'), warnIfMissed: false);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pumpAndSettle();
      expect((server.writes, find.text('8 of 8 on').evaluate().length), (0, 1));
    });

    testWidgets('the owner sees no such line', (tester) async {
      await open(tester, FakeRow(null));
      expect(find.text('Only the owner can change these.'), findsNothing);
    });
  });

  test('a failed read never empties the profile, and one shop never sees another\'s', () async {
    var fail = false;
    final shop = StateProvider((_) => 't1');
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async {
        final id = ref.watch(shop);
        return TenantContext(
            userProfile: UserProfile(id: 'u1', email: '', name: 'A', roles: ['OWNER'], tenantId: id),
            tenant: Tenant(id: id, name: id, slug: 's', plan: 'GROWTH', status: 'ACTIVE'));
      }),
      profileRowReaderProvider.overrideWithValue((id) async => fail ? throw Exception('no internet') : {'tenant_id': id, 'name': 'Shop $id'}),
    ]);
    addTearDown(c.dispose);
    await c.read(tenantContextProvider.future);
    expect((await c.read(businessProfileProvider.future))?.name, 'Shop t1');
    fail = true;
    c.invalidate(businessProfileProvider);
    expect((await c.read(businessProfileProvider.future))?.name, 'Shop t1');
    expect(c.read(profileMemoryProvider).missed, isTrue);
    // Another read that works does not hide that this one failed.
    c.read(profileMemoryProvider).saleMissed = false;
    expect(c.read(profileMemoryProvider).missed, isTrue);
    c.read(shop.notifier).state = 't2';
    await c.read(tenantContextProvider.future);
    expect(await c.read(businessProfileProvider.future), isNull);
  });
}
