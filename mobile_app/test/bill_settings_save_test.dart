// The phone's "Invoice Template" switches save where the bill is drawn from:
// business_profile.bill_settings, one key at a time.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/presentation/invoice_template_screen.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';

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
    Future<void> open(WidgetTester tester, FakeRow row, {String role = 'OWNER'}) async {
      tester.view.physicalSize = const Size(1200, 3200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => TenantContext(
                userProfile: UserProfile(id: 'u1', email: '', name: 'A', roles: [role], tenantId: 't1'),
                tenant: const Tenant(id: 't1', name: 'Sample Traders', slug: 's', plan: 'GROWTH', status: 'ACTIVE'),
              )),
          businessProfileProvider.overrideWith((ref) async =>
              BusinessProfile.fromJson({'tenant_id': 't1', 'name': 'Sample Traders', 'phone': '0000000000', 'bill_settings': row.settings, 'tax_mode': row.taxMode})),
        ],
        child: MaterialApp(
          home: Consumer(builder: (context, ref, _) {
            ref.watch(tenantContextProvider);
            return InvoiceTemplateScreen(store: row.store);
          }),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('shows what the web saved and saves a tap into bill_settings', (tester) async {
      final row = FakeRow({'show_phone': false, 'paper_width': '58'});
      await open(tester, row);
      expect(find.text('7 of 8 on'), findsOneWidget);
      expect(find.textContaining('0000000000'), findsNothing);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pumpAndSettle();
      expect(row.settings, {'show_phone': false, 'paper_width': '58', 'show_upi': false});
      expect(find.text('6 of 8 on'), findsOneWidget);
    });

    testWidgets('a refused save says so and puts the switch back', (tester) async {
      final row = FakeRow(<String, dynamic>{})..refuse = true;
      await open(tester, row);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Not saved: the server refused it. Only the owner can change this.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('8 of 8 on'), findsOneWidget);
    });

    testWidgets('the GST mode is kept once the server has it', (tester) async {
      final row = FakeRow(null);
      await open(tester, row);
      await tester.tap(find.bySemanticsLabel('GST included'));
      await tester.pumpAndSettle();
      expect(row.taxMode, 'INCLUSIVE');
      expect(find.textContaining('already has GST in it'), findsOneWidget);
    });

    testWidgets('a refused GST mode is never shown as chosen', (tester) async {
      final row = FakeRow(null)..refuse = true;
      await open(tester, row);
      await tester.tap(find.bySemanticsLabel('No GST'));
      await tester.pump(const Duration(milliseconds: 1));
      // On its way: said so, and the old mode still shows.
      expect(find.text('Saving…'), findsOneWidget);
      expect(find.textContaining('GST is added on top'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Not saved: the server refused it. Only the owner can change this.'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(row.taxMode, 'EXCLUSIVE');
      expect(find.text('Saving…'), findsNothing);
      expect(find.textContaining('GST is added on top'), findsOneWidget);
    });

    testWidgets('a login the server would refuse sees the switches off limits', (tester) async {
      final row = FakeRow(<String, dynamic>{});
      await open(tester, row, role: 'STAFF');
      expect(find.text('Only the owner can change these.'), findsNWidgets(2));
      await tester.tap(find.bySemanticsLabel('No GST'), warnIfMissed: false);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pumpAndSettle();
      expect((row.writes, find.text('8 of 8 on').evaluate().length), (0, 1));
    });

    testWidgets('the owner sees no such line', (tester) async {
      await open(tester, FakeRow(null));
      expect(find.text('Only the owner can change these.'), findsNothing);
    });
  });
}
