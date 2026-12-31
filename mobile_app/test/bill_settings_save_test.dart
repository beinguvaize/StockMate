// The phone's "Invoice Template" switches save where the bill is drawn from:
// business_profile.bill_settings, one key at a time.
import 'dart:async';
import 'dart:io' show SocketException;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/invoice_template_screen.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/settings/presentation/widgets/gst_notice.dart';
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
    late bool hang; // the server takes requests and never answers
    final shop = StateProvider<String?>((_) => 't1');
    late ProviderContainer app;
    late List<String?> newSaleSaw; // every mode New sale was given, in order

    String? newSaleMode() => app.read(tenantProfileProvider).valueOrNull?['tax_mode'] as String?;
    Future<String?> savedMode() async => (await OfflineContextCache.loadBusinessProfile('t1'))?['tax_mode'] as String?;
    Map<String, dynamic> row() =>
        {'tenant_id': 't1', 'name': 'Sample Traders', 'phone': '0000000000', 'bill_settings': server.settings, 'tax_mode': server.taxMode, 'upi_id': 'a@b'};

    /// Both profile reads, as the server would answer them now.
    Future<Map<String, dynamic>?> answer(String? id, int seconds) async {
      if (hang) return Completer<Map<String, dynamic>?>().future.timeout(Duration(seconds: seconds));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (offline) throw Exception('Failed host lookup');
      return id == 't1' ? row() : {'tenant_id': id, 'name': 'Shop $id', 'tax_mode': 'NONE'};
    }

    /// Home, with New sale's copy of the profile already read, then the screen.
    Future<void> open(WidgetTester tester, FakeRow row_, {String role = 'OWNER', BillSettingsStore? store}) async {
      server = row_;
      offline = false;
      hang = false;
      newSaleSaw = [];
      SharedPreferences.setMockInitialValues({});
      await OfflineContextCache.saveBusinessProfile('t1', {'name': 'Sample Traders', 'upi_id': 'a@b', 'tax_mode': server.taxMode});
      tester.view.physicalSize = const Size(1200, 3200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      app = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async {
          final id = ref.watch(shop);
          return id == null
              ? null
              : TenantContext(
                  userProfile: UserProfile(id: 'u1', email: '', name: 'A', roles: [role], tenantId: id),
                  tenant: Tenant(id: id, name: id, slug: 's', plan: 'GROWTH', status: 'ACTIVE'));
        }),
        profileRowReaderProvider.overrideWithValue((id) => answer(id, 15)),
        saleProfileReaderProvider.overrideWithValue((id) => answer(id, 8)),
        registrationTypeReaderProvider.overrideWithValue((_) async => const {}),
        // The phone knows it has no internet: a saved copy alone says nothing.
        connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.none)),
      ]);
      addTearDown(app.dispose);
      app.listen(tenantProfileProvider, (_, next) => newSaleSaw.add(next.valueOrNull?['tax_mode'] as String?));
      await tester.pumpWidget(UncontrolledProviderScope(
        container: app,
        child: MaterialApp(
          builder: (_, child) => GstNotice(child: child!),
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

    const line = 'GST setting may have changed. Check before billing.';
    final notSure = find.textContaining('may or may not have saved');
    BillSettingsStore dead() =>
        BillSettingsStore(read: (_) => Completer<BillSettingsRow?>().future, write: (_, _) => Completer<bool>().future,
            writeTaxMode: (_, mode) { server.taxMode = mode; return Completer<bool>().future; });

    /// Seconds until Back works again.
    Future<int> heldFor(WidgetTester tester) async {
      for (var s = 0; s < 200; s++) {
        final scopes = tester.widgetList(find.byWidgetPredicate((w) => w is PopScope)).cast<PopScope>();
        if (scopes.every((p) => p.canPop)) return s;
        await tester.pump(const Duration(seconds: 1));
      }
      return -1;
    }

    testWidgets('no answer and the re-read fails: Back never wipes the warning, and the line stays until a read works', (tester) async {
      await open(tester, FakeRow(null), store: dead());
      hang = true;
      await tap(tester, 'GST included');
      await tester.pump(const Duration(seconds: 15));
      await tester.pump(const Duration(milliseconds: 500));
      expect(notSure, findsOneWidget);
      expect(find.text(line), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Still saving. One moment.'), findsOneWidget);
      expect(notSure, findsOneWidget);
      await heldFor(tester);
      await tester.pump(const Duration(seconds: 30));
      expect((notSure.evaluate().length, find.text(line).evaluate().length), (1, 1));
      // Left: the message went with its screen, the line did not.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(template, findsNothing);
      expect(newSaleMode(), 'EXCLUSIVE');
      expect(find.text(line), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await tester.pump(const Duration(seconds: 16));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(line), findsOneWidget);
      hang = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text(line), findsNothing);
      expect((newSaleMode(), await savedMode()), ('INCLUSIVE', 'INCLUSIVE'));
    });

    testWidgets('one copy read again is not enough to take the line away', (tester) async {
      await open(tester, FakeRow(null));
      final memory = app.read(profileMemoryProvider);
      final early = memory.startRead();
      memory.unsure('t1');
      memory.readOk('t1', ProfileCopy.sale, early); // began before the save ended
      memory.readOk('t1', ProfileCopy.settings, memory.startRead());
      await tester.pump();
      expect(find.text(line), findsOneWidget);
      memory.readOk('t1', ProfileCopy.sale, memory.startRead());
      await tester.pump();
      expect(find.text(line), findsNothing);
    });

    Future<void> beat(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('app closed while in doubt: the line is back if the read still fails', (tester) async {
      await open(tester, FakeRow(null));
      app.read(profileMemoryProvider).unsure('t1');
      await beat(tester);
      app.invalidate(profileMemoryProvider); // a new start knows nothing
      await beat(tester);
      expect(find.text(line), findsNothing);
      offline = true;
      app.invalidate(tenantProfileProvider);
      await beat(tester);
      expect(find.text(line), findsOneWidget);
      offline = false;
      await tester.tap(find.text('Retry'));
      await beat(tester);
      expect(find.text(line), findsNothing);
      // Settled for good: the next failed read brings nothing back.
      app.invalidate(profileMemoryProvider);
      offline = true;
      app.invalidate(tenantProfileProvider);
      await beat(tester);
      expect(find.text(line), findsNothing);
    });

    testWidgets('dropped mid-save gives the same warning and no raw error', (tester) async {
      final w = Completer<bool>();
      await open(tester, FakeRow(null), store: BillSettingsStore(
          read: (_) async => null, write: (_, _) async => false, writeTaxMode: (_, _) => w.future));
      await tap(tester, 'GST included');
      offline = true;
      w.completeError(Exception('Software caused connection abort'));
      await tester.pumpAndSettle();
      expect(notSure, findsOneWidget);
      expect(find.text(line), findsOneWidget);
      expect(find.textContaining('abort'), findsNothing);
      await tester.tap(find.byTooltip('Close message'));
      await tester.pumpAndSettle();
      expect(notSure, findsNothing);
      expect(find.text(line), findsOneWidget);
    });

    testWidgets('never left the phone: said as not saved, no doubt raised', (tester) async {
      await open(tester, FakeRow(null), store: BillSettingsStore(
          read: (_) async => null, write: (_, _) async => false,
          writeTaxMode: (_, _) async => throw const SocketException('Failed host lookup')));
      offline = true;
      await tap(tester, 'GST included');
      await tester.pumpAndSettle();
      expect(find.textContaining('Not saved: the server could not be reached'), findsOneWidget);
      expect(find.text(line), findsNothing);
    });

    const labels = ['Business GSTIN', 'Customer GSTIN', 'Tax breakdown', 'Address', 'Phone', 'Customer name', 'UPI QR', 'Discount line'];
    testWidgets('eight switches and no answer: Back is held 30 seconds at most, the rest are not sent', (tester) async {
      await open(tester, FakeRow(null), store: dead());
      hang = true;
      for (final l in labels) {
        await tap(tester, l);
      }
      expect(await heldFor(tester), lessThanOrEqualTo(30));
      expect(find.textContaining('Not sent: the change before it got no answer'), findsOneWidget);
      await tester.pump(const Duration(seconds: 30));
      expect(find.text('8 of 8 on'), findsOneWidget);
    });

    testWidgets('eight slow saves that work: Back is held 30 seconds at most, and all are saved', (tester) async {
      final r = FakeRow(null);
      await open(tester, r, store: slow(r, 10000));
      for (final l in labels) {
        await tap(tester, l);
      }
      expect(await heldFor(tester), inInclusiveRange(29, 31));
      await tester.pump(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      expect((r.settings as Map).length, 8);
    });

    testWidgets('a first read that takes long is said, until it lands', (tester) async {
      await open(tester, FakeRow(null));
      hang = true;
      app.read(shop.notifier).state = 't2';
      await beat(tester);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('not loaded'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 50));
      expect((newSaleMode(), find.textContaining('not loaded').evaluate().length), (null, 1));
      hang = false;
      await tester.tap(find.text('Retry'));
      await beat(tester);
      expect((newSaleMode(), find.textContaining('not loaded').evaluate().length), ('NONE', 0));
      await tester.pump(const Duration(seconds: 20));
    });

    for (final to in ['t2', null]) {
      testWidgets('the shop becomes $to while the template is open: nothing of the first stays', (tester) async {
        final w = Completer<bool>();
        await open(tester, FakeRow({'show_phone': false}), store: BillSettingsStore(
            read: (_) async => null, write: (_, _) async => false, writeTaxMode: (_, _) => w.future));
        await tap(tester, 'GST included');
        app.read(shop.notifier).state = to;
        await tester.pump(const Duration(milliseconds: 50));
        w.complete(true);
        await tester.pump(const Duration(seconds: 1));
        expect(tester.takeException(), isNull);
        expect(find.text('Saving…'), findsNothing);
        expect(find.textContaining('already has GST in it'), findsNothing);
        expect(newSaleMode(), to == null ? null : 'NONE');
        expect((await OfflineContextCache.loadBusinessProfile('t2'))?['tax_mode'], to == null ? null : 'NONE');
        if (to != null) expect(find.text('8 of 8 on'), findsOneWidget);
        expect(await heldFor(tester), 0);
        // The save belonged to the first shop, and its own copy has it.
        expect(await savedMode(), 'INCLUSIVE');
        app.read(shop.notifier).state = to;
        await tester.pump(const Duration(seconds: 1));
      });
    }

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
    final memory = c.read(profileMemoryProvider);
    // Another read that works does not hide that this one failed.
    memory.readOk('t1', ProfileCopy.sale, memory.startRead());
    expect((memory.missed('t1'), memory.missed('t2')), (true, false));
    c.read(shop.notifier).state = 't2';
    await c.read(tenantContextProvider.future);
    expect(await c.read(businessProfileProvider.future), isNull);
  });

  // Shop A charges INCLUSIVE; shop B's read fails. The providers are the real
  // ones, only the two server reads are stood in for.
  for (final saved in [false, true]) {
    for (final watched in [true, false]) {
      for (final signOut in [true, false]) {
        testWidgets('shop A then B with a failed read (saved copy $saved, on screen $watched, signed out between $signOut)', (tester) async {
          SharedPreferences.setMockInitialValues({});
          if (saved) await OfflineContextCache.saveBusinessProfile('B', {'name': 'Shop B', 'tax_mode': 'NONE'});
          final shop = StateProvider<String?>((_) => 'A');
          Future<Map<String, dynamic>?> read(String? id) async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            if (id != 'A') throw Exception('Failed host lookup');
            return {'tenant_id': id, 'name': 'Shop A', 'tax_mode': 'INCLUSIVE'};
          }
          final c = ProviderContainer(overrides: [
            tenantContextProvider.overrideWith((ref) async {
              final id = ref.watch(shop);
              await Future<void>.delayed(const Duration(milliseconds: 10));
              return id == null ? null : TenantContext(
                  userProfile: UserProfile(id: 'u$id', email: '', name: 'A', roles: ['OWNER'], tenantId: id),
                  tenant: Tenant(id: id, name: id, slug: 's', plan: 'GROWTH', status: 'ACTIVE'));
            }),
            profileRowReaderProvider.overrideWithValue(read),
            saleProfileReaderProvider.overrideWithValue(read),
            registrationTypeReaderProvider.overrideWithValue((_) async => const {}),
          ]);
          addTearDown(c.dispose);
          // Every value anyone could be handed, noted as it is set.
          final given = <String>[];
          void look() {
            if (c.read(tenantContextProvider).valueOrNull?.tenantId != 'B') return;
            given.add('${c.read(tenantProfileProvider).valueOrNull?['tax_mode']}');
            given.add('${c.read(businessProfileProvider).valueOrNull?.name}');
          }
          if (watched) {
            c.listen(tenantProfileProvider, (_, _) {});
            c.listen(businessProfileProvider, (_, _) {});
          }
          c.listen(tenantContextProvider, (_, _) {});
          Future<void> settle() async {
            for (var i = 0; i < 40; i++) {
              await tester.pump(const Duration(milliseconds: 5));
              look();
            }
          }
          await tester.pump(const Duration(milliseconds: 50));
          c.read(tenantProfileProvider);
          c.read(businessProfileProvider);
          await tester.pump(const Duration(milliseconds: 50));
          expect(c.read(tenantProfileProvider).valueOrNull?['tax_mode'], 'INCLUSIVE');
          expect(c.read(businessProfileProvider).valueOrNull?.name, 'Shop A');
          if (signOut) {
            c.read(shop.notifier).state = null;
            await tester.pump(const Duration(milliseconds: 50));
          }
          c.read(shop.notifier).state = 'B';
          await settle();
          expect(given, isNotEmpty);
          expect(given.toSet().difference({'null', 'NONE'}), isEmpty);
          expect(c.read(tenantProfileProvider).valueOrNull?['tax_mode'], saved ? 'NONE' : null);
          expect(c.read(tenantProfileProvider).valueOrNull?['tenant_id'], saved ? 'B' : null);
          // Nothing to go by: New sale adds GST on top, so it is said.
          expect(c.read(profileMemoryProvider).notice('B'), saved ? isNull : contains('not loaded'));
          expect(c.read(profileMemoryProvider).notice('A'), isNull);
        });
      }
    }
  }

  // Shop A's read is still on its way when the phone goes to shop B.
  for (final savedB in [false, true]) {
    for (final signOut in [false, true]) {
      for (final (how, seconds, fails) in [('quick', 0, false), ('slow', 6, false), ('failing', 1, true)]) {
        testWidgets('a slow read of shop A never reaches shop B (saved copy $savedB, signed out between $signOut, B $how)', (tester) async {
          SharedPreferences.setMockInitialValues({});
          if (savedB) await OfflineContextCache.saveBusinessProfile('B', {'name': 'Shop B', 'tax_mode': 'NONE', 'upi_id': 'b@upi'});
          final shop = StateProvider<String?>((_) => 'A');
          Future<Map<String, dynamic>?> read(String? id) async {
            await Future<void>.delayed(id == 'A' ? const Duration(seconds: 4) : Duration(seconds: seconds));
            if (id == 'A') return {'tenant_id': 'A', 'name': 'Shop A', 'tax_mode': 'INCLUSIVE', 'upi_id': 'a@upi'};
            if (fails) throw Exception('Failed host lookup');
            return {'tenant_id': 'B', 'name': 'Shop B', 'tax_mode': 'NONE', 'upi_id': 'b@upi'};
          }
          final c = ProviderContainer(overrides: [
            tenantContextProvider.overrideWith((ref) async {
              final id = ref.watch(shop);
              await Future<void>.delayed(const Duration(milliseconds: 10));
              return id == null ? null : TenantContext(
                  userProfile: UserProfile(id: 'u$id', email: '', name: 'A', roles: ['OWNER'], tenantId: id),
                  tenant: Tenant(id: id, name: id, slug: 's', plan: 'GROWTH', status: 'ACTIVE'));
            }),
            profileRowReaderProvider.overrideWithValue(read),
            saleProfileReaderProvider.overrideWithValue(read),
            registrationTypeReaderProvider.overrideWithValue((_) async {
              await Future<void>.delayed(const Duration(seconds: 2));
              return const {};
            }),
          ]);
          addTearDown(c.dispose);
          final given = <String>{};
          void look() {
            if (c.read(tenantContextProvider).valueOrNull?.tenantId != 'B') return;
            final p = c.read(tenantProfileProvider).valueOrNull;
            given.addAll(['${p?['tax_mode']}', '${p?['upi_id']}', '${c.read(businessProfileProvider).valueOrNull?.name}']);
          }
          c.listen(tenantProfileProvider, (_, _) => look());
          c.listen(businessProfileProvider, (_, _) => look());
          await tester.pump(const Duration(milliseconds: 500));
          if (signOut) {
            c.read(shop.notifier).state = null;
            await tester.pump(const Duration(milliseconds: 50));
          }
          c.read(shop.notifier).state = 'B';
          for (var i = 0; i < 240; i++) {
            await tester.pump(const Duration(milliseconds: 50));
            look();
          }
          expect(given.difference({'null', 'NONE', 'b@upi', 'Shop B'}), isEmpty);
          final known = savedB || !fails;
          expect(c.read(tenantProfileProvider).valueOrNull?['tax_mode'], known ? 'NONE' : null);
          expect(c.read(profileMemoryProvider).notice('B'), known ? isNull : contains('not loaded'));
        });
      }
    }
  }

  // Each check on its own: a newer read of the same shop, and a read landing in
  // the very moment the shop changes, before a new read has started. New sale and
  // Settings apart: asking which shop it is, one would stop the other's read.
  for (final (same, sale) in [(true, true), (true, false), (false, true), (false, false)]) {
    testWidgets('${sale ? 'New sale' : 'Settings'}: ${same ? 'an old read never undoes a newer one' : 'a late read of a shop left behind writes nothing'}', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final shop = StateProvider((_) => 'A');
      final asked = <String>[];
      final landing = Completer<void>();
      Future<Map<String, dynamic>?> read(String? id) async {
        asked.add('$id');
        final first = asked.length == 1;
        if (first) await landing.future;
        return {'tenant_id': id, 'name': 'Shop $id', 'tax_mode': first ? 'EXCLUSIVE' : 'INCLUSIVE'};
      }
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) {
          final id = ref.watch(shop);
          return TenantContext(
              userProfile: UserProfile(id: 'u', email: '', name: 'A', roles: ['OWNER'], tenantId: id),
              tenant: Tenant(id: id, name: id, slug: 's', plan: 'GROWTH', status: 'ACTIVE'));
        }),
        profileRowReaderProvider.overrideWithValue(read),
        saleProfileReaderProvider.overrideWithValue(read),
        registrationTypeReaderProvider.overrideWithValue((_) async => const {}),
      ]);
      addTearDown(c.dispose);
      await c.read(tenantContextProvider.future);
      final given = <String?>[];
      if (sale) {
        c.listen(tenantProfileProvider, (_, next) => given.add(next.valueOrNull?['tenant_id'] as String?));
      } else {
        c.listen(businessProfileProvider, (_, _) {});
      }
      await tester.pump(const Duration(seconds: 1));
      expect(asked, ['A']);
      if (same) {
        c.invalidate(sale ? tenantProfileProvider : businessProfileProvider);
      } else {
        c.read(shop.notifier).state = 'B';
        landing.complete();
      }
      await tester.pump(const Duration(milliseconds: 500));
      if (same) landing.complete();
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      final onPhone = (await OfflineContextCache.loadBusinessProfile('A'))?['tax_mode'];
      if (same) {
        final forSale = sale ? c.read(tenantProfileProvider).valueOrNull : null;
        final now = sale ? forSale!['tax_mode'] : c.read(businessProfileProvider).valueOrNull?.taxMode;
        // New sale keeps its copy on the phone, Settings in memory.
        final kept = sale ? onPhone : c.read(profileMemoryProvider).of('A')?['tax_mode'];
        expect((now, kept), ('INCLUSIVE', 'INCLUSIVE'));
      } else {
        expect((c.read(profileMemoryProvider).of('A'), onPhone), (null, null));
        expect(given, isNot(contains('A')));
      }
    });
  }

  // A read sent before a save lands after it, with the row from before.
  for (final reread in ['works', 'fails', 'is not asked for yet']) {
    testWidgets('an old read lands after a GST save (the new read $reread): the saved mode stays', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await OfflineContextCache.saveBusinessProfile('t1', {'name': 'S', 'tax_mode': 'EXCLUSIVE'});
      var reads = 0;
      Future<Map<String, dynamic>?> read(String? _) async {
        if (++reads <= 2) {
          await Future<void>.delayed(const Duration(seconds: 4));
          return {'tenant_id': 't1', 'name': 'S', 'tax_mode': 'EXCLUSIVE'};
        }
        if (reread == 'fails') throw Exception('Failed host lookup');
        return {'tenant_id': 't1', 'name': 'S', 'tax_mode': 'INCLUSIVE'};
      }
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => TenantContext(
            userProfile: UserProfile(id: 'u', email: '', name: 'A', roles: ['OWNER'], tenantId: 't1'),
            tenant: const Tenant(id: 't1', name: 'S', slug: 's', plan: 'GROWTH', status: 'ACTIVE'))),
        profileRowReaderProvider.overrideWithValue(read),
        saleProfileReaderProvider.overrideWithValue(read),
        registrationTypeReaderProvider.overrideWithValue((_) async => const {}),
      ]);
      addTearDown(c.dispose);
      c.listen(tenantProfileProvider, (_, _) {});
      await c.read(tenantContextProvider.future);
      c.listen(businessProfileProvider, (_, _) {});
      await tester.pump(const Duration(seconds: 1));
      expect(reads, 2);
      await c.read(profileMemoryProvider).confirm('t1', {'tax_mode': 'INCLUSIVE'});
      if (reread != 'is not asked for yet') {
        unawaited(refreshProfiles(c));
        await tester.pump(const Duration(milliseconds: 500));
        expect(c.read(tenantProfileProvider).valueOrNull?['tax_mode'], 'INCLUSIVE');
      }
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      expect(c.read(tenantProfileProvider).valueOrNull?['tax_mode'], 'INCLUSIVE');
      if (reread != 'fails') expect(c.read(businessProfileProvider).valueOrNull?.taxMode, 'INCLUSIVE');
      expect(c.read(profileMemoryProvider).of('t1')?['tax_mode'], reread == 'fails' ? null : 'INCLUSIVE');
      expect((await OfflineContextCache.loadBusinessProfile('t1'))?['tax_mode'], 'INCLUSIVE');
    });
  }

  // The real provider on an INCLUSIVE shop, second by second.
  group('New sale has the mode as early as this phone can know it', () {
    late ProviderContainer app;

    /// Opens with the main row after [rowAt] seconds (never: null) and the
    /// registration read never answering before its own 8 seconds. Returns
    /// what New sale held and whether the line showed, at each second.
    Future<List<(String?, bool)>> watch(WidgetTester tester,
        {String? saved, required int? rowAt, Map<String, dynamic>? Function()? row, int seconds = 14}) async {
      SharedPreferences.setMockInitialValues({});
      if (saved != null) await OfflineContextCache.saveBusinessProfile('t1', {'name': 'S', 'tax_mode': saved, 'gst_no': '29AAAAA0000A1Z5', 'gst_registration_type': 'REGULAR'});
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => TenantContext(
            userProfile: UserProfile(id: 'u', email: '', name: 'A', roles: ['OWNER'], tenantId: 't1'),
            tenant: const Tenant(id: 't1', name: 'S', slug: 's', plan: 'GROWTH', status: 'ACTIVE'))),
        saleProfileReaderProvider.overrideWithValue((_) async {
          if (rowAt == null) return Completer<Map<String, dynamic>?>().future.timeout(const Duration(seconds: 8));
          await Future<void>.delayed(Duration(seconds: rowAt));
          return row == null ? {'name': 'S', 'tax_mode': 'INCLUSIVE', 'gst_no': '29AAAAA0000A1Z5'} : row();
        }),
        registrationTypeReaderProvider.overrideWithValue((_) async {
          await Future<void>.delayed(const Duration(seconds: 8));
          return const {'gst_registration_type': 'COMPOSITION'};
        }),
      ]);
      addTearDown(c.dispose);
      c.listen(tenantProfileProvider, (_, _) {});
      final out = <(String?, bool)>[];
      await tester.pump(const Duration(milliseconds: 100));
      for (var s = 0; s <= seconds; s++) {
        out.add((c.read(tenantProfileProvider).valueOrNull?['tax_mode'] as String?, c.read(profileMemoryProvider).notice('t1') != null));
        // Never neither, once three seconds have gone.
        if (s > 3) expect(out.last.$1 != null || out.last.$2, isTrue, reason: 'second $s');
        await tester.pump(const Duration(seconds: 1));
      }
      app = c;
      return out;
    }

    testWidgets('a saved copy and a slow read: the saved mode at once, no line', (tester) async {
      final seen = await watch(tester, saved: 'INCLUSIVE', rowAt: 6);
      expect(seen.toSet(), {('INCLUSIVE', false)});
      expect(app.read(tenantProfileProvider).value?['gst_registration_type'], 'COMPOSITION');
    });

    testWidgets('the saved registration type is not shown before the server\'s: purchases never went by it', (tester) async {
      await watch(tester, saved: 'EXCLUSIVE', rowAt: 6, seconds: 3);
      final early = app.read(tenantProfileProvider).valueOrNull;
      expect((early?['tax_mode'], PurchaseGstShop.fromProfile(early).registration), ('EXCLUSIVE', GstRegistration.unregistered));
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(seconds: 10));
      expect(PurchaseGstShop.fromProfile(app.read(tenantProfileProvider).valueOrNull).registration, GstRegistration.composition);
    });

    testWidgets('a saved copy that is out of date gives way to the server\'s mode when the row lands', (tester) async {
      final seen = await watch(tester, saved: 'NONE', rowAt: 2);
      expect((seen[0].$1, seen[1].$1, seen[2].$1, seen[14].$1), ('NONE', 'NONE', 'INCLUSIVE', 'INCLUSIVE'));
    });

    testWidgets('no saved copy, the row at 1 s, the second read hanging: the mode at 1 s', (tester) async {
      final seen = await watch(tester, rowAt: 1);
      expect(seen[0], (null, false));
      expect(seen.skip(1).toSet(), {('INCLUSIVE', false)});
    });

    testWidgets('no saved copy, the row at 4 s: the line at 3 s, the mode at 4 s', (tester) async {
      final seen = await watch(tester, rowAt: 4);
      expect(seen[3], (null, true));
      expect(seen.skip(4).toSet(), {('INCLUSIVE', false)});
    });

    testWidgets('no saved copy and no answer: the line stays', (tester) async {
      final seen = await watch(tester, rowAt: null);
      expect(seen.skip(3).toSet(), {(null, true)});
    });

    testWidgets('the server has no profile for the shop: the line shows', (tester) async {
      final seen = await watch(tester, rowAt: 1, row: () => null);
      expect(seen.skip(1).toSet(), {(null, true)});
    });

    testWidgets('a purchase waits for the registration type, and asks no GST before it', (tester) async {
      await watch(tester, rowAt: 1, seconds: 3);
      expect(PurchaseGstShop.fromProfile(app.read(tenantProfileProvider).valueOrNull).registration, GstRegistration.unregistered);
      // Read once, the type stays on show while the profile is read again.
      late WidgetRef ref;
      await tester.pumpWidget(UncontrolledProviderScope(container: app, child: Consumer(builder: (_, r, _) { ref = r; return const SizedBox(); })));
      Map<String, dynamic>? whole;
      unawaited(wholeTenantProfile(ref).then((p) => whole = p));
      await tester.pump(const Duration(seconds: 1));
      expect(whole, isNull);
      await tester.pump(const Duration(seconds: 8));
      expect(whole?['gst_registration_type'], 'COMPOSITION');
      app.invalidate(tenantProfileProvider);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      final again = app.read(tenantProfileProvider).valueOrNull;
      expect((again?[kRegistrationPending], PurchaseGstShop.fromProfile(again).registration),
          (ProfileSource.server, GstRegistration.composition));
      await tester.pump(const Duration(seconds: 8));
    });
  });
}
