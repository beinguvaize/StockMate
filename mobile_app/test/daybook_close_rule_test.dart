import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_service.dart' show SyncService, WaitingBill;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:supabase_flutter/supabase_flutter.dart';

const day = '2026-12-17';

const _owner = TenantContext(
  userProfile: UserProfile(
    id: 'U1',
    email: '',
    name: 'Owner',
    roles: ['OWNER'],
    tenantId: 'T1',
  ),
  tenant: Tenant(
    id: 'T1',
    name: 'Shop',
    slug: 'shop',
    plan: 'PRO',
    status: 'ACTIVE',
  ),
);

/// A made-up server with save_day_book's rule: a request id is written once,
/// and a closed day refuses a new one. [refuse] is the hint a close is refused
/// with. [loseAnswers] answers are lost after the write.
class Server {
  final seen = <String>{};
  final requests = <Map<String, dynamic>>[];
  bool closed = false;
  String? refuse;
  int posted = 0, loseAnswers = 0, listReads = 0;

  Future<http.Response> answer(http.Request req) async {
    http.Response say(int status, Object? body) => http.Response(
        jsonEncode(body), status,
        request: req, headers: {'content-type': 'application/json'});
    if (!req.url.path.endsWith('/rpc/save_day_book')) {
      fail('only the server function may write the day: ${req.method} ${req.url.path}');
    }
    final b = jsonDecode(req.body) as Map<String, dynamic>;
    requests.add(b);
    if (seen.add('${b['p_op_id']}')) {
      if (closed) {
        return say(400, {
          'code': 'P0001', 'hint': 'DAY_CLOSED',
          'message': 'This day is already closed. Nothing was changed.',
        });
      }
      if (refuse != null && b['p_action'] == 'CLOSE') {
        seen.remove('${b['p_op_id']}');
        return say(400, {'code': 'P0001', 'hint': refuse, 'message': 'refused'});
      }
      if (b['p_action'] == 'CLOSE') {
        closed = true;
        if (b['p_physical'] != null && b['p_physical'] != b['p_closing']) posted++;
      }
    }
    if (loseAnswers > 0) {
      loseAnswers--;
      throw http.ClientException('Connection closed before full header was received');
    }
    return say(200, {'duplicate': false});
  }
}

/// The writes of the screen, kept; [refuse] is the hint they are refused with.
class _Saves extends Fake implements DaybookRepository {
  final requests = <Map<String, dynamic>>[];
  String? refuse;
  @override
  Future<String?> stillOwed(String tenantId) async => null;
  @override
  Future<String?> refusedEntries(String tenantId, String date, {required double opening}) async => null;
  @override
  Future<void> saveDay(Map<String, dynamic> request, {required String opId}) async {
    requests.add(request);
    if (refuse != null) throw PostgrestException(message: 'refused', code: 'P0001', hint: refuse);
  }
}

class _NoBills extends Fake implements SyncService {
  @override
  Future<List<WaitingBill>> waitingBills() async => const [];
}

