// The kind of shop (20270312): the phone's defaults are the web's, a shop that
// chose nothing keeps today's menu, and only the owner can change the kind.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/business/business_kind.dart';
import 'package:mobile_app/core/update/distribution.dart';
import 'package:mobile_app/features/settings/presentation/business_kind_section.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Tenant _tenant([Map<String, dynamic> more = const {}]) => Tenant.fromMap({
      'id': 't', 'name': 'Anjali Stores', 'slug': 'a', 'plan': 'PRO', 'status': 'ACTIVE', ...more,
    });

TenantContext _ctx(Tenant t, {String role = 'OWNER'}) => TenantContext(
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
      expect(js, contains('DEFAULT_MODULES.WHOLESALE = { ...DEFAULT_MODULES.RETAIL };'));
      expect(defaultSwitches('WHOLESALE', 'grocery'), defaultSwitches('RETAIL', null));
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

  group('Settings', () {
    final calls = <(String, String?, bool)>[];
    Object? fail;
    var play = false;
    var needsPlan = <String>[];

    Future<Map<String, dynamic>> server(String type, String? sells, bool apply) async {
      calls.add((type, sells, apply));
      if (fail != null) throw fail!;
      return {
        'applied': apply, 'type': type, 'sells': sells,
        'show': ['vehicles'], 'hide': ['supermarket'], 'stay': ['inventory'],
        'set_by_owner': ['payroll'], 'needs_plan': needsPlan, 'modules': {'payroll': false},
      };
    }

    Future<void> open(WidgetTester tester, Tenant t, {String role = 'OWNER'}) async {
      calls.clear();
      tester.view.physicalSize = const Size(1200, 3000);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => _ctx(t, role: role)),
          changeKindProvider.overrideWithValue(server),
          playBuildProvider.overrideWithValue(play),
        ],
        child: const MaterialApp(home: Scaffold(body: BusinessKindSection())),
      ));
      await tester.pumpAndSettle();
    }

    Tenant grocery() => _tenant({'business_type': 'RETAIL', 'sells': 'grocery', 'modules': <String, dynamic>{}});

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
