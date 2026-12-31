// The phone's offline limit and subscription checks (boards phoff-01 … 08),
// end to end on the controller: the saved online check, the count down, the
// day-0 lock and the shop-status stop each waiting for a safe moment (and
// sending what is waiting first), platform admins exempt, and the phone-date
// guard refusing only NEW bills and payments. Then the screens that replace
// the app: the lock (no Sign out, kept bills counted) and the shop-status
// screens, owner vs staff.

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/offline_allowance.dart';
import 'package:mobile_app/core/auth/offline_guard.dart';
import 'package:mobile_app/core/auth/shop_gate_screens.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/offline_sales_ui.dart' show unsyncedSaleCountProvider;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/sync/sync_ui.dart' show lastRefreshProvider, SendBillsConfirm;
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_sync_transport.dart';
import 'sync_control_test.dart' show FakeLimit;
import 'sync_settings_ui_test.dart' show QuietSyncService;

const _day = 24 * 60 * 60 * 1000;
const _hour = 60 * 60 * 1000;
final _t = DateTime.utc(2026, 12, 1, 10).millisecondsSinceEpoch;

TenantContext ctx({
  List<String> roles = const ['OWNER'],
  String plan = 'ENTERPRISE',
  String status = 'ACTIVE',
  bool fromServer = true,
}) =>
    TenantContext(
      userProfile: UserProfile(id: 'U1', email: '', name: 'A', roles: roles, tenantId: 'T1'),
      tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: plan, status: status),
      fromServer: fromServer,
    );

