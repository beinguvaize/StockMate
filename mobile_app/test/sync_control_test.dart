// One sync control and sheet (phone canvas boards phsync-01 … phsync-06):
// the Dashboard line and the tab pill in every state, the sheet in its
// synced / not sent / bills waiting states, owner vs staff on the two
// shop-wide settings, Not sent → Sales on this phone, and Sync now / Send
// now each calling the existing action exactly once.

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/offline_allowance.dart';
import 'package:mobile_app/core/auth/offline_guard.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/offline_sales_ui.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart' show UnsyncedOp;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_control.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/features/dashboard/presentation/widgets/dash_canvas.dart';
import 'package:mobile_app/features/settings/presentation/sync_settings_sheets.dart';
import 'package:mobile_app/features/settings/presentation/sync_sheet.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';

import 'shop_sync_settings_test.dart' show FakeStore, ctxFor;
import 'support/fake_sync_transport.dart';
import 'sync_settings_ui_test.dart' show FakeBillSender, QuietSyncService, t0, testUi;

/// The offline limit as a board shows it (no timers, no saved state).
class FakeLimit extends StateNotifier<OfflineLimit> implements OfflineLimitController {
  FakeLimit(super.s);
  int checks = 0;
  int ticks = 0;
  @override
  Future<void> checkNow() async => checks++;
  @override
  Future<void> tick() async => ticks++;
  @override
  void guardNewMoney() {}
  @override
  Future<void> recordOnline(Tenant t) async {}
}

const _day = 24 * 60 * 60 * 1000;

/// Offline on an ENTERPRISE shop (30 days), last checked [ago] ms before t0.
OfflineLimit offlineFor(int ago, {bool offline = true}) {
  final now = t0.millisecondsSinceEpoch;
  return OfflineLimit(
    check: OfflineCheck(validatedAt: now - ago, plan: 'ENTERPRISE', status: 'ACTIVE'),
    now: now,
    maxSeen: now,
    offline: offline,
  );
}

/// Sync now / Send now, counted.
class FakeSyncActions implements SyncActions {
  int syncs = 0;
  int sends = 0;
  SyncNowResult syncResult = const SyncNowResult(left: 0, reached: true);
  FlushResult sendResult = const FlushResult(sent: 1);
  Object? throwOnSync;

  @override
  Future<SyncNowResult> syncNow() async {
    syncs++;
    if (throwOnSync != null) throw throwOnSync!;
    return syncResult;
  }

  @override
  Future<FlushResult> sendNow() async {
    sends++;
    return sendResult;
  }
}

SyncControlState st({
  bool offline = false,
  int refused = 0,
  int refusedBills = 0,
  int waitingBills = 0,
  int pending = 0,
  bool syncing = false,
  SyncMode syncMode = SyncMode.tenMinutes,
  DateTime? lastRefresh,
  DateTime? nextSendAt,
  String role = 'Owner',
}) =>
    SyncControlState.of(
      offline: offline,
      refused: refused,
      refusedBills: refusedBills,
      waitingBills: waitingBills,
      pending: pending,
      syncing: syncing,
      syncMode: syncMode,
      sendMode: waitingBills > 0 ? SendBillsMode.tenMinutes : SendBillsMode.atOnce,
      lastRefresh: lastRefresh,
      now: t0,
      nextSendAt: nextSendAt,
      role: role,
    );

