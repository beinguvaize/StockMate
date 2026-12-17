// Till bills on the phone (boards P1 to P4): the entry points, each list
// state, both writes (done / refused / no answer / offline), where the
// buttons go, the no-till shop and who may see it. Invented shop data only.
import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/features/sales/data/till_bills.dart';
import 'package:mobile_app/features/sales/presentation/providers/till_bills_provider.dart';
import 'package:mobile_app/features/sales/presentation/till_bills_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

TenantContext ctxFor(List<String> roles, {Map<dynamic, dynamic>? permissions}) => TenantContext(
      userProfile: UserProfile(
          id: 'U1', email: '', name: 'A', roles: roles, tenantId: 'T1', permissions: permissions),
      tenant: const Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'ENTERPRISE', status: 'ACTIVE'),
    );

Map<String, dynamic> refused({String id = 'a1b2c3d4-0000-4000-8000-000000000001'}) => {
      'id': id, 'op': 'SALE', 'ref_id': 's1', 'sale_id': 's1', 'device_id': 'd1',
      'bill_no': 'C1/26-27/1482', 'kind': 'REFUSED', 'code': 'NEGATIVE_STOCK_BLOCKED',
      'message': 'NEGATIVE_STOCK_BLOCKED: Rice 5 kg has 0.00 in stock and this bill needs 1.00',
      'status': 'OPEN', 'attempts': 2,
      'first_at': '2026-12-13T04:12:00Z', 'last_at': '2026-12-13T07:40:00Z',
      'payload': {
        'bill_no': 'C1/26-27/1482', 'billed_at': '2026-12-13T06:12:00Z', 'cashier_id': 'u1',
        'lines': [{'product_id': 'P1', 'qty': 1, 'unit_price': 420, 'gst_rate': 5}],
        'payments': [{'method': 'CASH', 'amount': 441}], 'client_total': 441,
      },
    };

Map<String, dynamic> flaggedStock() => {
      'id': 'f1000000-0000-4000-8000-000000000002', 'op': 'SALE', 'ref_id': 's3', 'sale_id': 's3',
      'device_id': 'd1', 'bill_no': 'C1/26-27/1479', 'kind': 'STOCK_BELOW_ZERO',
      'code': 'STOCK_BELOW_ZERO', 'status': 'OPEN', 'attempts': 1,
      'first_at': '2026-12-13T05:50:00Z', 'last_at': '2026-12-13T05:50:00Z',
      'detail': {'offline': true, 'lines': [{'product_id': 'P9', 'name': 'Oil 1 L', 'had': 4, 'sold': 6, 'short': 2}]},
    };

Map<String, dynamic> flaggedCredit() => {
      'id': 'f3000000-0000-4000-8000-000000000003', 'op': 'SALE', 'ref_id': 's5', 'sale_id': 's5',
      'bill_no': 'C2/26-27/865', 'kind': 'CREDIT_LIMIT_PASSED', 'status': 'OPEN',
      'first_at': '2026-12-12T14:25:00Z', 'last_at': '2026-12-12T14:25:00Z',
      'detail': {'customer_id': 'c1', 'owed_before': 20000, 'this_bill_adds': 3400, 'limit': 20000},
    };

Map<String, dynamic> shiftShort() => {
      'id': 'f5000000-0000-4000-8000-000000000005', 'op': 'SHIFT_CLOSE', 'ref_id': 'sh1',
      'device_id': 'd1', 'bill_no': null, 'kind': 'SHIFT_DIFFERENCE', 'status': 'OPEN',
      'first_at': '2026-12-12T15:35:00Z', 'last_at': '2026-12-12T15:35:00Z',
      'detail': {
        'counted': {'CASH': 18420}, 'expected_server': {'CASH': 18640}, 'difference': {'CASH': -220},
        'provisional': false, 'bills_on_till': 64, 'bills_on_server': 64,
      },
    };

Map<String, dynamic> listOf(List<Map<String, dynamic>> items) {
  final open = items.where((i) => i['status'] == 'OPEN').toList();
  return {
    'open_count': open.length,
    'refused_open': open.where((i) => i['kind'] == 'REFUSED').length,
    'items': items,
  };
}