void main() {
  late AppDatabase db;
  late FakeSyncTransport net;
  late SyncService svc;
  late int clock;
  late int sends;
  Object? sendError;
  Map<String, dynamic>? row;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: true);
    svc = SyncService(db, transport: net, autoStart: false);
    clock = _t;
    sends = 0;
    sendError = null;
    row = {'plan': 'ENTERPRISE', 'status': 'ACTIVE', 'trial_end_date': null};
    billingScreensOpen.value = 0;
    SafeMomentObserver.popupsOpen.value = 0;
  });
  tearDown(() async {
    billingScreensOpen.value = 0;
    svc.dispose();
    await db.close();
  });

  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<ProviderContainer> rig(TenantContext c, {bool offline = false}) async {
    final box = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => c),
      connectivityProvider.overrideWith(
          (ref) => Stream.value(offline ? ConnectivityResult.none : ConnectivityResult.wifi)),
      lastRefreshProvider.overrideWith((ref) => Stream.value(null)),
      syncServiceProvider.overrideWithValue(svc),
      offlineClockProvider.overrideWithValue(() => clock),
      shopStatusFetcherProvider.overrideWithValue((id) async => row),
      sendWaitingBeforeStopProvider.overrideWithValue(() async {
        sends++;
        if (sendError != null) throw sendError!;
      }),
    ]);
    addTearDown(box.dispose);
    box.listen(offlineLimitProvider, (_, _) {});
    await settle();
    return box;
  }

  OfflineLimit st(ProviderContainer b) => b.read(offlineLimitProvider);
  OfflineLimitController ctl(ProviderContainer b) => b.read(offlineLimitProvider.notifier);

  group('the saved check and the count down (a)', () {
    test('an online read saves plan, status and time beside the shop', () async {
      final b = await rig(ctx(), offline: true);
      expect(st(b).check!.validatedAt, _t);
      final saved = await OfflineCheckStore.load('T1');
      expect(saved!.plan, 'ENTERPRISE');
      expect(saved.status, 'ACTIVE');
      expect(saved.validatedAt, _t);
      expect(await OfflineCheckStore.maxSeen(), _t);
      expect(st(b).offlineGrace!.daysLeft, 30);
    });

    test('offline it counts down from the last check: 30 days, amber at 7', () async {
      final b = await rig(ctx(), offline: true);
      clock = _t + 24 * _day;
      await ctl(b).tick();
      final g = st(b).offlineGrace!;
      expect(g.daysLeft, 6);
      expect(g.warn, isTrue);
      expect(st(b).lockShown, isFalse);
    });

    test('a plan without offline_30_days: 7 days', () async {
      final b = await rig(ctx(plan: 'FREE'), offline: true);
      expect(st(b).offlineGrace!.graceDays, 7);
    });

    test('online, no days are shown', () async {
      final b = await rig(ctx());
      expect(st(b).offlineGrace, isNull);
    });

    test('a saved check survives a restart without internet', () async {
      await OfflineCheckStore.save(
          'T1', OfflineCheck(validatedAt: _t - 20 * _day, plan: 'ENTERPRISE', status: 'ACTIVE'));
      final b = await rig(ctx(fromServer: false), offline: true);
      expect(st(b).offlineGrace!.daysLeft, 10);
    });

    test('first start of this version offline: a check starts now, no lock', () async {
      final b = await rig(ctx(fromServer: false), offline: true);
      expect(st(b).check!.validatedAt, _t);
      expect(st(b).offlineGrace!.daysLeft, 30);
      expect(await OfflineCheckStore.load('T1'), isNotNull);
    });
  });

  group('day 0 (c)', () {
    test('offline at day 0 the lock shows, but only at a safe moment', () async {
      final b = await rig(ctx(), offline: true);
      billingScreensOpen.value = 1; // a bill is being made
      clock = _t + 30 * _day + _hour;
      await ctl(b).tick();
      expect(st(b).lockDue, isTrue);
      expect(st(b).lockShown, isFalse);
      billingScreensOpen.value = 0; // the bill is done
      await settle();
      expect(st(b).lockShown, isTrue);
      expect(sends, 0); // the lock does not send (there is no internet)
    });

    test('a dialog open is not a safe moment either', () async {
      final b = await rig(ctx(), offline: true);
      SafeMomentObserver.popupsOpen.value = 1;
      clock = _t + 31 * _day;
      await ctl(b).tick();
      expect(st(b).lockShown, isFalse);
      SafeMomentObserver.popupsOpen.value = 0;
      await settle();
      expect(st(b).lockShown, isTrue);
    });

    test('online at day 0: no lock, the check refreshes instead', () async {
      final b = await rig(ctx());
      clock = _t + 31 * _day;
      await ctl(b).tick();
      expect(st(b).lockShown, isFalse);
      await ctl(b).checkNow();
      expect(st(b).check!.validatedAt, clock);
    });

    test('Try again online lifts the lock', () async {
      final b = await rig(ctx(), offline: true);
      clock = _t + 31 * _day;
      await ctl(b).tick();
      await settle();
      expect(st(b).lockShown, isTrue);
      await ctl(b).checkNow(); // reached the server
      expect(st(b).lockShown, isFalse);
      expect(st(b).offlineGrace!.daysLeft, 30);
    });

    test('Try again that cannot read the shop says so', () async {
      final b = await rig(ctx(), offline: true);
      row = null;
      await expectLater(ctl(b).checkNow(), throwsA(isA<StateError>()));
    });
  });

  group('a stopped shop (d)', () {
    for (final s in kBlockedStatuses) {
      test('$s: waits for the bill, sends what is waiting, then stops', () async {
        final b = await rig(ctx());
        billingScreensOpen.value = 1;
        row = {'plan': 'ENTERPRISE', 'status': s};
        await ctl(b).checkNow();
        await settle();
        expect(st(b).pendingBlock, s);
        expect(st(b).blocked, isNull);
        expect(sends, 0); // nothing interrupts the bill
        billingScreensOpen.value = 0;
        await settle();
        expect(sends, 1);
        expect(st(b).blocked, s);
        expect(st(b).pendingBlock, isNull);
      });
    }

    test('sending fails: still stops, the failure is kept on the phone', () async {
      final b = await rig(ctx());
      sendError = const BillNotSentException(SyncService.kNotSentReason);
      row = {'plan': 'ENTERPRISE', 'status': 'SUSPENDED'};
      await ctl(b).checkNow();
      await settle();
      expect(sends, 1);
      expect(st(b).blocked, 'SUSPENDED');
    });

    test('found at sign-in (the context from the server)', () async {
      final b = await rig(ctx(status: 'EXPIRED'));
      await settle();
      expect(st(b).blocked, 'EXPIRED');
    });

    test('platform admins are exempt', () async {
      final b = await rig(ctx(roles: ['GLOBAL_ADMIN', 'OWNER']));
      row = {'plan': 'ENTERPRISE', 'status': 'SUSPENDED'};
      await ctl(b).checkNow();
      await settle();
      expect(st(b).blocked, isNull);
      expect(st(b).pendingBlock, isNull);
      expect(sends, 0);
    });

    test('active again: the screen goes', () async {
      final b = await rig(ctx());
      row = {'plan': 'ENTERPRISE', 'status': 'SUSPENDED'};
      await ctl(b).checkNow();
      await settle();
      expect(st(b).blocked, 'SUSPENDED');
      row = {'plan': 'ENTERPRISE', 'status': 'ACTIVE'};
      await ctl(b).checkNow();
      expect(st(b).blocked, isNull);
    });

    test('a trial or ACTIVE status never stops', () async {
      final b = await rig(ctx(status: 'TRIAL', plan: 'FREE'));
      await settle();
      expect(st(b).blocked, isNull);
      expect(st(b).pendingBlock, isNull);
    });
  });

  group('phone date wrong (e)', () {
    Future<ProviderContainer> seenTomorrow() async {
      final b = await rig(ctx(), offline: true);
      clock = _t + _day;
      await ctl(b).tick(); // the latest time seen is now a day on
      return b;
    }

    test('put back over 6 hours: new bills and payments refused, no lock', () async {
      final b = await seenTomorrow();
      clock = _t + _day - 7 * _hour;
      await ctl(b).tick();
      expect(st(b).clockWrong, isTrue);
      expect(st(b).lockShown, isFalse); // reading continues
      expect(st(b).blocked, isNull);
      expect(() => ctl(b).guardNewMoney(), throwsA(isA<PhoneDateWrong>()));
    });

    test('the queue refuses only new money, before anything is saved', () async {
      await seenTomorrow();
      clock = _t + _day - 7 * _hour;
      expect(svc.newMoneyGuard, isNotNull);
      await expectLater(svc.sendSale(saleParams('SAL-NEW')), throwsA(isA<PhoneDateWrong>()));
      for (final name in SyncService.kNewMoneyRpcs) {
        expect(() => svc.rpcOnlineOrQueue(name, saleParams('X-$name')),
            throwsA(isA<PhoneDateWrong>()), reason: name);
      }
      expect(await db.select(db.syncMutations).get(), isEmpty);
      expect(net.calls, isEmpty);
    });

    test('bills already queued are sent untouched while the date is wrong', () async {
      net.online = false;
      await svc.rpcOnlineOrQueue('process_sale', saleParams('SAL-OLD', total: 340));
      expect(await db.select(db.syncMutations).get(), hasLength(1));
      await seenTomorrow();
      clock = _t + _day - 7 * _hour; // date now wrong
      net.online = true;
      await svc.sync(force: true);
      expect(net.calls, contains('process_sale:SAL-OLD'));
      expect(net.recorded['SAL-OLD'], isNotNull);
    });

    test('a small correction (under 6 hours) is not wrong', () async {
      final b = await seenTomorrow();
      clock = _t + _day - 5 * _hour;
      await ctl(b).tick();
      expect(st(b).clockWrong, isFalse);
      ctl(b).guardNewMoney(); // no throw
    });

    test('a time-zone change moves no instant: nothing changes', () async {
      final b = await seenTomorrow();
      final local = DateTime.fromMillisecondsSinceEpoch(clock);
      final elsewhere = local.toUtc().add(Duration.zero); // same instant, other zone
      clock = elsewhere.millisecondsSinceEpoch;
      await ctl(b).tick();
      expect(st(b).clockWrong, isFalse);
      ctl(b).guardNewMoney();
    });

    test('connecting once resets the latest time seen', () async {
      final b = await seenTomorrow();
      clock = _t + _day - 7 * _hour;
      expect(() => ctl(b).guardNewMoney(), throwsA(isA<PhoneDateWrong>()));
      await ctl(b).checkNow(); // online check at the phone's time
      expect(st(b).clockWrong, isFalse);
      expect(await OfflineCheckStore.maxSeen(), clock);
      ctl(b).guardNewMoney(); // no throw
    });
  });

  // ── The screens that replace the app ─────────────────────────────────────

  final expired = OfflineLimit(
    check: OfflineCheck(validatedAt: _t - 31 * _day, plan: 'ENTERPRISE', status: 'ACTIVE'),
    now: _t,
    maxSeen: _t,
    offline: true,
    lockShown: true,
  );

  Future<FakeLimit> pumpGate(WidgetTester t, Widget w,
      {TenantContext? c, int kept = 0, OfflineLimit? limit, SyncService? service}) async {
    t.view.physicalSize = const Size(1080, 2600);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final fake = FakeLimit(limit ?? expired);
    await t.pumpWidget(ProviderScope(overrides: [
      tenantContextProvider.overrideWith((ref) async => c ?? ctx()),
      offlineLimitProvider.overrideWith((ref) => fake),
      unsyncedSaleCountProvider.overrideWith((ref) => Stream.value(kept)),
      syncServiceProvider.overrideWithValue(service ?? svc),
    ], child: MaterialApp(home: w)));
    await t.pump();
    await t.pump();
    return fake;
  }

  String text(WidgetTester t, String key) => t.widget<Text>(find.byKey(Key(key))).data!;

  group('lock screen (phoff-05)', () {
    testWidgets('no Sign out anywhere; the kept bills are counted', (t) async {
      await pumpGate(t, const OfflineLockScreen(), kept: 3);
      expect(text(t, 'gate-title'), 'Connect to the internet to continue');
      expect(find.text('3 bills saved on this phone'), findsOneWidget);
      expect(find.byKey(const Key('gate-sign-out')), findsNothing);
      expect(find.byKey(const Key('gate-sign-out-link')), findsNothing);
      expect(find.textContaining('Sign out'), findsNothing);
      expect(find.byKey(const Key('gate-support-link')), findsOneWidget);
      expect(text(t, 'gate-body'), contains('31 days'));
      expect(text(t, 'gate-body'), contains('allows 30 days'));
    });

    testWidgets('nothing kept: no kept card', (t) async {
      await pumpGate(t, const OfflineLockScreen());
      expect(find.byKey(const Key('gate-kept')), findsNothing);
    });

    testWidgets('Try again re-checks online', (t) async {
      final fake = await pumpGate(t, const OfflineLockScreen());
      await t.tap(find.byKey(const Key('gate-try-again')));
      await t.pump();
      expect(fake.checks, 1);
      expect(find.byKey(const Key('gate-try-again-failed')), findsNothing);
    });
  });

  group('shop status screens (phoff-06, phoff-07)', () {
    const titles = {
      'SUSPENDED': 'Your shop is on hold',
      'EXPIRED': 'Your plan has ended',
      'CANCELLED': "This shop's subscription was cancelled",
    };
    for (final e in titles.entries) {
      testWidgets('owner, ${e.key}: WhatsApp support, kept bills, a way to sign out', (t) async {
        await pumpGate(t, ShopStatusScreen(status: e.key), kept: 2);
        expect(find.byKey(Key('shop-status-${e.key}')), findsOneWidget);
        expect(text(t, 'gate-title'), e.value);
        expect(find.byKey(const Key('gate-whatsapp')), findsOneWidget);
        expect(find.text('2 bills kept on this phone'), findsOneWidget);
        expect(find.textContaining('sent once the shop is active again'), findsOneWidget);
        if (e.key == 'CANCELLED') {
          expect(find.byKey(const Key('gate-sign-out')), findsOneWidget);
          expect(find.byKey(const Key('gate-try-again')), findsNothing);
        } else {
          expect(find.byKey(const Key('gate-sign-out-link')), findsOneWidget);
          expect(find.byKey(const Key('gate-try-again')), findsOneWidget);
        }
      });

      testWidgets('staff, ${e.key}: ask the owner, no WhatsApp, Sign out', (t) async {
        await pumpGate(t, ShopStatusScreen(status: e.key),
            c: ctx(roles: ['STAFF']), kept: 2);
        expect(text(t, 'gate-title'), 'Your shop is on hold');
        expect(text(t, 'gate-body'), contains('Ask the owner of Shop'));
        expect(text(t, 'gate-body'), contains('Your 2 bills are kept on this phone'));
        expect(find.byKey(const Key('gate-whatsapp')), findsNothing);
        expect(find.byKey(const Key('gate-try-again')), findsOneWidget);
        expect(find.byKey(const Key('gate-sign-out')), findsOneWidget);
      });
    }

    testWidgets('Sign out with bills waiting asks first (today\'s warning)', (t) async {
      final quiet = QuietSyncService(db, transport: net, autoStart: false)
        ..bills = [WaitingBill(1, 'SAL-W', DateTime(2026, 12, 1, 9), 250, null)];
      addTearDown(quiet.dispose);
      await pumpGate(t, const ShopStatusScreen(status: 'CANCELLED'), service: quiet);
      await t.tap(find.byKey(const Key('gate-sign-out')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byType(SendBillsConfirm), findsOneWidget);
    });

    testWidgets('trial lapsed: upgrade goes to WhatsApp support, no email', (t) async {
      await pumpGate(t, const TrialLapsedScreen());
      expect(find.byKey(const Key('gate-whatsapp')), findsOneWidget);
      expect(find.textContaining('support@stockmate.app'), findsNothing);
    });
  });
}