void main() {
  group('the state, in every case (phsync-03)', () {
    test('up to date, timed: Owner · Updated 2 min ago on grey; pill Synced', () {
      final s = st(lastRefresh: t0.subtract(const Duration(minutes: 2)));
      expect(s.kind, SyncControlKind.upToDate);
      expect(s.lineText, 'Owner · Updated 2 min ago');
      expect(s.pillText, 'Synced');
      expect(s.tone, SyncTone.grey);
    });

    test('up to date, pull-down only: green Synced', () {
      final s = st(syncMode: SyncMode.manual, lastRefresh: t0);
      expect(s.lineText, 'Owner · Synced');
      expect(s.tone, SyncTone.green);
    });

    test('syncing', () {
      final s = st(syncing: true, pending: 3);
      expect(s.kind, SyncControlKind.syncing);
      expect(s.lineText, 'Syncing');
      expect(s.pillText, 'Syncing');
      expect(s.tone, SyncTone.amber);
    });

    test('waiting to send: 3 waiting to send / 3 to send', () {
      final s = st(pending: 3);
      expect(s.lineText, '3 waiting to send');
      expect(s.pillText, '3 to send');
      expect(s.tone, SyncTone.amber);
    });

    test('bills held: 7 bills waiting · sends in 4 min / 7 bills waiting', () {
      final s = st(waitingBills: 7, nextSendAt: t0.add(const Duration(minutes: 4)));
      expect(s.kind, SyncControlKind.billsHeld);
      expect(s.lineText, '7 bills waiting · sends in 4 min');
      expect(s.pillText, '7 bills waiting');
      expect(s.tone, SyncTone.amber);
    });

    test('offline with nothing waiting is grey, not red', () {
      final s = st(offline: true);
      expect(s.lineText, 'Offline');
      expect(s.pillText, 'Offline');
      expect(s.tone, SyncTone.grey);
    });

    test('offline with changes waiting is amber', () {
      final s = st(offline: true, pending: 2);
      expect(s.lineText, 'Offline · 2 waiting');
      expect(s.pillText, 'Offline · 2 waiting');
      expect(s.tone, SyncTone.amber);
    });

    test('not sent wins over everything and is red', () {
      final s = st(refused: 2, refusedBills: 2, offline: true, pending: 4, waitingBills: 3);
      expect(s.kind, SyncControlKind.notSent);
      expect(s.lineText, '2 bills not sent');
      expect(s.pillText, '2 bills not sent');
      expect(s.tone, SyncTone.red);
    });

    test('a refused change that is not a bill: 1 change not sent', () {
      expect(st(refused: 1).lineText, '1 change not sent');
    });

    test('the waiting change carries its support code; unconfirmed is never "Not saved"', () {
      expect(SyncActions.queuedCode(null).code, 'SYNC-01');
      expect(SyncActions.queuedCode('Sign in again to send').code, 'SYNC-04');
      final u = SyncActions.queuedCode(SyncService.kUnconfirmed);
      expect(u.code, 'SYNC-02');
      expect(u.outcome, ErrorOutcome.mayHaveSaved);
    });
  });

  late AppDatabase db;
  late QuietSyncService svc;
  late FakeBillSender sender;
  late FakeSyncActions actions;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.connect(NativeDatabase.memory());
    svc = QuietSyncService(db, transport: FakeSyncTransport(online: true), autoStart: false);
    sender = FakeBillSender(svc);
    actions = FakeSyncActions();
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  final owner = ctxFor(['OWNER']);
  final staff = ctxFor(['STAFF']);

  List<Override> base(
    TenantContext ctx, {
    ShopSyncSettings settings = ShopSyncSettings.defaults,
    bool offline = false,
    int pending = 0,
    int refused = 0,
    int refusedBills = 0,
    int followUps = 0,
    bool syncing = false,
    DateTime? lastRefresh,
  }) =>
      [
        tenantContextProvider.overrideWith((ref) async => ctx),
        shopSettingsStoreProvider.overrideWithValue(FakeStore()),
        shopSyncSettingsProvider.overrideWith((ref) => Stream.value(settings)),
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        billSenderProvider.overrideWith((ref) => sender),
        connectivityProvider.overrideWith((ref) =>
            Stream.value(offline ? ConnectivityResult.none : ConnectivityResult.wifi)),
        pendingSyncCountProvider.overrideWith((ref) => Stream.value(pending)),
        refusedJobCountProvider.overrideWith((ref) => Stream.value(refused)),
        refusedBillCountProvider.overrideWith((ref) => Stream.value(refusedBills)),
        billFollowUpCountProvider.overrideWith((ref) => Stream.value(followUps)),
        syncBusyProvider.overrideWith((ref) => syncing),
        minuteTickProvider.overrideWith((ref) => Stream.value(t0)),
        lastRefreshProvider.overrideWith((ref) => Stream.value(lastRefresh)),
        syncActionsProvider.overrideWithValue(actions),
        outboxSalesProvider.overrideWith((ref) => Stream.value(const <UnsyncedOp>[])),
        syncOnlineProvider.overrideWith((ref) => Stream.value(!offline)),
      ];

  Future<void> pump(WidgetTester tester, Widget w, List<Override> o) async {
    await tester.pumpWidget(ProviderScope(
        overrides: o, child: MaterialApp(home: Scaffold(body: w))));
    await tester.pump();
    await tester.pump();
  }

  Future<void> openSheet(WidgetTester tester, List<Override> o) async {
    late BuildContext host;
    await pump(tester, Builder(builder: (c) {
      host = c;
      return const SizedBox();
    }), o);
    SyncSheet.show(host);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  String text(WidgetTester t, String key) => t.widget<Text>(find.byKey(Key(key))).data!;

  group('Dashboard line (phsync-01)', () {
    Widget header() => DashHeader(onMenu: () {}, onBell: () {});

    testUi('one tappable control with the state words; opens the sheet', (tester) async {
      await pump(tester, header(),
          base(owner, lastRefresh: t0.subtract(const Duration(minutes: 2))));
      expect(text(tester, 'dash-sync-line'), 'Owner · Updated 2 min ago');
      expect(find.text(SyncStrings.refresh), findsNothing);
      await tester.tap(find.byKey(const Key('dash-sync-control')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SyncSheet), findsOneWidget);
      expect(actions.syncs, 0); // opening the sheet does not sync
    });

    testUi('waiting to send', (tester) async {
      await pump(tester, header(), base(owner, pending: 3));
      expect(text(tester, 'dash-sync-line'), '3 waiting to send');
    });

    testUi('syncing', (tester) async {
      await pump(tester, header(), base(owner, syncing: true));
      expect(text(tester, 'dash-sync-line'), 'Syncing');
      expect(find.byKey(const Key('sync-ring')), findsOneWidget);
    });

    // Since phoff-01 the offline line always carries the days left (a fresh
    // online check in this harness gives a trial 30 days).
    testUi('offline, nothing waiting: grey Offline · 30 days left', (tester) async {
      await pump(tester, header(), base(owner, offline: true));
      expect(text(tester, 'dash-sync-line'), 'Offline · 30 days left');
      final t = tester.widget<Text>(find.byKey(const Key('dash-sync-line')));
      expect(t.style!.color, SyncTone.grey.lineText);
    });

    testUi('offline with changes, many days left: grey days left (phoff-01)', (tester) async {
      await pump(tester, header(), base(owner, offline: true, pending: 2));
      expect(text(tester, 'dash-sync-line'), 'Offline · 30 days left');
      final t = tester.widget<Text>(find.byKey(const Key('dash-sync-line')));
      expect(t.style!.color, SyncTone.grey.lineText);
    });

    testUi('not sent: red 2 bills not sent', (tester) async {
      await pump(tester, header(), base(owner, refused: 2, refusedBills: 2));
      expect(text(tester, 'dash-sync-line'), '2 bills not sent');
      final t = tester.widget<Text>(find.byKey(const Key('dash-sync-line')));
      expect(t.style!.color, Bl.redDeep);
    });

    testUi('a screen reader hears the state and that it opens sync', (tester) async {
      final h = tester.ensureSemantics();
      await pump(tester, header(), base(owner, pending: 3));
      expect(find.bySemanticsLabel('3 waiting to send. ${SyncStrings.openSync}'), findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('dash-sync-control'))).height,
          greaterThanOrEqualTo(30));
      h.dispose();
    });
  });

  group('Tab pill (phsync-02)', () {
    final cases = <String, List<Override> Function()>{
      'Synced': () => base(owner, lastRefresh: t0),
      'Syncing': () => base(owner, syncing: true),
      '3 to send': () => base(owner, pending: 3),
      'Offline · 30 days': () => base(owner, offline: true),
      'Offline · 2 waiting': () => base(owner, offline: true, pending: 2),
      '2 bills not sent': () => base(owner, refused: 2, refusedBills: 2),
    };
    for (final c in cases.entries) {
      testUi('"${c.key}", and a tap opens the sheet', (tester) async {
        await pump(tester, const SyncStatusPill(), c.value());
        expect(text(tester, 'sync-pill-text'), c.key);
        await tester.tap(find.byType(SyncStatusPill));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byType(SyncSheet), findsOneWidget);
        expect(find.byType(UnsyncedSalesSheet), findsNothing);
        expect(actions.syncs, 0);
      });
    }

    testUi('7 bills waiting', (tester) async {
      sender.count = 7;
      await pump(tester, const SyncStatusPill(), base(owner, pending: 7));
      expect(text(tester, 'sync-pill-text'), '7 bills waiting');
    });

    testUi('offline grey, not red', (tester) async {
      await pump(tester, const SyncStatusPill(), base(owner, offline: true));
      final box = tester.widget<Container>(find.byKey(const Key('sync-pill')));
      expect((box.decoration as BoxDecoration).color, SyncTone.grey.pillBg);
    });

    testUi('the tap area is 48dp high', (tester) async {
      await pump(tester, const SyncStatusPill(), base(owner));
      expect(tester.getSize(find.byType(SyncStatusPill)).height, greaterThanOrEqualTo(48));
    });
  });

  group('Sheet: synced (phsync-04)', () {
    testUi('status, last updated, 0 waiting, both settings, note, Sync now', (tester) async {
      await openSheet(tester, base(owner, lastRefresh: t0.subtract(const Duration(minutes: 2))));
      expect(text(tester, 'sync-sheet-title'), 'Synced');
      expect(find.text(SyncStrings.online), findsOneWidget);
      expect(find.text('4:50 pm · 2 min ago'), findsOneWidget);
      expect(text(tester, 'sync-sheet-waiting'), '0');
      expect(find.text('Every 10 minutes'), findsOneWidget);
      expect(find.text('At once'), findsOneWidget);
      expect(find.text(SyncStrings.pullDownNote), findsOneWidget);
      expect(find.byKey(const Key('sync-sheet-sync-now')), findsOneWidget);
      expect(find.byKey(const Key('sync-sheet-diagnostics')), findsOneWidget);
      expect(find.byKey(const Key('sync-sheet-refused')), findsNothing);
    });

    testUi('Sync now calls the existing sync once', (tester) async {
      await openSheet(tester, base(owner, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-sync-now')));
      await tester.pump();
      await tester.pump();
      expect(actions.syncs, 1);
      expect(actions.sends, 0);
      expect(text(tester, 'sync-sheet-outcome'), SyncStrings.allSent);
    });

    testUi('Sync now with a bill still held never says everything was sent', (tester) async {
      actions.syncResult = const SyncNowResult(left: 0, held: 1, clear: false, reached: true);
      await openSheet(tester, base(owner, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-sync-now')));
      await tester.pump();
      await tester.pump();
      expect(text(tester, 'sync-sheet-outcome'), '1 bill waiting.');
      expect(find.text(SyncStrings.allSent), findsNothing);
    });

    testUi('Sync now with a change the server refused: not everything was sent', (tester) async {
      actions.syncResult = const SyncNowResult(left: 0, clear: false, reached: true);
      await openSheet(tester, base(owner, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-sync-now')));
      await tester.pump();
      await tester.pump();
      expect(find.text(SyncStrings.allSent), findsNothing);
    });

    testUi('changes still waiting after Sync now: the reason with its code', (tester) async {
      actions.syncResult = SyncNowResult(
          left: 2, reached: true, head: SyncActions.queuedCode(null));
      await openSheet(tester, base(owner, pending: 2, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-sync-now')));
      await tester.pump();
      await tester.pump();
      expect(find.text('SYNC-01'), findsOneWidget);
      expect(text(tester, 'sync-sheet-outcome'),
          startsWith('2 changes are still waiting on this phone.'));
    });

    testUi('an unconfirmed change after Sync now says may have saved, never not saved',
        (tester) async {
      actions.syncResult = SyncNowResult(
          left: 1, reached: true, head: SyncActions.queuedCode(SyncService.kUnconfirmed));
      await openSheet(tester, base(owner, pending: 1, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-sync-now')));
      await tester.pump();
      await tester.pump();
      expect(find.text('SYNC-02'), findsOneWidget);
      final o = text(tester, 'sync-sheet-outcome');
      expect(o, contains('may already be in the books'));
      expect(o.toLowerCase(), isNot(contains('not saved')));
    });

    testUi('Sync now throws: the error card with its code, not swallowed', (tester) async {
      actions.throwOnSync = Exception('boom');
      await openSheet(tester, base(owner, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-sync-now')));
      // The report reads the app version over a platform channel: real time.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(actions.syncs, 1);
      expect(find.byKey(const Key('sync-sheet-error')), findsOneWidget);
      expect(find.byKey(const Key('bl-error-headline')), findsOneWidget);
    });

    testUi('offline, many days left: no button, nothing to do (phoff-01)', (tester) async {
      await openSheet(tester, base(owner, offline: true));
      expect(text(tester, 'sync-sheet-title'), 'Offline');
      expect(find.text(SyncStrings.offlineKeepsSaving), findsOneWidget);
      expect(find.byKey(const Key('sync-sheet-sync-now')), findsNothing);
      expect(actions.syncs, 0);
    });
  });

  group('Sheet: not sent (phsync-05)', () {
    testUi('red banner and Open Sales on this phone; diagnostics stays', (tester) async {
      await openSheet(tester, base(owner, refused: 2, refusedBills: 2, pending: 1, lastRefresh: t0));
      expect(text(tester, 'sync-sheet-title'), '2 bills not sent');
      expect(find.byKey(const Key('sync-sheet-refused')), findsOneWidget);
      expect(find.text(SyncStrings.refusedTitle), findsOneWidget);
      expect(text(tester, 'sync-sheet-waiting'), '1');
      expect(find.byKey(const Key('sync-sheet-diagnostics')), findsOneWidget);
      expect(find.byKey(const Key('sync-sheet-sync-now')), findsNothing);
    });

    testUi('Open Sales on this phone opens Sales on this phone', (tester) async {
      await openSheet(tester, base(owner, refused: 2, refusedBills: 2, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-open-sales')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(UnsyncedSalesSheet), findsOneWidget);
      expect(find.text('Sales on this phone'), findsOneWidget);
      expect(find.byType(SyncSheet), findsNothing);
    });
  });

  group('Sheet: bills waiting (phsync-06)', () {
    // The amount received on a bill is a job of its own behind it.
    testUi('1 bill and its amount received: 1 bill, above and below', (tester) async {
      sender.count = 1;
      await openSheet(
          tester,
          base(owner,
              pending: 2,
              followUps: 1,
              lastRefresh: t0,
              settings: const ShopSyncSettings(sendBillsMode: SendBillsMode.endOfDay)));
      expect(text(tester, 'sync-sheet-title'), '1 bill waiting');
      expect(text(tester, 'sync-sheet-waiting'), '1 bill');
    });

    testUi('amber banner, 7 bills, Send now calls the existing send once', (tester) async {
      sender
        ..count = 7
        ..next = t0.add(const Duration(minutes: 4));
      await openSheet(
          tester,
          base(owner,
              pending: 7,
              lastRefresh: t0,
              settings: const ShopSyncSettings(sendBillsMode: SendBillsMode.tenMinutes)));
      expect(text(tester, 'sync-sheet-title'), '7 bills waiting');
      expect(find.byKey(const Key('sync-sheet-held')), findsOneWidget);
      expect(find.text('Sends in 4 min.'), findsOneWidget);
      expect(text(tester, 'sync-sheet-waiting'), '7 bills');
      expect(find.byKey(const Key('sync-sheet-sync-now')), findsNothing);
      await tester.tap(find.byKey(const Key('sync-sheet-send-now')));
      await tester.pump();
      await tester.pump();
      expect(actions.sends, 1);
      expect(actions.syncs, 0);
    });

    testUi('a send that could not go keeps the bills, with the reason and code', (tester) async {
      sender.count = 7;
      actions.sendResult = const FlushResult(notSent: 7);
      await openSheet(tester,
          base(owner,
              pending: 7,
              settings: const ShopSyncSettings(sendBillsMode: SendBillsMode.endOfDay)));
      expect(find.text('Waiting for Send now.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('sync-sheet-send-now')));
      await tester.pump();
      await tester.pump();
      expect(find.text('SYNC-01'), findsOneWidget);
      expect(text(tester, 'sync-sheet-outcome'), SyncStrings.notSentReason);
    });
  });

  group('Sheet: the two shop-wide settings, owner vs staff', () {
    testUi('owner: rows open the setting sheets; no lock note', (tester) async {
      await openSheet(tester, base(owner, lastRefresh: t0));
      expect(find.byKey(const Key('sync-sheet-locked-note')), findsNothing);
      await tester.tap(find.byKey(const Key('sync-sheet-sync-row')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SyncModeSheet), findsOneWidget);
    });

    testUi('owner: Send my bills row opens its sheet', (tester) async {
      await openSheet(tester, base(owner, lastRefresh: t0));
      await tester.tap(find.byKey(const Key('sync-sheet-send-row')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SendBillsModeSheet), findsOneWidget);
    });

    testUi('staff: shown as they are, locked, set by the owner; tap does nothing',
        (tester) async {
      final h = tester.ensureSemantics();
      await openSheet(tester, base(staff, lastRefresh: t0));
      expect(find.text('Every 10 minutes'), findsOneWidget);
      expect(find.text('At once'), findsOneWidget);
      expect(find.byKey(const Key('sync-sheet-locked-note')), findsOneWidget);
      expect(
          find.bySemanticsLabel(
              '${SyncStrings.syncRow}, Every 10 minutes, ${SyncStrings.setByOwnerLocked}'),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('sync-sheet-sync-row')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SyncModeSheet), findsNothing);
      expect(find.byType(SendBillsModeSheet), findsNothing);
      h.dispose();
    });
  });

  group('Offline limit (phoff-01 … 04, 08)', () {
    Widget header() => DashHeader(onMenu: () {}, onBell: () {});
    List<Override> lim(OfflineLimit l, {int pending = 0, bool offline = true}) =>
        [...base(owner, offline: offline, pending: pending), offlineLimitProvider.overrideWith((ref) => FakeLimit(l))];
    final lastDayLimit = offlineFor(29 * _day + 12 * 60 * 60 * 1000); // 12 hours to go
    String until() => SyncStrings.clockTime(DateTime.fromMillisecondsSinceEpoch(
        lastDayLimit.grace.expiresAt));

    testUi('phoff-01 many days left: grey line, pill with the waiting count, no card', (tester) async {
      await pump(tester, Column(children: const [DashHeader(onMenu: _noop, onBell: _noop), DashOfflineCard()]),
          lim(offlineFor(7 * _day), pending: 5));
      expect(text(tester, 'dash-sync-line'), 'Offline · 23 days left');
      expect(tester.widget<Text>(find.byKey(const Key('dash-sync-line'))).style!.color,
          SyncTone.grey.lineText);
      expect(find.byKey(const Key('dash-offline-card')), findsNothing);
    });

    testUi('phoff-01 pill: days, or the waiting count above a week', (tester) async {
      await pump(tester, const SyncStatusPill(), lim(offlineFor(7 * _day)));
      expect(text(tester, 'sync-pill-text'), 'Offline · 23 days');
      final box = tester.widget<Container>(find.byKey(const Key('sync-pill')));
      expect((box.decoration as BoxDecoration).color, SyncTone.grey.pillBg);
    });

    testUi('phoff-01 sheet: a without-internet row, no button', (tester) async {
      await openSheet(tester, lim(offlineFor(7 * _day)));
      expect(text(tester, 'sync-sheet-title'), 'Offline');
      expect(find.byKey(const Key('sync-sheet-without-internet')), findsOneWidget);
      expect(text(tester, 'sync-sheet-days-left'), '23 days left');
      expect(find.byKey(const Key('sync-sheet-connect-by')), findsNothing);
      expect(find.byKey(const Key('sync-sheet-sync-now')), findsNothing);
    });

    testUi('phoff-02 a week or less: amber line, pill and a card that cannot be closed', (tester) async {
      await pump(tester, Column(children: const [DashHeader(onMenu: _noop, onBell: _noop), DashOfflineCard()]),
          lim(offlineFor(24 * _day), pending: 2));
      expect(text(tester, 'dash-sync-line'), 'Offline · 6 days left');
      expect(tester.widget<Text>(find.byKey(const Key('dash-sync-line'))).style!.color, Bl.amberDeep);
      expect(find.byKey(const Key('dash-offline-card')), findsOneWidget);
      expect(find.text(SyncStrings.cardTitle(6)), findsOneWidget);
      expect(find.byIcon(Icons.close), findsNothing);
      expect(find.text('Dismiss'), findsNothing);
      await tester.tap(find.byKey(const Key('dash-offline-card')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SyncSheet), findsOneWidget);
    });

    testUi('phoff-02 pill: amber days', (tester) async {
      await pump(tester, const SyncStatusPill(), lim(offlineFor(24 * _day), pending: 2));
      expect(text(tester, 'sync-pill-text'), 'Offline · 6 days');
    });

    testUi('phoff-03 sheet: connect-by banner, days left in amber, Sync now', (tester) async {
      await openSheet(tester, lim(offlineFor(24 * _day)));
      expect(text(tester, 'sync-sheet-title'), 'Offline · 6 days left');
      expect(find.byKey(const Key('sync-sheet-connect-by')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('sync-sheet-days-left'))).style!.color,
          Bl.amberDeep);
      expect(find.byKey(const Key('sync-sheet-sync-now')), findsOneWidget);
    });

    testUi('phoff-04 last day: a time, still amber (red is only for refused bills)', (tester) async {
      await pump(tester, Column(children: const [DashHeader(onMenu: _noop, onBell: _noop), DashOfflineCard()]),
          lim(lastDayLimit));
      expect(text(tester, 'dash-sync-line'), SyncStrings.offlineLastDayUntil(until()));
      final c = tester.widget<Text>(find.byKey(const Key('dash-sync-line'))).style!.color;
      expect(c, Bl.amberDeep);
      expect(c, isNot(Bl.redDeep));
      expect(find.byKey(const Key('dash-offline-card-last')), findsOneWidget);
      expect(find.text(SyncStrings.lastDayTitle), findsOneWidget);
    });

    testUi('phoff-04 pill', (tester) async {
      await pump(tester, const SyncStatusPill(), lim(lastDayLimit));
      expect(text(tester, 'sync-pill-text'), SyncStrings.offlineLastDay);
    });

    testUi('online: no days, no card', (tester) async {
      await pump(tester, Column(children: const [DashHeader(onMenu: _noop, onBell: _noop), DashOfflineCard()]),
          lim(offlineFor(24 * _day, offline: false), offline: false));
      expect(text(tester, 'dash-sync-line'), isNot(contains('days')));
      expect(find.byKey(const Key('dash-offline-card')), findsNothing);
    });

    OfflineLimit clockBack() {
      final now = t0.millisecondsSinceEpoch;
      return OfflineLimit(
        check: OfflineCheck(validatedAt: now - _day, plan: 'ENTERPRISE', status: 'ACTIVE'),
        now: now,
        maxSeen: now + 2 * _day, // the phone saw two days later before
        offline: true,
      );
    }

    testUi('phoff-08 phone date wrong: amber line, the date sheet, Try again ticks', (tester) async {
      expect(clockBack().clockWrong, isTrue);
      final fake = FakeLimit(clockBack());
      await pump(tester, header(), [...base(owner, offline: true), offlineLimitProvider.overrideWith((ref) => fake)]);
      expect(text(tester, 'dash-sync-line'), SyncStrings.dateLooksWrong);
      expect(tester.widget<Text>(find.byKey(const Key('dash-sync-line'))).style!.color, Bl.amberDeep);
      await tester.tap(find.byKey(const Key('dash-sync-control')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(text(tester, 'sync-sheet-title'), SyncStrings.dateLooksWrongTitle);
      expect(find.byKey(const Key('sync-sheet-date-wrong')), findsOneWidget);
      await tester.tap(find.byKey(const Key('sync-sheet-date-try-again')));
      await tester.pump();
      expect(fake.ticks, 1);
      expect(fake.checks, 0); // offline: nothing to re-check
    });

    testUi('phoff-08 refusedForPhoneDate: opens the sheet for a refused new bill', (tester) async {
      late BuildContext host;
      final guarded = _GuardingLimit(clockBack());
      await pump(tester, Consumer(builder: (c, ref, _) {
        host = c;
        return const SizedBox();
      }), [...base(owner, offline: true), offlineLimitProvider.overrideWith((ref) => guarded)]);
      bool? refused;
      refusedForPhoneDate(host).then((v) => refused = v);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const Key('sync-sheet-date-wrong')), findsOneWidget);
      expect(guarded.ticks, 1); // shown now, not next minute
      Navigator.of(host).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(refused, isTrue); // the bill is not made
    });

    testUi('phoff-08 a right clock lets the bill through', (tester) async {
      late BuildContext host;
      await pump(tester, Builder(builder: (c) {
        host = c;
        return const SizedBox();
      }), lim(offlineFor(_day)));
      expect(await refusedForPhoneDate(host), isFalse);
      await tester.pump();
      expect(find.byType(SyncSheet), findsNothing);
    });
  });
}

void _noop() {}

/// A limit whose guard refuses, as the real one does when the clock is behind.
class _GuardingLimit extends FakeLimit {
  _GuardingLimit(super.s);
  @override
  void guardNewMoney() => throw const PhoneDateWrong();
}