class FakeApi implements TillBillsApi {
  bool online = true;
  bool hasTillSale = false;

  /// status -> answer (a Map) or an error to throw, or a Completer.
  final Map<String, Object> lists = {};
  Object resolveAnswer = {'ok': true, 'duplicate': false};
  final calls = <String>[];
  final resolved = <(String, String?)>[];

  @override
  Future<bool> isOnline() async => online;

  @override
  Future<Map<String, dynamic>> list(String status, int limit) async {
    calls.add('list $status $limit');
    final a = lists[status] ?? listOf(const []);
    if (a is Completer<Map<String, dynamic>>) return a.future;
    if (a is Map<String, dynamic>) return a;
    throw a;
  }

  @override
  Future<bool> anyTillSale(String tenantId) async {
    calls.add('till_sales');
    return hasTillSale;
  }

  @override
  Future<TillLookups> lookups(String tenantId, List<TillItem> items) async =>
      const TillLookups(products: {'P1': 'Rice 5 kg'}, users: {'u1': 'Cashier A'}, clients: {'c1': 'Test Traders'});

  @override
  Future<Map<String, dynamic>> resolve(String id, String? note) async {
    calls.add('resolve');
    resolved.add((id, note));
    final a = resolveAnswer;
    if (a is Map<String, dynamic>) return a;
    throw a;
  }

  @override
  Future<Map<String, dynamic>?> saleRow(String tenantId, String saleId) async => null;
}

class FakeNav extends TillBillsNav {
  final went = <String>[];
  @override
  Future<void> addStock(BuildContext context, WidgetRef ref, String productId) async =>
      went.add('addStock $productId');
  @override
  Future<void> correctStock(BuildContext context, WidgetRef ref, String productId) async =>
      went.add('correctStock $productId');
  @override
  Future<void> collect(BuildContext context, WidgetRef ref, String clientId) async =>
      went.add('collect $clientId');
  @override
  Future<void> openBill(BuildContext context, WidgetRef ref, String saleId) async =>
      went.add('openBill $saleId');
}

final now = DateTime.utc(2026, 12, 13, 8);

Future<void> pumpApp(WidgetTester t, Widget home,
    {required FakeApi api, FakeNav? nav, TenantContext? ctx}) async {
  t.view.physicalSize = const Size(390, 1600);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => ctx ?? ctxFor(['OWNER'])),
      tillBillsApiProvider.overrideWithValue(api),
      tillCheckDelayProvider.overrideWithValue(Duration.zero),
      connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
      tillBillsNavProvider.overrideWithValue(nav ?? FakeNav()),
    ],
    child: MaterialApp(
      // Reduced motion: the slide confirms on a tap and sheets open at once.
      builder: (c, child) =>
          MediaQuery(data: MediaQuery.of(c).copyWith(disableAnimations: true), child: child!),
      home: Scaffold(body: home),
    ),
  ));
  await t.pumpAndSettle();
}

/// The list screen, with the open list answered by [items].
Future<FakeApi> pumpList(WidgetTester t, List<Map<String, dynamic>> items,
    {FakeApi? api, FakeNav? nav, TenantContext? ctx}) async {
  final a = api ?? FakeApi();
  a.lists['OPEN'] ??= listOf(items);
  await pumpApp(t, TillBillsScreen(now: now), api: a, nav: nav, ctx: ctx);
  return a;
}

Future<void> tapPill(WidgetTester t, String label) async {
  await t.ensureVisible(find.text(label));
  await t.pumpAndSettle();
  await t.tap(find.text(label));
  await t.pumpAndSettle();
}

const _entries = Column(children: [TillBillsCard(), TillBillsDrawerEntry()]);