void main() {
  (ProviderContainer, DaybookMutations) shop(Server server) {
    final client = SupabaseClient('http://standin.localhost', 'standin-key',
        httpClient: MockClient(server.answer));
    addTearDown(client.dispose);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => _owner),
      daybookRepositoryProvider.overrideWithValue(DaybookRepository(client)),
      dayBookListProvider.overrideWith((ref) async {
        server.listReads++;
        return const <DayBookRecord>[];
      }),
    ]);
    addTearDown(c.dispose);
    c.listen(dayBookListProvider, (_, _) {});
    return (c, c.read(daybookMutationsProvider.notifier));
  }

  final ledger = computeDayBookLedger(
    date: day, openingBal: 1000, isLocked: false, rec: null, hasOpening: true,
    purchaseLedger: const [], sales: const [], expenses: const [], collections: const [],
    purchases: const [], saleLedger: const [], refunds: const [], stamp: 'S1',
  );

  test('a close goes to the server function with its figures', () async {
    final s = Server();
    final (_, book) = shop(s);
    await book.closeDay(date: day, ledger: ledger, physicalCash: 990);
    final r = s.requests.single;
    expect([r['p_action'], r['p_date'], r['p_opening'], r['p_closing'], r['p_physical']],
        ['CLOSE', day, 1000, 1000, 990]);
    expect(s.posted, 1);
  });

  test('the answer was lost: pressed again, it is the same request and is posted once', () async {
    final s = Server()..loseAnswers = 1;
    final (_, book) = shop(s);
    Object? failure;
    try {
      await book.closeDay(date: day, ledger: ledger, physicalCash: 990);
    } catch (e) {
      failure = e;
    }
    expect(dayBookFailureWords(failure!), startsWith('Could not confirm it was saved. Press it again'));
    await book.closeDay(date: day, ledger: ledger, physicalCash: 990);
    expect(s.requests.map((r) => r['p_op_id']).toSet(), hasLength(1));
    expect(s.posted, 1);
  });

  test('another count is another request; so is the same one after it was saved', () async {
    final s = Server()..loseAnswers = 1;
    final (_, book) = shop(s);
    Future<void> count(double v) => book.savePhysicalCash(
        date: day, physical: v, closingBal: 1000, openingBal: 1000);
    await expectLater(count(900), throwsA(anything));
    await count(950);
    await count(950);
    expect(s.requests.map((r) => r['p_op_id']).toSet(), hasLength(3));
  });

  test('closed on another device: said plainly, nothing posted, and the day is read again', () async {
    final s = Server()..closed = true;
    final (c, book) = shop(s);
    await c.read(dayBookListProvider.future);
    Object? failure;
    try {
      await book.closeDay(date: day, ledger: ledger, physicalCash: 990);
    } catch (e) {
      failure = e;
    }
    expect(dayBookFailureWords(failure!), 'This day was already closed on another device. Nothing was changed.');
    await c.read(dayBookListProvider.future);
    expect([s.posted, s.listReads], [0, 2]);
  });

  test('a refusal never shows the raw error', () {
    final words = dayBookFailureWords(const PostgrestException(
        message: 'deadlock detected', code: '40P01'));
    expect(words, contains('SRV-02'));
    expect(words, isNot(contains('deadlock')));
  });

  test('a close sends what the server said the day held when it was read', () async {
    final s = Server();
    final (_, book) = shop(s);
    await book.closeDay(date: day, ledger: ledger, countCleared: true);
    final r = s.requests.single;
    expect([r['p_seen'], r['p_physical'], r['p_count_cleared']], ['S1', null, true]);
  });

  for (final (hint, words) in [
    ('OPENING_CHANGED', 'The opening balance changed since this page read it, so the day was not closed. Check the figures and close again.'),
    ('DAY_CHANGED', 'A bill, a payment, an expense or a cash count was saved while you were closing, so the day was not closed. Check the figures and press Close again.'),
  ]) {
    test('$hint: said plainly, and the day is read again', () async {
      final s = Server()..refuse = hint;
      final (c, book) = shop(s);
      await c.read(dayBookListProvider.future);
      Object? failure;
      try {
        await book.closeDay(date: day, ledger: ledger, physicalCash: 990);
      } catch (e) {
        failure = e;
      }
      expect(dayBookFailureWords(failure!), words);
      await c.read(dayBookListProvider.future);
      expect([s.posted, s.listReads], [0, 2]);
    });
  }

  test('no internet: an opening and a count are refused in plain words, and nothing is kept to send later', () async {
    final client = SupabaseClient('http://standin.localhost', 'standin-key',
        httpClient: MockClient((r) async => throw const SocketException('Failed host lookup: standin.localhost')));
    addTearDown(client.dispose);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => _owner),
      daybookRepositoryProvider.overrideWithValue(DaybookRepository(client)),
    ]);
    addTearDown(c.dispose);
    final book = c.read(daybookMutationsProvider.notifier);
    for (final save in [
      () => book.saveOpening(date: day, amount: 5),
      () => book.savePhysicalCash(date: day, physical: 5, closingBal: 5, openingBal: 5),
    ]) {
      Object? failure;
      try {
        await save();
      } catch (e) {
        failure = e;
      }
      expect(dayBookFailureWords(failure!),
          'Your phone is offline. The day was not sent, so nothing changed in the books. Connect to the internet and try again. (NET-01)');
    }
  });

  test('the day is asked for before its rows are read, and again after a save', () async {
    final paths = <String>[];
    final client = SupabaseClient('http://standin.localhost', 'standin-key',
        httpClient: MockClient((req) async {
      final what = req.url.pathSegments.last;
      paths.add(what);
      return http.Response(
          what == 'day_book_stamp'
              ? jsonEncode('S${paths.where((p) => p == 'day_book_stamp').length}')
              : what == 'save_day_book' ? '{}' : '[]',
          200, request: req, headers: {'content-type': 'application/json'});
    }));
    addTearDown(client.dispose);
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => _owner),
      daybookRepositoryProvider.overrideWithValue(DaybookRepository(client)),
    ]);
    addTearDown(c.dispose);
    c.listen(dayLedgerProvider(day), (_, _) {});
    expect((await c.read(dayLedgerProvider(day).future)).stamp, 'S1');
    expect(paths.indexOf('day_book_stamp'), lessThan(paths.indexOf('sales')));
    for (final save in [
      () => c.read(daybookMutationsProvider.notifier).saveOpening(date: day, amount: 5),
      () => c.read(daybookMutationsProvider.notifier).savePhysicalCash(
          date: day, physical: 5, closingBal: 5, openingBal: 5),
    ]) {
      final before = paths.where((p) => p == 'day_book_stamp').length;
      await save();
      final after = await c.read(dayLedgerProvider(day).future);
      expect(after.stamp, 'S${before + 1}');
    }
  });

  test("the day's row is read after its stamp: a count saved after the list was read is the one shown and closed", () async {
    final paths = <String>[];
    final client = SupabaseClient('http://standin.localhost', 'standin-key',
        httpClient: MockClient((req) async {
      final what = req.url.pathSegments.last;
      paths.add(what);
      return http.Response(
          what == 'day_book_stamp'
              ? '"with 480"'
              : what == 'day_book'
                  ? jsonEncode([{'id': 'D', 'tenant_id': 'T1', 'date': day, 'opening_balance': 500, 'physical_cash': 480, 'variance': -20}])
                  : '[]',
          200, request: req, headers: {'content-type': 'application/json'});
    }));
    addTearDown(client.dispose);
    // Read before the other device saved 480.
    final list = [
      DayBookRecord.fromMap({'id': 'D', 'tenant_id': 'T1', 'date': day, 'opening_balance': 500, 'physical_cash': 510, 'variance': 10}),
    ];
    for (final old in [list, const <DayBookRecord>[]]) {
      paths.clear();
      final l = await DaybookRepository(client).buildLedger(tenantId: 'T1', date: day, dayBookList: old);
      expect([l.savedPhysicalCash, l.savedVariance, l.stamp], [480, -20, 'with 480']);
      expect(paths.indexOf('day_book'), greaterThan(paths.indexOf('day_book_stamp')));
    }
  });

  // ── the screen ──────────────────────────────────────────────────────────
  Future<void> show(WidgetTester t, _Saves s, DayBookLedger Function() read) async {
    t.view.physicalSize = const Size(1200, 6000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        selectedDayBookDateProvider.overrideWith((ref) => day),
        syncServiceProvider.overrideWithValue(_NoBills()),
        tenantContextProvider.overrideWith((ref) async => _owner),
        daybookRepositoryProvider.overrideWithValue(s),
        dayBookListProvider.overrideWith((ref) async => const <DayBookRecord>[]),
        dayLedgerProvider.overrideWith((ref, date) async => read()),
      ],
      child: const MaterialApp(home: DayBookScreen()),
    ));
    await settle(t);
  }

  DayBookLedger at(double opening, {double? counted}) => computeDayBookLedger(
        date: day, openingBal: opening, isLocked: false, hasOpening: true,
        rec: DayBookRecord(
            id: 'D', tenantId: 'T1', date: day, openingBalance: opening,
            closingBalance: 0, totalSales: 0, totalExpenses: 0,
            physicalCash: counted, isClosed: false),
        purchaseLedger: const [], sales: const [], expenses: const [], collections: const [],
        purchases: const [], saleLedger: const [], refunds: const [], stamp: 'S1',
      );

  for (final (book, typed, words) in [
    (4.35, '4.36', 'Cash over · + ₹0.01'),
    (4.36, '4.35', 'Cash short · ₹0.01'),
    (1000.0, '1000.40', 'Cash over · + ₹0.40'),
    (1000.0, '990', 'Cash short · ₹10'),
    (0.3, '0.3', 'Balanced · no difference'),
  ]) {
    testWidgets('book $book, counted $typed: $words', (t) async {
      await show(t, _Saves(), () => at(book));
      await t.enterText(find.byType(TextField).last, typed);
      await t.pump();
      expect(find.text(words), findsOneWidget);
    });
  }

  testWidgets('the largest text on a small phone: the late line wraps, it is not cut', (t) async {
    await show(t, _Saves(), () => computeDayBookLedger(
        date: day, openingBal: 1200, lateCash: 1234567, isLocked: false, rec: null, hasOpening: true,
        purchaseLedger: const [], sales: const [], expenses: const [], collections: const [],
        purchases: const [], saleLedger: const [], refunds: const [], stamp: 'S1'));
    t.view.physicalSize = const Size(360 * 3, 3000 * 3);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pump();
    t.takeException(); // the figure rows are too narrow for the test font
    final line = t.renderObject<RenderParagraph>(
        find.descendant(of: find.text('Arrived after the close'), matching: find.byType(RichText)));
    expect([line.maxLines, line.didExceedMaxLines], [null, false]);
    expect(line.size.height, greaterThan(40));
  });

  testWidgets('an opening says what the page read; from an old page it is refused in plain words', (t) async {
    final s = _Saves()..refuse = 'DAY_CHANGED';
    await show(t, s, () => computeDayBookLedger(
        date: day, openingBal: 0, isLocked: false, rec: null, hasOpening: false,
        purchaseLedger: const [], sales: const [], expenses: const [], collections: const [],
        purchases: const [], saleLedger: const [], refunds: const [], stamp: 'S${s.requests.length + 1}'));
    Future<void> save() async {
      await t.tap(find.text('Save opening'));
      await settle(t);
    }
    await t.enterText(find.byType(TextField).first, '120');
    await save();
    expect(find.text('The day changed since this page read it, so nothing was saved. Check the figures and save again.'), findsOneWidget);
    s.refuse = null;
    await save(); // the amount is still there, and the day was read again
    expect([for (final r in s.requests) [r['p_action'], r['p_opening'], r['p_seen']]],
        [['OPENING', 120, 'S1'], ['OPENING', 120, 'S2']]);
  });

  testWidgets('a count on a day with a row does not', (t) async {
    final s = _Saves();
    await show(t, s, () => at(1000));
    await t.enterText(find.byType(TextField).last, '990');
    await t.pump();
    await t.tap(find.text('Save count'));
    await settle(t);
    expect([s.requests.single['p_action'], s.requests.single.containsKey('p_seen')], ['COUNT', false]);
  });

  testWidgets('cash that arrived after the close: its line, and its words under the count; none, no line', (t) async {
    DayBookLedger late(double cash) => computeDayBookLedger(
          date: day, openingBal: 1200, lateCash: cash, openingIsCarried: true, isLocked: false, rec: null, hasOpening: true,
          lastClosed: DayBookRecord(
              id: 'D', tenantId: 'T1', date: '2026-12-16', openingBalance: 0, closingBalance: 1000, totalSales: 0,
              totalExpenses: 0, physicalCash: 1200, variance: 200, isClosed: true),
          purchaseLedger: const [], sales: const [], expenses: const [], collections: const [],
          purchases: const [], saleLedger: const [], refunds: const [], stamp: 'S1',
        );
    await show(t, _Saves(), () => late(200));
    expect(find.text('Arrived after the close'), findsOneWidget);
    expect(find.text('+ ₹200'), findsOneWidget);
    expect(find.textContaining('Wed, 16 Dec was counted ₹200 over. This cash was probably in the drawer then'), findsOneWidget);
    await t.enterText(find.byType(TextField).last, '1200');
    await t.pump();
    expect(find.text('Same amount as the ₹200 over on Wed, 16 Dec. The two probably cancel out. If not, check the cash.'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await show(t, _Saves(), () => late(0));
    expect(find.text('Arrived after the close'), findsNothing);
  });

  const posts = 'This difference will also be posted to the cash account.';
  Future<void> lock(WidgetTester t) async {
    t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
    await settle(t);
  }

  testWidgets('closing with a difference says it will be posted', (t) async {
    final s = _Saves();
    await show(t, s, () => at(1000, counted: 990));
    await lock(t);
    expect(find.text(posts), findsOneWidget);
    await t.tap(find.text('Lock day'));
    await settle(t);
    expect([s.requests.single['p_physical'], s.requests.single['p_count_cleared']], [990, false]);
  });

  testWidgets('closing with none does not', (t) async {
    await show(t, _Saves(), () => at(1000, counted: 1000));
    await lock(t);
    expect(find.text('Lock day'), findsOneWidget);
    expect(find.text(posts), findsNothing);
  });

  testWidgets('a saved count taken out is sent as cleared', (t) async {
    final s = _Saves();
    await show(t, s, () => at(1000, counted: 990));
    await t.enterText(find.byType(TextField).last, '');
    await t.pump();
    await lock(t);
    expect(find.text('Not counted'), findsOneWidget);
    await t.tap(find.text('Lock day'));
    await settle(t);
    expect([s.requests.single['p_physical'], s.requests.single['p_count_cleared']], [null, true]);
  });

  testWidgets('a count saved on another device fills the field, never over typing', (t) async {
    final s = _Saves()..refuse = 'DAY_CHANGED';
    var now = at(1000);
    await show(t, s, () => now);
    String field() => t.widget<TextField>(find.byType(TextField).last).controller!.text;
    Future<void> closeRefused() async {
      await lock(t);
      await t.tap(find.text('Lock day'));
      await settle(t);
    }
    now = at(1000, counted: 990);
    await closeRefused();
    expect([field(), s.requests.last['p_count_cleared']], ['990', false]);
    await t.enterText(find.byType(TextField).last, '995');
    now = at(1000, counted: 980);
    await closeRefused();
    expect(field(), '995');
  });
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}
