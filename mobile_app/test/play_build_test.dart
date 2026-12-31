// The Google Play build may not lead anyone to pay outside Play, and records no
// location. Each case runs once as each build; the GitHub APK must not change.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:mobile_app/core/auth/offline_guard.dart' show shopStatusFetcherProvider;
import 'package:mobile_app/core/auth/shop_gate_screens.dart';
import 'package:mobile_app/features/auth/presentation/login_screen.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart' show unsyncedSaleCountProvider;
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/errors/bl_error_card.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/errors/error_report.dart';
import 'package:mobile_app/core/widgets/banner_carousel.dart';
import 'package:mobile_app/core/location/location_service.dart';
import 'package:mobile_app/core/update/distribution.dart';
import 'package:mobile_app/core/widgets/trial_banner.dart';
import 'package:mobile_app/features/hr/presentation/hr_screen.dart';
import 'package:mobile_app/features/menu/presentation/menu_screen.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/reports/presentation/reports_screen.dart';

// Words that send someone towards paying. "plan" alone is not one.
final _pay = RegExp(r'upgrade|renew|whatsapp|talk to us|contact support|sort it out|sort out',
    caseSensitive: false);

TenantContext _ctx({String role = 'OWNER', String plan = 'FREE', String status = 'ACTIVE'}) =>
    TenantContext(
      userProfile: UserProfile.fromMap({
        'id': 'u', 'tenant_id': 't', 'email': 'a@shop.test', 'roles': [role],
      }),
      tenant: Tenant(id: 't', name: 'Test Shop', slug: 'test', plan: plan, status: status),
    );

String _screen(WidgetTester tester) => [
      ...tester.widgetList<Text>(find.byType(Text)).map((t) => t.data ?? t.textSpan?.toPlainText() ?? ''),
      ...tester.widgetList<RichText>(find.byType(RichText)).map((t) => t.text.toPlainText()),
    ].join(' | ');

