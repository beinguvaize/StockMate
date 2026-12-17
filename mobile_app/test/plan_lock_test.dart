import 'dart:async';
// Plan-ended lock on the phone (server: migration 20270210): the plan texts
// match the web's plan source, the poster says only true things, owner and
// staff see their own poster, a locked entry screen shows the poster instead
// of itself, and a PLAN-03 refusal announces "plan ended".

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/errors/error_capture.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:mobile_app/core/plan/plan_lock.dart';
import 'package:mobile_app/core/plan/plans.dart';
import 'package:mobile_app/core/plan/renew_poster.dart';
import 'package:mobile_app/core/print/web_print_service.dart' show appNavigatorKey;
import 'package:supabase_flutter/supabase_flutter.dart';

TenantContext ctx({bool owner = true, String plan = 'GROWTH'}) => TenantContext(
  userProfile: UserProfile(id: 'U1', email: '', name: 'A', roles: [owner ? 'OWNER' : 'STAFF'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Test Shop', slug: 'shop', plan: plan, status: 'ACTIVE'),
);

Map<String, dynamic> usage({bool locked = true, String lastPlan = 'GROWTH'}) => {
  'locked': locked,
  'plan_state': locked ? 'ENDED' : 'PAID',
  'plan_ended_on': '2026-12-13T18:30:00Z', // 14 Dec in India
  'last_plan': lastPlan,
};

List<Override> overrides({required Object? answer, bool owner = true, bool throws = false}) => [
  tenantContextProvider.overrideWith((ref) async => ctx(owner: owner)),
  planUsageReaderProvider.overrideWithValue(() async {
    if (throws) throw Exception('offline');
    return answer;
  }),
];

/// Every string on screen, joined.
String screenText(WidgetTester t) =>
    t.widgetList<Text>(find.byType(Text)).map((w) => w.data ?? w.textSpan?.toPlainText() ?? '').join('\n');

class _Entry extends ConsumerStatefulWidget {
  const _Entry();
  @override
  ConsumerState<_Entry> createState() => _EntryState();
}

class _EntryState extends ConsumerState<_Entry> {
  late final bool _planLocked = currentPlanLock(ref).locked;
  @override
  Widget build(BuildContext context) {
    if (_planLocked) return const PlanLockedScreen();
    return const Scaffold(body: Text('NEW SALE FORM'));
  }
}

void main() {
  group('plan source', () {
    test('labels, prices and limits match the web tenancy.js PLANS', () {
      final src = File('../src/lib/tenancy.js').readAsStringSync();
      for (final p in kPaidPlans.values) {
        final block = RegExp('${p.key}: \\{([\\s\\S]*?)\\n  \\},').firstMatch(src);
        expect(block, isNotNull, reason: '${p.key} missing from tenancy.js');
        final b = block!.group(1)!;
        expect(RegExp("label: '([^']*)'").firstMatch(b)!.group(1), p.label);
        final price = RegExp("price: '₹([\\d,]+)/yr'").firstMatch(b)!.group(1)!.replaceAll(',', '');
        expect(int.parse(price), p.yearlyRupees, reason: '${p.key} price');
        expect(int.parse(RegExp(r'maxUsers: (-?\d+)').firstMatch(b)!.group(1)!), p.maxUsers);
        expect(int.parse(RegExp(r'maxInvoices: (-?\d+)').firstMatch(b)!.group(1)!), p.maxInvoices);
      }
    });

    test('unknown, free and starter plans are offered as Growth', () {
      expect(normalisePlan(null), 'GROWTH');
      expect(normalisePlan('free'), 'GROWTH');
      expect(normalisePlan('STARTER'), 'GROWTH');
      expect(normalisePlan('pro'), 'PRO');
    });
  });

  group('poster words', () {
    test('bill tile follows the plan cap; backup is weekly; no API or daily claim', () {
      expect(posterBenefits('GROWTH').first.title, '300 GST bills a month');
      expect(posterBenefits('PRO').first.title, 'Unlimited GST bills');
      expect(posterBenefits('ENTERPRISE').first.title, 'Unlimited GST bills');
      for (final plan in ['GROWTH', 'PRO', 'ENTERPRISE']) {
        final all = posterBenefits(plan).map((b) => '${b.title} ${b.sub}').join(' ');
        expect(all, contains('Backed up for you Weekly, kept 90 days'));
        expect(all, isNot(matches(RegExp(r'daily|\bAPI\b|white label', caseSensitive: false))));
      }
    });

    test('plan offer comes from the plan source', () {
      final g = planOffer('GROWTH');
      expect(g.label, 'Growth');
      expect(g.summary, '1 user · 300 bills a month');
      expect(g.price, '₹1,999');
      expect(g.perDay, 'About ₹5 a day');
      expect(planOffer('PRO').summary, '3 users · unlimited bills');
      expect(planOffer('ENTERPRISE').summary, 'Unlimited users · unlimited bills');
      expect(planOffer('ENTERPRISE').price, '₹7,999');
    });

    test('ended line is in India time, and without a date when unknown', () {
      expect(endedLine(DateTime.parse('2026-12-13T18:30:00Z')), 'Your plan ended on 14 Dec');
      expect(endedLine(null), 'Your plan has ended');
    });

    test('lock from get_plan_usage; a missing answer is open', () {
      final l = PlanLock.fromUsage(usage(lastPlan: 'pro'));
      expect(l.locked, isTrue);
      expect(l.lastPlan, 'PRO');
      expect(PlanLock.fromUsage(null).locked, isFalse);
      expect(PlanLock.fromUsage({'locked': 'yes'}).locked, isFalse);
    });
  });

  group('reading the lock', () {
    test('a failed read is open (the server still refuses a live bill)', () async {
      final c = ProviderContainer(overrides: overrides(answer: null, throws: true));
      addTearDown(c.dispose);
      expect((await c.read(planLockProvider.future)).locked, isFalse);
    });

    test('a locked answer is locked', () async {
      final c = ProviderContainer(overrides: overrides(answer: usage()));
      addTearDown(c.dispose);
      expect((await c.read(planLockProvider.future)).locked, isTrue);
    });
  });

  group('poster', () {
    Future<void> pumpPoster(WidgetTester t, {required bool owner, String lastPlan = 'GROWTH', bool payOn = true}) async {
      t.view.physicalSize = const Size(390, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RenewPosterBody(
                owner: owner,
                shopName: 'Test Shop',
                ownerName: owner ? null : 'Ravi',
                lock: PlanLock.fromUsage(usage(lastPlan: lastPlan)),
                onClose: () {},
                onRenew: () {},
                onCompare: () {},
                showArt: false,
                payOn: payOn,
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('owner: plan and price, Renew now, Razorpay line', (t) async {
      await pumpPoster(t, owner: true);
      final s = screenText(t);
      expect(s, contains('YOUR PLAN ENDED ON 14 DEC'));
      expect(s, contains('Renew and billing opens again on every phone and computer of Test Shop, right away.'));
      expect(s, contains('Growth'));
      expect(s, contains('1 user · 300 bills a month'));
      expect(s, contains('₹1,999'));
      expect(s, contains('300 GST bills a month'));
      expect(s, contains('Backed up for you'));
      expect(s, contains('Weekly, kept 90 days'));
      expect(s, contains('Secure payment by Razorpay'));
      expect(find.byKey(const Key('poster-renew')), findsOneWidget);
      expect(find.byKey(const Key('poster-compare')), findsOneWidget);
      expect(s, isNot(matches(RegExp(r'daily|\bAPI\b|white label|GST @|\+ GST', caseSensitive: false))));
    });

    testWidgets('owner, online payment off: Contact us to renew, no payment line', (t) async {
      await pumpPoster(t, owner: true, payOn: false);
      final s = screenText(t);
      expect(s, contains('Contact us to renew'));
      expect(s, contains('Contact us · We set up your renewal'));
      expect(s, isNot(contains('Razorpay')));
      expect(s, isNot(contains('Renew now')));
      expect(s, contains('₹1,999'));
    });

    test('Renew opens the web plan page', () {
      expect(kRenewUrl, endsWith('/settings?tab=pricing'));
    });

    testWidgets('owner on Pro: unlimited bills tile', (t) async {
      await pumpPoster(t, owner: true, lastPlan: 'PRO');
      final s = screenText(t);
      expect(s, contains('Unlimited GST bills'));
      expect(s, contains('₹2,999'));
    });

    testWidgets('staff: who can renew, no price, no pay button, OK closes', (t) async {
      await pumpPoster(t, owner: false);
      final s = screenText(t);
      expect(s, contains('ONLY THE OWNER CAN RENEW'));
      expect(s, contains('Ask the shop owner to renew'));
      expect(s, contains('Once the owner renews, billing opens again on every phone, computer and till of Test Shop.'));
      expect(s, isNot(contains('₹')));
      expect(s, isNot(contains('Razorpay')));
      expect(find.byKey(const Key('poster-renew')), findsNothing);
      expect(find.byKey(const Key('poster-ok')), findsOneWidget);
    });
  });

  group('entry screens', () {
    Future<void> openEntry(WidgetTester t, {required bool locked, bool owner = true}) async {
      t.view.physicalSize = const Size(390, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final c = ProviderContainer(
        overrides: overrides(
          answer: usage(locked: locked),
          owner: owner,
        ),
      );
      addTearDown(c.dispose);
      await c.read(tenantContextProvider.future);
      await c.read(planLockProvider.future);
      await t.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const _Entry())),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
    }

    testWidgets('locked: the poster stands in for the form; Not now goes back', (t) async {
      await openEntry(t, locked: true);
      expect(find.text('NEW SALE FORM'), findsNothing);
      expect(find.byKey(const Key('plan-lock-gate')), findsOneWidget);
      await t.ensureVisible(find.byKey(const Key('poster-not-now')));
      await t.tap(find.byKey(const Key('poster-not-now')));
      await t.pumpAndSettle();
      expect(find.text('open'), findsOneWidget);
    });

    testWidgets('not locked: the form exactly as before', (t) async {
      await openEntry(t, locked: false);
      expect(find.text('NEW SALE FORM'), findsOneWidget);
      expect(find.byKey(const Key('plan-lock-gate')), findsNothing);
    });

    testWidgets('lock badge shows only while locked', (t) async {
      for (final locked in [true, false]) {
        final c = ProviderContainer(
          overrides: overrides(answer: usage(locked: locked)),
        );
        await c.read(planLockProvider.future);
        await t.pumpWidget(
          UncontrolledProviderScope(
            container: c,
            child: const MaterialApp(
              home: Scaffold(
                body: Center(child: LockBadge(child: Text('Add'))),
              ),
            ),
          ),
        );
        expect(find.byKey(const Key('lock-badge')), locked ? findsOneWidget : findsNothing);
        await t.pumpWidget(const SizedBox());
        c.dispose();
      }
    });
  });

  group('PLAN-03 refusal', () {
    test('announcePlanEnded fires on the code or the server text only', () async {
      var n = 0;
      final sub = planEndedEvents.listen((_) => n++);
      addTearDown(sub.cancel);
      expect(announcePlanEnded('PLAN-03'), isTrue);
      expect(announcePlanEnded('DB-03', 'PLAN_ENDED: renew to keep billing'), isTrue);
      expect(announcePlanEnded('NET-01', 'SocketException'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(n, 2);
    });

    testWidgets('two refusals together open ONE poster (busy flag set before the await)', (t) async {
      t.view.physicalSize = const Size(390, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        ProviderScope(
          overrides: [
            ...overrides(answer: usage()),
            onlinePaymentAvailableProvider.overrideWith((ref) async => false),
          ],
          child: MaterialApp(
            navigatorKey: appNavigatorKey,
            home: const PlanLockListener(child: Scaffold(body: Text('HOME'))),
          ),
        ),
      );
      await t.pump();
      announcePlanEnded('PLAN-03');
      announcePlanEnded('PLAN-03');
      await t.pumpAndSettle();
      expect(find.byType(RenewPosterBody), findsOneWidget);
    });

    testWidgets('a lock read that never answers still lets the poster open', (t) async {
      t.view.physicalSize = const Size(390, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final never = Completer<Object?>();
      await t.pumpWidget(
        ProviderScope(
          overrides: [
            tenantContextProvider.overrideWith((ref) async => ctx(owner: false)),
            planUsageReaderProvider.overrideWithValue(() => never.future),
          ],
          child: MaterialApp(
            navigatorKey: appNavigatorKey,
            home: const PlanLockListener(child: Scaffold(body: Text('HOME'))),
          ),
        ),
      );
      announcePlanEnded('PLAN-03');
      await t.pump(const Duration(seconds: 5));
      expect(find.byType(RenewPosterBody), findsNothing);
      await t.pump(const Duration(seconds: 8));
      await t.pumpAndSettle();
      expect(find.byType(RenewPosterBody), findsOneWidget);
    });

    testWidgets('a refused Save: poster + "Not saved: the plan has ended"; other failures untouched', (t) async {
      final results = <bool>[];
      var n = 0;
      final sub = planEndedEvents.listen((_) => n++);
      addTearDown(sub.cancel);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  TextButton(
                    onPressed: () => results.add(planEndedSaveFailure(
                      context,
                      const PostgrestException(message: 'PLAN_ENDED: this shop\'s plan has ended', code: '23514'),
                    )),
                    child: const Text('ended'),
                  ),
                  TextButton(
                    onPressed: () => results.add(planEndedSaveFailure(context, const SocketException('no route'))),
                    child: const Text('net'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('net'));
      await t.pump();
      expect(find.text(kPlanEndedNotSaved), findsNothing);
      await t.tap(find.text('ended'));
      await t.pump();
      expect(results, [false, true]);
      expect(find.text(kPlanEndedNotSaved), findsOneWidget);
      expect(n, 1);
    });

    test('captureError on a PLAN_ENDED refusal announces plan ended', () async {
      var n = 0;
      final sub = planEndedEvents.listen((_) => n++);
      addTearDown(sub.cancel);
      await captureError(
        const PostgrestException(message: 'PLAN_ENDED: this shop\'s plan has ended', code: 'P0001'),
        null,
        screen: 'New sale',
        action: 'Save bill',
        tenantId: 'T1',
        reporter: ErrorReporter(store: MemoryErrorQueueStore(), sink: (_) async {}),
      );
      await Future<void>.delayed(Duration.zero);
      expect(n, 1);
    });
  });

  group('locked screen: pay online', () {
    Future<void> pump(WidgetTester t, List<Override> extra, {bool owner = true}) async {
      t.view.physicalSize = const Size(390, 1600);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [...overrides(answer: usage(), owner: owner), ...extra],
        child: const MaterialApp(home: PlanLockedScreen()),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('owner with paying online on sees Renew now (was always Contact us)', (t) async {
      await pump(t, [onlinePaymentAvailableProvider.overrideWith((ref) async => true)]);
      expect(find.text('Renew now'), findsOneWidget);
      expect(find.text('Contact us to renew'), findsNothing);
    });

    testWidgets('paying online off: Contact us to renew', (t) async {
      await pump(t, [onlinePaymentAvailableProvider.overrideWith((ref) async => false)]);
      expect(find.text('Contact us to renew'), findsOneWidget);
    });

    testWidgets('an unread answer (offline) is asked again when the screen next opens', (t) async {
      var calls = 0;
      final answers = <bool?>[null, true];
      final extra = [onlinePaymentAvailableProvider.overrideWith((ref) async => answers[calls++])];
      t.view.physicalSize = const Size(390, 1600);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final container = ProviderContainer(overrides: [...overrides(answer: usage()), ...extra]);
      addTearDown(container.dispose);
      Widget app(bool show) => UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: show ? const PlanLockedScreen() : const Scaffold(body: Text('HOME'))),
          );
      await t.pumpWidget(app(true));
      await t.pumpAndSettle();
      expect(find.text('Contact us to renew'), findsOneWidget);
      await t.pumpWidget(app(false));
      await t.pumpAndSettle();
      await t.pumpWidget(app(true));
      await t.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('Renew now'), findsOneWidget);
    });
  });
}