void main() {
  group('P1: the entry points', () {
    testWidgets('a shop with no till sees nothing new; two small reads, once', (t) async {
      final api = FakeApi()..lists['ALL'] = listOf(const []);
      await pumpApp(t, _entries, api: api);
      expect(find.byKey(const Key('till-refused-card')), findsNothing);
      expect(find.byKey(const Key('till-flagged-line')), findsNothing);
      expect(find.byKey(const Key('till-drawer-entry')), findsNothing);
      expect(api.calls, ['list ALL 1', 'till_sales']);
    });

    testWidgets('a till with nothing open: drawer row without a count, no card', (t) async {
      final api = FakeApi()
        ..lists['ALL'] = listOf(const [])
        ..hasTillSale = true;
      await pumpApp(t, _entries, api: api);
      expect(find.byKey(const Key('till-refused-card')), findsNothing);
      expect(find.byKey(const Key('till-drawer-entry')), findsOneWidget);
      expect(find.byKey(const Key('till-drawer-badge-bad')), findsNothing);
      expect(find.byKey(const Key('till-drawer-badge-warn')), findsNothing);
    });

    testWidgets('refused: the red card and a red count; the till_sales read is skipped', (t) async {
      final api = FakeApi()
        ..lists['ALL'] = {'open_count': 8, 'refused_open': 2, 'items': [refused()]};
      await pumpApp(t, _entries, api: api);
      expect(find.text('2 till bills refused'), findsOneWidget);
      expect(find.text('Not in your sales yet · 6 more to check'), findsOneWidget);
      expect(find.byKey(const Key('till-drawer-badge-bad')), findsOneWidget);
      expect(find.text('8'), findsOneWidget);
      expect(api.calls, ['list ALL 1']);
    });

    testWidgets('flagged only: the quiet grey line and an amber count, no red card', (t) async {
      final api = FakeApi()
        ..lists['ALL'] = {'open_count': 6, 'refused_open': 0, 'items': [flaggedStock()]};
      await pumpApp(t, _entries, api: api);
      expect(find.byKey(const Key('till-refused-card')), findsNothing);
      expect(find.text('6 till bills to check'), findsOneWidget);
      expect(find.byKey(const Key('till-drawer-badge-warn')), findsOneWidget);
    });

    testWidgets('the card opens the list', (t) async {
      final api = FakeApi()
        ..lists['ALL'] = {'open_count': 1, 'refused_open': 1, 'items': [refused()]}
        ..lists['OPEN'] = listOf([refused()]);
      await pumpApp(t, const TillBillsCard(), api: api);
      await t.tap(find.byKey(const Key('till-refused-card')));
      await t.pumpAndSettle();
      expect(find.text('Till bills'), findsOneWidget);
      expect(find.text('Rice 5 kg had no stock left'), findsOneWidget);
    });

    for (final role in ['STAFF', 'SALES', 'INVENTORY', 'DRIVER']) {
      testWidgets('$role login: never asks, sees nothing', (t) async {
        final api = FakeApi()
          ..lists['ALL'] = {'open_count': 8, 'refused_open': 2, 'items': [refused()]};
        await pumpApp(t, _entries,
            api: api, ctx: ctxFor([role], permissions: {'sales': {'edit': true}}));
        expect(api.calls, isEmpty);
        expect(find.byKey(const Key('till-refused-card')), findsNothing);
        expect(find.byKey(const Key('till-drawer-entry')), findsNothing);
      });
    }

    testWidgets('a custom login with sales.edit is asked; without it, not', (t) async {
      final yes = FakeApi()
        ..lists['ALL'] = {'open_count': 1, 'refused_open': 1, 'items': [refused()]};
      await pumpApp(t, _entries, api: yes, ctx: ctxFor(['CUSTOM'], permissions: {'sales': {'edit': true}}));
      expect(find.text('1 till bill refused'), findsOneWidget);

      final no = FakeApi()
        ..lists['ALL'] = {'open_count': 1, 'refused_open': 1, 'items': [refused()]};
      await pumpApp(t, _entries, api: no, ctx: ctxFor(['CUSTOM'], permissions: {'sales': {'view': true}}));
      expect(no.calls, isEmpty);
    });

    testWidgets('offline at the check: nothing is asked and nothing shows', (t) async {
      final api = FakeApi()
        ..online = false
        ..lists['ALL'] = {'open_count': 1, 'refused_open': 1, 'items': [refused()]};
      await pumpApp(t, _entries, api: api);
      expect(api.calls, isEmpty);
      expect(find.byKey(const Key('till-refused-card')), findsNothing);
    });

    testWidgets('the check failing shows nothing and keeps quiet (logged)', (t) async {
      final api = FakeApi()..lists['ALL'] = const PostgrestException(message: 'boom', code: '500');
      await pumpApp(t, _entries, api: api);
      expect(find.byKey(const Key('till-refused-card')), findsNothing);
      expect(find.byKey(const Key('till-drawer-entry')), findsNothing);
    });
  });

  group('P2: the list states', () {
    testWidgets('loading', (t) async {
      final api = FakeApi();
      final c = Completer<Map<String, dynamic>>();
      api.lists['OPEN'] = c;
      t.view.physicalSize = const Size(390, 1600);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => ctxFor(['OWNER'])),
          tillBillsApiProvider.overrideWithValue(api),
          tillCheckDelayProvider.overrideWithValue(Duration.zero),
          connectivityProvider.overrideWith((ref) => Stream.value(ConnectivityResult.wifi)),
        ],
        child: MaterialApp(home: TillBillsScreen(now: now)),
      ));
      await t.pump();
      await t.pump();
      expect(find.byKey(const Key('till-loading')), findsOneWidget);
      c.complete(listOf(const []));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('till-loading')), findsNothing);
      expect(find.text('Nothing needs attention'), findsOneWidget);
    });

    testWidgets('nothing open: all clear', (t) async {
      await pumpList(t, const []);
      expect(find.text('Nothing needs attention'), findsOneWidget);
      expect(find.text('Every bill your tills have sent is in your books.'), findsOneWidget);
    });

    testWidgets('refused first in red, then flagged; counts on the pills', (t) async {
      await pumpList(t, [flaggedStock(), refused(), shiftShort()]);
      expect(find.text('All 3'), findsOneWidget);
      expect(find.text('Refused 1'), findsOneWidget);
      expect(find.text('Flagged 2'), findsOneWidget);
      expect(find.text('Dealt with'), findsOneWidget);
      expect(find.text('REFUSED · NOT IN YOUR BOOKS'), findsOneWidget);
      expect(find.text('FLAGGED · BOOKED, WORTH A LOOK'), findsOneWidget);
      final r = t.getTopLeft(find.text('Rice 5 kg had no stock left')).dy;
      final f = t.getTopLeft(find.text('Sold more than the stock showed')).dy;
      expect(r, lessThan(f));
      expect(find.text('₹441.00'), findsOneWidget);
      expect(find.textContaining('Refused · '), findsOneWidget);
      // A shift short is amber words, never red.
      expect(find.text('−₹220.00'), findsOneWidget);
      final short = t.widget<Text>(find.text('Cash short'));
      expect(short.style!.color, isNot(const Color(0xFFB91C1C)));
    });

    testWidgets('filters: refused only, flagged only', (t) async {
      await pumpList(t, [flaggedStock(), refused()]);
      await tapPill(t, 'Refused 1');
      expect(find.text('Rice 5 kg had no stock left'), findsOneWidget);
      expect(find.text('Sold more than the stock showed'), findsNothing);
      await tapPill(t, 'Flagged 1');
      expect(find.text('Rice 5 kg had no stock left'), findsNothing);
      expect(find.text('Sold more than the stock showed'), findsOneWidget);
    });

    testWidgets('dealt with: its own read, and how each was closed', (t) async {
      final api = FakeApi()
        ..lists['RESOLVED'] = listOf([
          {...refused(), 'status': 'RESOLVED', 'resolution_note': 'customer left', 'resolved_at': '2026-12-12T10:00:00Z'},
        ]);
      await pumpList(t, const [], api: api);
      await tapPill(t, 'Dealt with');
      expect(api.calls, contains('list RESOLVED 500'));
      expect(find.textContaining('Set aside: customer left'), findsOneWidget);
    });

    testWidgets('dealt with, empty', (t) async {
      await pumpList(t, const []);
      await tapPill(t, 'Dealt with');
      expect(find.text('Nothing dealt with yet'), findsOneWidget);
    });

    testWidgets('read error: the server reason and Try again', (t) async {
      final api = FakeApi()..lists['OPEN'] = const PostgrestException(message: 'boom', code: 'XX000');
      await pumpList(t, const [], api: api);
      expect(find.textContaining('Could not read till bills. The server said: boom'), findsOneWidget);
      api.lists['OPEN'] = listOf([refused()]);
      await t.tap(find.byKey(const Key('till-try-again')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('till-read-error')), findsNothing);
      expect(find.text('Rice 5 kg had no stock left'), findsOneWidget);
    });

    testWidgets('read with no answer: says so, never a made-up reason', (t) async {
      final api = FakeApi()..lists['OPEN'] = TimeoutException('slow');
      await pumpList(t, const [], api: api);
      expect(find.textContaining('Could not read till bills. No answer from the server.'), findsOneWidget);
      expect(find.byKey(const Key('till-try-again')), findsOneWidget);
    });

    testWidgets('offline, never loaded: the no-internet line, nothing asked', (t) async {
      final api = FakeApi()..online = false;
      await pumpList(t, [refused()], api: api);
      expect(find.byKey(const Key('till-offline')), findsOneWidget);
      expect(find.textContaining('Till bills need the internet'), findsOneWidget);
      expect(api.calls.where((c) => c.startsWith('list OPEN')), isEmpty);
    });

    testWidgets('offline after a load: the last list stays, read-only', (t) async {
      final api = FakeApi();
      await pumpList(t, [refused(), flaggedStock()], api: api);
      api.online = false;
      await t.fling(find.byType(ListView), const Offset(0, 400), 1000);
      await t.pumpAndSettle();
      expect(find.byKey(const Key('till-offline')), findsOneWidget);
      expect(find.textContaining('as loaded at'), findsOneWidget);
      expect(find.text('Rice 5 kg had no stock left'), findsOneWidget);
      await t.tap(find.text('Rice 5 kg had no stock left'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('till-set-aside')), findsNothing);
      expect(find.byKey(const Key('till-read-only')), findsOneWidget);
      // Add stock only opens a screen: still offered.
      expect(find.byKey(const Key('till-add-stock')), findsOneWidget);
      Navigator.of(t.element(find.text('Bill C1/26-27/1482'))).pop();
      await t.pumpAndSettle();
      await t.tap(find.text('Sold more than the stock showed'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('till-mark-seen')), findsNothing);
      expect(find.byKey(const Key('till-read-only')), findsOneWidget);
    });

    testWidgets('a login that may not review: the owner-only screen, nothing asked', (t) async {
      final api = FakeApi();
      await pumpList(t, [refused()], api: api, ctx: ctxFor(['STAFF']));
      expect(find.byKey(const Key('till-no-access')), findsOneWidget);
      expect(api.calls, isEmpty);
    });
  });

  group('P3: Set aside', () {
    Future<FakeApi> openRefused(WidgetTester t, {FakeApi? api, FakeNav? nav}) async {
      final a = await pumpList(t, [refused()], api: api, nav: nav);
      await t.tap(find.text('Rice 5 kg had no stock left'));
      await t.pumpAndSettle();
      expect(find.text('Bill C1/26-27/1482'), findsOneWidget);
      return a;
    }

    Future<void> setAside(WidgetTester t, {String note = ''}) async {
      await t.tap(find.byKey(const Key('till-set-aside')));
      await t.pumpAndSettle();
      expect(find.text('Set this bill aside?'), findsOneWidget);
      if (note.isNotEmpty) {
        await t.enterText(find.descendant(of: find.byKey(const Key('till-note')), matching: find.byType(TextField)), note);
      }
      await t.tap(find.byKey(const Key('till-slide')));
      await t.pumpAndSettle();
    }

    testWidgets('the refused bill: reason, steps, the bill as sent, the code', (t) async {
      await openRefused(t);
      expect(find.text('Rice 5 kg had no stock left.'), findsOneWidget);
      expect(find.textContaining('Your shop stops sales below zero, so this bill was not booked.'), findsOneWidget);
      expect(find.textContaining('The customer paid ₹441.00 in cash'), findsOneWidget);
      expect(find.text('Add the stock for Rice 5 kg (a purchase or a stock count).'), findsOneWidget);
      expect(find.textContaining('On Counter 1 (C1), open Waiting bills'), findsOneWidget);
      expect(find.text('1 × ₹420.00 · GST 5%'), findsOneWidget);
      expect(find.text('NEGATIVE_STOCK_BLOCKED · ref a1b2-c3d4'), findsOneWidget);
    });

    testWidgets('goes through: optional note sent, back to the list, re-read', (t) async {
      final api = await openRefused(t);
      api.lists['OPEN'] = listOf(const []);
      await setAside(t, note: '  customer left  ');
      expect(api.resolved, [('a1b2c3d4-0000-4000-8000-000000000001', 'customer left')]);
      expect(find.text('Bill C1/26-27/1482'), findsNothing);
      expect(find.text('Set aside. It stays out of your books.'), findsOneWidget);
      expect(api.calls.where((c) => c == 'list OPEN 500').length, 2);
      expect(find.text('Nothing needs attention'), findsOneWidget);
    });

    testWidgets('no note: sent as null', (t) async {
      final api = await openRefused(t);
      await setAside(t);
      expect(api.resolved.single.$2, null);
    });

    testWidgets('refused by the server: its own reason, the bill stays', (t) async {
      final api = FakeApi()
        ..resolveAnswer = const PostgrestException(
            message: 'TILL_EXCEPTION_UNKNOWN: no such till exception in this shop', code: 'P0002');
      await openRefused(t, api: api);
      await setAside(t);
      expect(find.text('The server said: TILL_EXCEPTION_UNKNOWN: no such till exception in this shop'),
          findsOneWidget);
      expect(find.text('Bill C1/26-27/1482'), findsOneWidget);
      expect(find.byKey(const Key('till-check-again')), findsNothing);
    });

    testWidgets('no answer: may have gone through, Check again finds it done', (t) async {
      final api = FakeApi()..resolveAnswer = TimeoutException('no reply');
      await openRefused(t, api: api);
      await setAside(t);
      expect(find.text(tillNoAnswerText), findsOneWidget);
      expect(find.textContaining('Not saved'), findsNothing);
      api.lists['OPEN'] = listOf(const []);
      await t.tap(find.byKey(const Key('till-check-again')));
      await t.pumpAndSettle();
      expect(find.text('Bill C1/26-27/1482'), findsNothing);
      expect(find.text(kWentThrough), findsOneWidget);
    });

    testWidgets('no answer, still open on a re-read: may try again', (t) async {
      final api = FakeApi()..resolveAnswer = TimeoutException('no reply');
      await openRefused(t, api: api);
      await setAside(t);
      await t.tap(find.byKey(const Key('till-check-again')));
      await t.pumpAndSettle();
      expect(find.textContaining('It is still open'), findsOneWidget);
      expect(find.byKey(const Key('till-set-aside')), findsOneWidget);
    });

    testWidgets('offline at the slide: nothing sent, says it needs the internet', (t) async {
      final api = await openRefused(t);
      api.online = false;
      await setAside(t);
      expect(api.resolved, isEmpty);
      expect(find.text(kSetAsideNeedsInternet), findsOneWidget);
      expect(find.text('Bill C1/26-27/1482'), findsOneWidget);
    });

    testWidgets('Add stock opens the product the refusal names', (t) async {
      final nav = FakeNav();
      await openRefused(t, nav: nav);
      await t.tap(find.byKey(const Key('till-add-stock')));
      await t.pumpAndSettle();
      expect(nav.went, ['addStock P1']);
    });
  });

  group('P4: Mark as seen', () {
    Future<FakeApi> openFlag(WidgetTester t, Map<String, dynamic> item,
        {FakeApi? api, FakeNav? nav, String? tapText}) async {
      final a = await pumpList(t, [item], api: api, nav: nav);
      await t.tap(find.text(tapText ?? describeItem(item).title));
      await t.pumpAndSettle();
      return a;
    }

    testWidgets('the flagged bill: booked box, figures, the code', (t) async {
      await openFlag(t, flaggedStock());
      expect(find.textContaining('This bill is in your books. Nothing is missing.'), findsOneWidget);
      expect(find.text('Had 4 · sold 6'), findsOneWidget);
      expect(find.text('Short by'), findsOneWidget);
      expect(find.text('STOCK_BELOW_ZERO · ref f100-0000'), findsOneWidget);
    });

    testWidgets('goes through: the sheet closes and the list is re-read', (t) async {
      final api = await openFlag(t, flaggedStock());
      api.lists['OPEN'] = listOf(const []);
      await t.tap(find.byKey(const Key('till-mark-seen')));
      await t.pumpAndSettle();
      expect(api.resolved, [('f1000000-0000-4000-8000-000000000002', null)]);
      expect(find.text('Marked as seen.'), findsOneWidget);
      expect(find.text('Nothing needs attention'), findsOneWidget);
    });

    testWidgets('refused by the server: its own reason, the row stays', (t) async {
      final api = FakeApi()..resolveAnswer = const PostgrestException(message: 'Access denied', code: '42501');
      await openFlag(t, flaggedStock(), api: api);
      await t.tap(find.byKey(const Key('till-mark-seen')));
      await t.pumpAndSettle();
      expect(find.text('The server said: Access denied'), findsOneWidget);
      expect(find.byKey(const Key('till-mark-seen')), findsOneWidget);
    });

    testWidgets('no answer: may have gone through, offers Check again', (t) async {
      final api = FakeApi()..resolveAnswer = const PostgrestException(message: 'Bad gateway', code: '502');
      await openFlag(t, flaggedStock(), api: api);
      await t.tap(find.byKey(const Key('till-mark-seen')));
      await t.pumpAndSettle();
      expect(find.text(tillNoAnswerText), findsOneWidget);
      api.lists['OPEN'] = listOf(const []);
      await t.tap(find.byKey(const Key('till-check-again')));
      await t.pumpAndSettle();
      expect(find.text(kWentThrough), findsOneWidget);
    });

    testWidgets('offline: nothing sent, says it needs the internet', (t) async {
      final api = await openFlag(t, flaggedStock());
      api.online = false;
      await t.tap(find.byKey(const Key('till-mark-seen')));
      await t.pumpAndSettle();
      expect(api.resolved, isEmpty);
      expect(find.text(kMarkSeenNeedsInternet), findsOneWidget);
    });

    testWidgets('Correct stock and Open bill go where they say', (t) async {
      final nav = FakeNav();
      await openFlag(t, flaggedStock(), nav: nav);
      await t.tap(find.byKey(const Key('till-correct-stock')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('till-open-bill')));
      await t.pumpAndSettle();
      expect(nav.went, ['correctStock P9', 'openBill s3']);
    });

    testWidgets('credit limit: Collect payment opens the customer', (t) async {
      final nav = FakeNav();
      await openFlag(t, flaggedCredit(), nav: nav);
      expect(find.text('Over the limit by'), findsOneWidget);
      await t.tap(find.byKey(const Key('till-collect')));
      await t.pumpAndSettle();
      expect(nav.went, ['collect c1']);
    });

    testWidgets('shift short: amber box, no Open bill', (t) async {
      await openFlag(t, shiftShort(), tapText: 'Drawer count did not match');
      expect(find.textContaining('Cash was ₹220.00 short at close.'), findsOneWidget);
      expect(find.byKey(const Key('till-open-bill')), findsNothing);
      expect(find.byKey(const Key('till-mark-seen')), findsOneWidget);
    });
  });
}