Future<void> _show(WidgetTester tester, Widget child, {TenantContext? ctx, int kept = 0}) async {
  tester.view.physicalSize = const Size(1500, 2800);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => ctx ?? _ctx()),
      unsyncedSaleCountProvider.overrideWith((ref) => Stream.value(kept)),
    ],
    child: MaterialApp(home: child),
  ));
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  tearDown(() => debugDistribution = null);

  group('plan ended and trial ended', () {
    for (final status in ['EXPIRED', 'CANCELLED', 'SUSPENDED']) {
      testWidgets('Play, $status, owner: no way to pay, Try again and Sign out', (tester) async {
        debugDistribution = Distribution.play;
        await _show(tester, ShopStatusScreen(status: status), kept: 3);
        expect(_screen(tester), isNot(matches(_pay)));
        expect(find.byKey(const Key('gate-whatsapp')), findsNothing);
        expect(find.byKey(const Key('gate-try-again')), findsOneWidget);
        expect(find.byKey(const Key('gate-sign-out-link')), findsOneWidget);
        expect(_screen(tester), contains('3 bills kept on this phone'));
      });

      testWidgets('Play, $status, staff: not asked to sort out payment', (tester) async {
        debugDistribution = Distribution.play;
        await _show(tester, ShopStatusScreen(status: status), ctx: _ctx(role: 'STAFF'), kept: 1);
        expect(_screen(tester), isNot(matches(_pay)));
        expect(_screen(tester), contains('1 bill is kept on this phone'));
      });

      testWidgets('APK, $status, owner: the WhatsApp button stays', (tester) async {
        debugDistribution = Distribution.github;
        await _show(tester, ShopStatusScreen(status: status));
        expect(find.byKey(const Key('gate-whatsapp')), findsOneWidget);
      });
    }

    testWidgets('Play: the drawn words for a paid plan that ended', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const ShopStatusScreen(status: 'EXPIRED'));
      expect(find.text('Your plan has ended'), findsOneWidget);
      expect(find.text('Billing is off for now. Everything you saved is still here.'), findsOneWidget);
      expect(find.text('Signed in as owner · Sign out'), findsOneWidget);
    });

    testWidgets('Play: the drawn words for a trial that ended', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const TrialLapsedScreen());
      expect(find.text('Your free trial has ended'), findsOneWidget);
      expect(find.text('Billing is off for now. Everything you saved is still here.'), findsOneWidget);
      expect(find.byKey(const Key('gate-try-again')), findsOneWidget);
      expect(find.text('Signed in as owner · Sign out'), findsOneWidget);
      expect(_screen(tester), isNot(matches(_pay)));
    });

    testWidgets('Play: Try again on the trial screen reads the shop once more', (tester) async {
      debugDistribution = Distribution.play;
      var reads = 0, loads = 0;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async {
            loads++;
            return _ctx();
          }),
          shopStatusFetcherProvider.overrideWithValue((id) async {
            reads++;
            return {'status': 'ACTIVE'};
          }),
        ],
        child: const MaterialApp(home: TrialLapsedScreen()),
      ));
      await tester.pump();
      await tester.tap(find.byKey(const Key('gate-try-again')));
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(loads, 2);
    });

    testWidgets('sign-in: Google and WhatsApp are not offered in Play', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const LoginScreen());
      expect(find.text('Google'), findsNothing);
      expect(find.text('WhatsApp'), findsNothing);
      expect(find.text('Sign in'), findsWidgets);
      expect(_screen(tester), contains('Use Google or WhatsApp to sign in? Set a password at app.bookledger.in'));
    });

    testWidgets('sign-in: the APK keeps both', (tester) async {
      debugDistribution = Distribution.github;
      await _show(tester, const LoginScreen());
      expect(find.text('Google'), findsOneWidget);
      expect(find.text('WhatsApp'), findsOneWidget);
    });

    testWidgets('APK: the trial screen is as it was', (tester) async {
      debugDistribution = Distribution.github;
      await _show(tester, const TrialLapsedScreen());
      expect(find.text('Trial expired'), findsOneWidget);
      expect(find.text('Upgrade on WhatsApp'), findsOneWidget);
      expect(find.byKey(const Key('gate-try-again')), findsNothing);
    });

    testWidgets('trial banner: days only in Play, Upgrade now in the APK', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const Scaffold(body: TrialBanner(daysLeft: 5)));
      expect(_screen(tester), contains('5 days left in trial.'));
      expect(_screen(tester), isNot(matches(_pay)));
      debugDistribution = Distribution.github;
      await _show(tester, const Scaffold(body: TrialBanner(key: Key('apk'), daysLeft: 5)));
      expect(_screen(tester), contains('Upgrade now →'));
    });
  });

  group('things the plan does not include', () {
    testWidgets('Purchases', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const PurchasesScreen());
      expect(find.text('Your plan does not include Purchases.'), findsOneWidget);
      expect(_screen(tester), isNot(matches(_pay)));
    });

    testWidgets('Purchases in the APK is as it was', (tester) async {
      debugDistribution = Distribution.github;
      await _show(tester, const PurchasesScreen());
      expect(find.text('Upgrade required'), findsOneWidget);
    });

    testWidgets('Reports', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const ReportsScreen());
      expect(find.text('Your plan does not include Reports.'), findsOneWidget);
      expect(_screen(tester), isNot(matches(_pay)));
    });

    testWidgets('a locked menu tile: no plan badge, no Upgrade', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const Scaffold(body: MenuScreen()));
      expect(find.text('Pro'), findsNothing);
      expect(find.text('Growth'), findsNothing);
      await tester.ensureVisible(find.text('Purchases'));
      await tester.tap(find.text('Purchases'));
      await tester.pump();
      expect(find.text('Your plan does not include this.'), findsOneWidget);
    });

    testWidgets('past pay on a plan without payroll', (tester) async {
      debugDistribution = Distribution.play;
      await _show(tester, const Scaffold(body: PayrollPlanNote(plan: 'PRO')));
      expect(find.text('Your plan does not include payroll'), findsOneWidget);
      expect(find.text('Past pay stays here to read.'), findsOneWidget);
    });

    test('plan limit codes', () {
      String advice(Distribution d, String code) =>
          errorCatalogueFor(d).singleWhere((c) => c.code == code).advice;
      for (final code in ['PLAN-01', 'PLAN-02']) {
        expect(advice(Distribution.play, code), isNot(matches(_pay)), reason: code);
        expect(advice(Distribution.github, code), startsWith('Upgrade the plan'), reason: code);
      }
    });

    // The server's own sentence (20270207) ends by asking for an upgrade.
    const bill = 'PostgrestException(message: PLAN_BILL_LIMIT: This shop has made 50 of its 50 bills '
        'for Dec 2026 on the Free plan. Upgrade the plan to make more bills this month., code: P0001)';
    const user = 'PostgrestException(message: PLAN_USER_LIMIT: The Free plan allows 1 login, and this '
        'shop has 1. Upgrade the plan, or switch off a login first., code: P0001)';

    test('a refused bill or login, Play', () {
      debugDistribution = Distribution.play;
      for (final raw in [bill, user]) {
        final r = describeRefusal(raw);
        expect('${r.reason} ${r.whatToDo}', isNot(matches(_pay)));
        expect(r.reason, contains('Free plan'));
      }
      expect(describeRefusal(bill).whatToDo, startsWith('The bill is NOT in the books.'));
    });

    test('a refused bill, APK: unchanged', () {
      debugDistribution = Distribution.github;
      final r = describeRefusal(bill);
      expect(r.reason, endsWith('Upgrade the plan to make more bills this month.'));
      expect(r.whatToDo, contains('Upgrade the plan in Settings'));
    });
  });

  group('database banners', () {
    Future<void> banners(WidgetTester tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          bannersProvider.overrideWith((ref) async => [
                {'title': 'Upgrade to Pro', 'subtitle': 'Rs 499'}
              ]),
        ],
        child: const MaterialApp(home: Scaffold(body: BannerCarousel())),
      ));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('Play shows none', (tester) async {
      debugDistribution = Distribution.play;
      await banners(tester);
      expect(find.text('Upgrade to Pro'), findsNothing);
    });

    testWidgets('the APK shows them', (tester) async {
      debugDistribution = Distribution.github;
      await banners(tester);
      expect(find.text('Upgrade to Pro'), findsOneWidget);
    });
  });

  group('details for support', () {
    const bill = 'PostgrestException(message: PLAN_BILL_LIMIT: This shop has made 50 of its 50 bills '
        'for Dec 2026 on the Free plan. Upgrade the plan to make more bills this month., code: P0001, '
        'details: Forbidden)';
    ErrorReport report() => ErrorReport(
          result: classifyQueued(QueuedState.refused, bill),
          reference: 'K7QM4XRT',
          at: DateTime.utc(2026, 11, 27),
          screen: 'Sales on this phone',
          action: 'Send queued sale',
          appVersion: '1.0 (1)',
          platform: 'android',
          tenantId: 't',
          userId: null,
          raw: bill,
        );

    testWidgets('Play: no upgrade sentence shown or copied; code and reference stay', (tester) async {
      debugDistribution = Distribution.play;
      final r = report();
      await _show(tester, Scaffold(body: ErrorDetailsSheet(report: r)));
      final raw = tester.widget<SelectableText>(find.byType(SelectableText)).data!;
      for (final text in [raw, r.copyText(), _screen(tester)]) {
        expect(text, isNot(matches(_pay)));
      }
      expect(raw, contains('PLAN_BILL_LIMIT'));
      expect(raw, contains('code: P0001'));
      expect(r.copyText(), contains('K7QM4XRT'));
      expect(r.copyText(), contains(r.result.chip));
    });

    test('APK: as the server wrote it', () {
      debugDistribution = Distribution.github;
      expect(report().copyText(), contains('Upgrade the plan to make more bills this month.'));
    });
  });

  test('the Play manifest takes the location service out', () {
    final xml = File('android/app/src/play/AndroidManifest.xml').readAsStringSync();
    expect(
        RegExp(r'<service\s+android:name="com\.baseflow\.geolocator\.GeolocatorLocationService"\s+tools:node="remove"')
            .hasMatch(xml),
        isTrue);
  });

  group('location', () {
    const channel = MethodChannel('flutter.baseflow.com/geolocator');
    final calls = <String>[];
    setUp(() {
      calls.clear();
      TestWidgetsFlutterBinding.ensureInitialized()
          .defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (c) async {
        calls.add(c.method);
        return false; // location service off: the APK stops after asking
      });
    });

    test('Play never touches the location plugin', () async {
      debugDistribution = Distribution.play;
      await recordVehicleLocation(tenantId: 't', vehicleId: 'v');
      expect(calls, isEmpty);
    });

    test('the APK still does', () async {
      debugDistribution = Distribution.github;
      await recordVehicleLocation(tenantId: 't', vehicleId: 'v');
      expect(calls, isNotEmpty);
    });

    test('the Play manifest takes the location permissions out', () {
      final xml = File('android/app/src/play/AndroidManifest.xml').readAsStringSync();
      for (final p in ['ACCESS_FINE_LOCATION', 'ACCESS_COARSE_LOCATION', 'ACCESS_BACKGROUND_LOCATION']) {
        expect(RegExp('android:name="android.permission.$p"\\s+tools:node="remove"').hasMatch(xml),
            isTrue, reason: p);
      }
      final main = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(main, contains('android.permission.ACCESS_FINE_LOCATION'));
    });
  });
}
