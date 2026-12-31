// The kind of shop (20270312): the phone's defaults are the web's, a shop that
// chose nothing keeps today's menu, and only the owner can change the kind.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/business/business_kind.dart';
import 'package:mobile_app/core/update/distribution.dart';
import 'package:mobile_app/features/logistics/data/models/route.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/settings/presentation/business_kind_section.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Tenant _tenant([Map<String, dynamic> more = const {}]) => Tenant.fromMap({
      'id': 't', 'name': 'Anjali Stores', 'slug': 'a', 'plan': 'PRO', 'status': 'ACTIVE', ...more,
    });

TenantContext _ctx(Tenant t, {String role = 'OWNER', bool fromServer = true}) => TenantContext(
    fromServer: fromServer,
    userProfile: UserProfile(id: 'u', email: 'a@example.com', name: 'A', roles: [role], tenantId: 't'), tenant: t);

/// The switches this file's web side declares, read from its source.
Map<String, bool> _switches(String block) => {
      for (final m in RegExp(r'(\w+): (true|false)').allMatches(block.replaceAll(RegExp(r'//.*'), '')))
        if (kSwitchKeys.contains(m[1])) m[1]!: m[2] == 'true'
    };

void main() {
  group('one table with the web (src/lib/verticals.js)', () {
    final js = File('../src/lib/verticals.js').readAsStringSync();

    test('the defaults of every kind', () {
      final table = js.substring(js.indexOf('export const DEFAULT_MODULES'), js.indexOf('DEFAULT_MODULES.WHOLESALE'));
      for (final type in ['RETAIL', 'RESTAURANT', 'SERVICES']) {
        final at = table.indexOf('\n  $type: {');
        final web = _switches(table.substring(at, table.indexOf('\n  },', at)));
        expect(web.keys.toSet(), kSwitchKeys.toSet(), reason: type);
        expect(defaultSwitches(type, null), web, reason: type);
      }
      expect(js, contains('DEFAULT_MODULES.WHOLESALE = { ...DEFAULT_MODULES.RETAIL, manufacturing: false };'));
      expect(defaultSwitches('WHOLESALE', 'grocery'), {...defaultSwitches('RETAIL', null), 'manufacturing': false});
    });

    test('what a shop sells', () {
      final at = js.indexOf('export const SELLS_DEFAULTS');
      final block = js.substring(at, js.indexOf('\n};', at));
      final web = {
        for (final m in RegExp(r'^  (\w+):\s*\{(.*)\},', multiLine: true).allMatches(block)) m[1]!: _switches(m[2]!)
      };
      expect(web.keys.toSet(), kSells.keys.toSet());
      for (final e in web.entries) {
        expect(defaultSwitches('RETAIL', e.key), {...defaultSwitches('RETAIL', null), ...e.value}, reason: e.key);
      }
    });
  });

  group('what a shop sees', () {
    test('a server without 20270312: everything, whatever the row says', () {
      final t = _tenant({'business_type': 'RESTAURANT', 'modules': {'payroll': false}});
      for (final f in ['payroll', 'logistics', 'manufacturing', 'inventory']) {
        expect(shopShows(t, f), isTrue, reason: f);
      }
    });

    test('a shop that chose nothing keeps today\'s menu', () {
      for (final type in ['RETAIL', 'RESTAURANT', 'SERVICES']) {
        final t = _tenant({'business_type': type, 'sells': null, 'modules': <String, dynamic>{}});
        for (final f in ['payroll', 'logistics', 'manufacturing', 'inventory']) {
          expect(shopShows(t, f), isTrue, reason: '$type $f');
        }
      }
    });

    test('grocery hides the van and manufacturing; the owner\'s switches win', () {
      final t = _tenant({'business_type': 'RETAIL', 'sells': 'grocery', 'modules': {'payroll': false}});
      expect(shopShows(t, 'logistics'), isFalse);
      expect(shopShows(t, 'manufacturing'), isFalse);
      expect(shopShows(t, 'payroll'), isFalse);
      expect(shopShows(t, 'inventory'), isTrue);
      expect(shopShows(t, 'reports'), isTrue);
      final back = _tenant({'business_type': 'RETAIL', 'sells': 'grocery', 'modules': {'vehicles': true}});
      expect(shopShows(back, 'logistics'), isTrue);
    });
  });

  testWidgets('My Route stays while the driver has an open route', (tester) async {
    Future<void> with_(Tenant t, bool open) async {
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [
          activeRouteProvider.overrideWith((ref) => Stream.value(
              open ? LogisticRoute.fromJson({'id': 'r', 'status': 'ACTIVE'}) : null)),
        ],
        child: MaterialApp(
            home: Consumer(builder: (_, ref, __) => Text('${openRouteKeepsMyRoute(ref, t)}'))),
      ));
      await tester.pumpAndSettle();
    }

    final grocer = _tenant({'business_type': 'RETAIL', 'sells': 'grocery', 'modules': <String, dynamic>{}});
    await with_(grocer, true);
    expect(find.text('true'), findsOneWidget);
    await with_(grocer, false);
    expect(find.text('false'), findsOneWidget);
    for (final f in ['dashboard/presentation/dashboard_screen', 'menu/presentation/menu_screen']) {
      expect(File('lib/features/$f.dart').readAsStringSync(), contains('openRouteKeepsMyRoute(ref, ctx?.tenant)'), reason: f);
    }
  });

  group('Settings', () {
    late WidgetRef phone;
    final calls = <(String, String?, bool)>[];
    Object? fail;
    var play = false;
    var fromServer = true;
    var rowFail = false;
    var reads = 0;
    Map<String, String>? blocked;
    Tenant? row;
    var needsPlan = <String>[];

    Future<Map<String, dynamic>> server(String type, String? sells, bool apply) async {
      calls.add((type, sells, apply));
      if (fail != null) throw fail!;
      return {
        'applied': apply, 'type': type, 'sells': sells,
        'show': ['vehicles'], 'hide': ['supermarket'], 'stay': ['inventory'],
        'set_by_owner': ['payroll'], 'needs_plan': needsPlan, 'modules': {'payroll': false},
        if (blocked != null) 'blocked': blocked,
      };
    }

    Future<void> open(WidgetTester tester, Tenant t, {String role = 'OWNER'}) async {
      calls.clear();
      reads = 0;
      tester.view.physicalSize = const Size(1200, 3000);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          // `row` is what the server holds; a reload of the shop reads it.
          tenantContextProvider.overrideWith((ref) async {
            reads++;
            return _ctx(row ?? t, role: role, fromServer: fromServer);
          }),
          readShopRowProvider.overrideWithValue(() async {
            if (rowFail) throw const SocketException('no network');
            final r = row ?? t;
            return {
              'id': r.id, 'name': r.name, 'slug': r.slug, 'plan': r.plan, 'status': r.status,
              'business_type': r.businessType, 'sells': r.sells, 'modules': r.modules,
            };
          }),
          changeKindProvider.overrideWithValue(server),
          playBuildProvider.overrideWithValue(play),
        ],
        child: MaterialApp(
            home: Scaffold(
                body: Consumer(builder: (context, ref, _) {
          phone = ref;
          return const BusinessKindSection();
        }))),
      ));
      await tester.pumpAndSettle();
    }

    Tenant grocery() => _tenant({'business_type': 'RETAIL', 'sells': 'grocery', 'modules': <String, dynamic>{}});

    Future<void> refresh(WidgetTester tester) async {
      await rereadShopKind(phone);
      await tester.pumpAndSettle();
    }

    Future<void> toVan(WidgetTester tester) async {
      await tester.tap(find.text('Kind of business'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Van / wholesale distribution'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    }

    setUp(() {
      fail = null;
      play = false;
      fromServer = true;
      rowFail = false;
      blocked = null;
      row = null;
      needsPlan = [];
    });

    testWidgets('a server without 20270312: no row at all', (tester) async {
      await open(tester, _tenant({'business_type': 'RETAIL'}));
      expect(find.text('Kind of business'), findsNothing);
      expect(find.text('YOUR SHOP'), findsNothing);
    });

    testWidgets('staff see it locked and cannot open it', (tester) async {
      await open(tester, grocery(), role: 'STAFF');
      expect(find.text('Shop, Grocery · set by owner'), findsOneWidget);
      await tester.tap(find.text('Kind of business'));
      await tester.pumpAndSettle();
      expect(find.text('Van / wholesale distribution'), findsNothing);
    });

    testWidgets('the lists are asked first; Change applies', (tester) async {
      await open(tester, grocery());
      expect(find.text('Shop, Grocery'), findsOneWidget);
      await toVan(tester);
      expect(calls, [('WHOLESALE', null, false)]);
      expect(find.text('Change to Van / wholesale?'), findsOneWidget);
      expect(find.text('Anjali Stores is a Shop, Grocery now.'), findsOneWidget);
      expect(find.text('Vehicles, My Route'), findsOneWidget);
      expect(find.text('Weighing-scale labels (used on the web)'), findsOneWidget);
      expect(find.text('Payroll: off'), findsOneWidget);
      expect(find.text('No data is deleted'), findsOneWidget);
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(calls.last, ('WHOLESALE', null, true));
      expect(find.text('Change to Van / wholesale?'), findsNothing);
      expect(find.text('Kind of business'), findsOneWidget);
    });

    testWidgets('Keep as it is writes nothing', (tester) async {
      await open(tester, grocery());
      await toVan(tester);
      await tester.tap(find.text('Keep as it is'));
      await tester.pumpAndSettle();
      expect(calls, [('WHOLESALE', null, false)]);
    });

    testWidgets('what you sell is changed the same way; no change asks nothing', (tester) async {
      await open(tester, grocery());
      await tester.tap(find.text('Kind of business'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      await tester.tap(find.text('Kind of business'));
      await tester.pumpAndSettle();
      expect(find.text('Coming soon'), findsNWidgets(2));
      await tester.tap(find.text('What you sell'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hardware'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(calls, [('RETAIL', 'hardware', false)]);
      expect(find.text('Change to Shop, Hardware?'), findsOneWidget);
    });

    testWidgets('a refusal is said in the server\'s words', (tester) async {
      await open(tester, grocery());
      fail = const PostgrestException(message: 'Only the owner of the shop can change this.', code: '42501', hint: 'NOT_OWNER');
      await toVan(tester);
      expect(find.text('Only the owner of the shop can change this.'), findsOneWidget);
    });

    testWidgets('no internet: says so, and after Change says it may have gone through', (tester) async {
      await open(tester, grocery());
      fail = const SocketException('Failed host lookup');
      await toVan(tester);
      expect(find.textContaining('needs the internet'), findsOneWidget);
      expect(find.text('Change to Van / wholesale?'), findsNothing);
    });

    testWidgets('after Change, a lost answer is not called unchanged', (tester) async {
      await open(tester, grocery());
      await toVan(tester);
      fail = const SocketException('Connection reset');
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(find.textContaining('may or may not have changed'), findsOneWidget);
    });

    testWidgets('changing back after a lost answer compares with the shop as it is now', (tester) async {
      await open(tester, grocery());
      await toVan(tester);
      row = _tenant({'business_type': 'WHOLESALE', 'sells': null, 'modules': <String, dynamic>{}});
      fail = const SocketException('Connection reset');
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      fail = null;
      // Both sheets are still open: close the confirm sheet, then choose Shop.
      await tester.tap(find.text('Keep as it is'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Shop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(calls.last.$1, 'RETAIL');
      expect(find.text('Anjali Stores is a Van / wholesale now.'), findsOneWidget);
    });

    testWidgets('changed on the web while the confirm sheet is open: asked again', (tester) async {
      await open(tester, grocery());
      await toVan(tester);
      row = _tenant({'business_type': 'RETAIL', 'sells': 'hardware', 'modules': <String, dynamic>{}});
      await refresh(tester);
      expect(find.text('Anjali Stores is a Shop, Hardware now.'), findsOneWidget);
      expect(calls, [('WHOLESALE', null, false), ('WHOLESALE', null, false)]);
    });

    testWidgets('an open van route: the server\'s words, before the button', (tester) async {
      blocked = {'code': 'ROUTE_OPEN', 'message': 'A van route is still open. Finish it first, then change.'};
      await open(tester, grocery());
      await toVan(tester);
      expect(find.text('A van route is still open. Finish it first, then change.'), findsOneWidget);
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(calls, [('WHOLESALE', null, false)]);
    });

    testWidgets('a route opened in between: the refusal in the server\'s words', (tester) async {
      await open(tester, grocery());
      await toVan(tester);
      fail = const PostgrestException(
          message: 'A van route is still open. Finish it first, then change.', code: '22023', hint: 'ROUTE_OPEN');
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(find.text('A van route is still open. Finish it first, then change.'), findsOneWidget);
    });

    testWidgets('the saved copy is not shown as checked', (tester) async {
      fromServer = false;
      await open(tester, grocery());
      expect(find.text('Shop, Grocery · not checked yet'), findsOneWidget);
    });

    testWidgets('the ordinary refresh reads the shop again; a failed read disturbs nothing', (tester) async {
      await open(tester, grocery());
      await refresh(tester);
      expect(reads, 1, reason: 'same kind: the shop is not loaded again');
      rowFail = true;
      await refresh(tester);
      expect(reads, 1);
      rowFail = false;
      row = _tenant({'business_type': 'WHOLESALE', 'sells': null, 'modules': <String, dynamic>{}});
      await refresh(tester);
      expect(reads, 2);
      expect(find.text('Van / wholesale'), findsOneWidget);
    });

    testWidgets('a Restaurant is told it cannot be chosen again', (tester) async {
      await open(tester, _tenant({'business_type': 'RESTAURANT', 'sells': null, 'modules': <String, dynamic>{}}));
      await tester.tap(find.text('Kind of business'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Shop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Restaurant cannot be chosen again'), findsOneWidget);
      expect(find.textContaining('change back'), findsNothing);
    });

    testWidgets('no answer, sheets closed: still said until the server is read again', (tester) async {
      await open(tester, grocery());
      await toVan(tester);
      fail = const SocketException('Connection reset');
      fromServer = false;
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      // Both sheets closed by a tap outside them.
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.text('Done'), findsNothing);
      expect(find.text(kChangeUnanswered), findsOneWidget);
      expect(find.text('Shop, Grocery · not checked yet'), findsOneWidget);
      fromServer = true;
      await refresh(tester);
      expect(find.text(kChangeUnanswered), findsNothing);
      expect(find.text('Shop, Grocery'), findsOneWidget);
    });

    testWidgets('a preview that got no answer is not called maybe saved', (tester) async {
      await open(tester, grocery());
      fail = const SocketException('Connection reset');
      await toVan(tester);
      expect(find.textContaining('Nothing was changed'), findsOneWidget);
      expect(find.textContaining('may'), findsNothing);
      expect(find.text(kChangeUnanswered), findsNothing);
    });

    testWidgets('a server without the change: not available yet', (tester) async {
      await open(tester, grocery());
      fail = const PostgrestException(message: 'Could not find the function', code: 'PGRST202');
      await toVan(tester);
      expect(find.text('This is not available yet. Nothing was changed.'), findsOneWidget);
    });

    for (final d in Distribution.values) {
      testWidgets('a module outside the plan: ${d.name}', (tester) async {
        play = d == Distribution.play;
        needsPlan = ['vehicles'];
        await open(tester, grocery());
        await toVan(tester);
        expect(find.textContaining('Not in your plan'), d == Distribution.play ? findsNothing : findsOneWidget);
        if (d == Distribution.play) {
          final said = tester.widgetList<Text>(find.byType(Text)).map((t) => t.data ?? '').join(' ');
          expect(said.toLowerCase(), isNot(matches(RegExp(r'plan|price|upgrade|₹|rs '))));
        }
      });
    }
  });
}
