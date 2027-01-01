import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// A day whose refunds or sale cash book could not be read is not complete:
// it cannot be closed. Made-up figures.
const today = '2026-12-17';

/// The day, with the read of [failing] answering [status] and [code].
Future<DayBookLedger> day({String? failing, String code = 'XX000', Map<String, dynamic> row = const {}}) async {
  final client = SupabaseClient('http://standin.localhost', 'standin-key',
      httpClient: MockClient((req) async {
    if (req.url.pathSegments.last == failing) {
      return http.Response(jsonEncode({'message': 'down', 'code': code}), 400,
          request: req, headers: {'content-type': 'application/json'});
    }
    return http.Response(
        req.url.pathSegments.last == 'day_book'
            ? jsonEncode([{'id': 'DB', 'tenant_id': 't1', 'date': today, 'opening_balance': 1000, ...row}])
            : '[]',
        200,
        request: req, headers: {'content-type': 'application/json'});
  }));
  addTearDown(client.dispose);
  return DaybookRepository(client).buildLedger(
    tenantId: 't1',
    date: today,
    dayBookList: [
      DayBookRecord.fromMap(
          {'id': 'DB', 'tenant_id': 't1', 'date': today, 'opening_balance': 1000}),
    ],
  );
}

/// The day when a main read (supplier payments among them) failed: the saved copy.
Future<DayBookLedger> cachedDay() async => computeDayBookLedger(
      date: today,
      openingBal: 1000,
      isLocked: false,
      rec: null,
      hasOpening: true,
      purchaseLedger: const [],
      sales: const [],
      expenses: const [],
      collections: const [],
      purchases: const [],
      saleLedger: const [],
      refunds: const [],
      servedFromCache: true,
    );

void main() {
  test('a day read in full is complete', () async {
    expect((await day()).fromCache, false);
  });

  test("the day's own row unread: shown from the list, not complete", () async {
    final l = await day(failing: 'day_book');
    expect([l.openingBal, l.dayUnknown, l.fromCache], [1000, false, true]);
  });

  test('refunds unread: not complete', () async {
    final l = await day(failing: 'client_refunds');
    expect([l.fromCache, l.refundsRead], [true, false]);
  });

  test('the sale cash book unread: not complete', () async {
    expect((await day(failing: 'account_transactions')).fromCache, true);
  });

  test('a server with no refunds table has no refunds: complete', () async {
    expect((await day(failing: 'client_refunds', code: 'PGRST205')).fromCache, false);
  });

  test('late cash unread: not complete, and the stamp, which has it, is not handed on', () async {
    final l = await day(failing: 'day_book_late_cash');
    expect([l.fromCache, l.stamp, l.lateUnread], [false, null, true]);
  });

  test('late cash unread of a closed day: its own row has it', () async {
    for (final (kept, late) in [(200, 200), (null, 0)]) {
      final l = await day(failing: 'day_book_late_cash', row: {'is_closed': true, 'late_cash': kept});
      expect([l.lateCash, l.closingBal, l.lateUnread], [late, 1000 + late, false]);
    }
  });

  test('a server without late cash: complete', () async {
    final l = await day(failing: 'day_book_late_cash', code: 'PGRST202');
    expect([l.fromCache, l.lateCash], [false, 0]);
  });

  for (final failing in [null, 'day_book', 'day_book_late_cash', 'client_refunds', 'account_transactions']) {
    testWidgets('the lock slide, ${failing ?? 'all'} unread', (tester) async {
      final late = failing == 'day_book_late_cash';
      tester.view.physicalSize = const Size(1200, 6000);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final ledger = (await tester.runAsync(() => day(failing: failing)))!;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          dayBookListProvider.overrideWith((ref) async => const <DayBookRecord>[]),
          dayLedgerProvider.overrideWith((ref, date) async => ledger),
        ],
        child: const MaterialApp(home: DayBookScreen()),
      ));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(BlSlide), failing == null ? findsOneWidget : findsNothing);
      expect(find.textContaining('Reconnect to close this day'),
          failing == null || late ? findsNothing : findsOneWidget);
      expect(find.text('Showing the last synced data'), failing == null || late ? findsNothing : findsOneWidget);
      expect(find.text('Cash that arrived after the close could not be read'), late ? findsOneWidget : findsNothing);
      expect(find.textContaining('This day cannot be closed until'), late ? findsOneWidget : findsNothing);
      expect(find.text('Try again'), late ? findsNWidgets(2) : findsNothing);
    });
  }

  // The saved count stores a difference against the closing, so it needs the
  // complete day too.
  for (final failing in [null, 'supplier_payments', 'day_book_late_cash', 'client_refunds', 'account_transactions']) {
    testWidgets('Save count, ${failing ?? 'all'} unread', (tester) async {
      tester.view.physicalSize = const Size(1200, 6000);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      // A main read that fails needs a saved copy to fall back on; without one
      // the flag is set by hand, as the cached day has it.
      final ledger = (await tester.runAsync(() => failing == 'supplier_payments'
          ? cachedDay()
          : day(failing: failing)))!;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          dayBookListProvider.overrideWith((ref) async => const <DayBookRecord>[]),
          dayLedgerProvider.overrideWith((ref, date) async => ledger),
        ],
        child: const MaterialApp(home: DayBookScreen()),
      ));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.enterText(find.byType(TextField).last, '750');
      await tester.pump();
      expect(find.text('Save count'), failing == null ? findsOneWidget : findsNothing);
      if (failing == 'day_book_late_cash') {
        expect(find.textContaining('Cash short'), findsNothing);
        expect(find.textContaining('The difference is shown once'), findsOneWidget);
      }
    });
  }
}
