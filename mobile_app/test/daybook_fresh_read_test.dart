// The Day Book while something is old or unread, on the real screen against a made-up server.
//
//  - "Use yesterday's closing" saves the closing of now, never an older one still on screen.
//  - A day that could not be read is read again by itself.
//  - While the day's own row is unread, no old count stands in the field as the saved one.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_service.dart' show SyncService, WaitingBill;
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:supabase_flutter/supabase_flutter.dart';

const owner = TenantContext(
  userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

class NoBills extends Fake implements SyncService {
  @override
  Future<List<WaitingBill>> waitingBills() async => const [];
}

const a = '2026-12-17', b = '2026-12-16';

class Srv {
  final rows = <String, Map<String, dynamic>>{};
  final saves = <Map<String, dynamic>>[];
  bool rowDown = false, beforeDown = false, listDown = false;
  void put(String d, {num? count, num opening = 500, bool closed = false}) => rows[d] = {
        'id': 'D$d', 'tenant_id': 'T1', 'date': d, 'opening_balance': opening, 'closing_balance': opening,
        'total_sales': 0, 'total_expenses': 0, 'physical_cash': count, 'is_closed': closed,
        'variance': count == null ? null : count - opening,
      };
  String stamp(String d) => jsonEncode([rows[d]?['physical_cash'], rows[d]?['opening_balance'], rows[d]?['is_closed']]);
  Future<http.Response> call(http.Request q) async {
    http.Response say(int s, Object? o) =>
        http.Response(jsonEncode(o), s, request: q, headers: {'content-type': 'application/json'});
    final what = q.url.pathSegments.last;
    final p = q.url.queryParameters;
    if (what == 'day_book_stamp') {
      return say(200, stamp(p['p_date']!));
    }
    if (what == 'day_book') {
      final d = p['date'];
      if (d == null) return listDown ? say(400, {'message': 'down', 'code': 'XX000'}) : say(200, rows.values.toList());
      if (d.startsWith('eq.')) {
        if (rowDown) return say(400, {'message': 'down', 'code': 'XX000'});
        final r = rows[d.substring(3)];
        return say(200, r == null ? [] : [r]);
      }
      if (beforeDown) return say(400, {'message': 'down', 'code': 'XX000'});
      expect(p['location_id'], 'eq.$allStoresLocationId');
      final before = rows.keys.where((k) => k.compareTo(d.substring(3)) < 0).toList()..sort();
      return say(200, before.isEmpty ? [] : [rows[before.last]]);
    }
    if (what == 'save_day_book') {
      final m = jsonDecode(q.body) as Map<String, dynamic>;
      saves.add(m);
      final d = m['p_date'] as String;
      if (rows[d]?['is_closed'] == true) { return say(400, {'code': 'P0001', 'hint': 'DAY_CLOSED', 'message': 'closed'}); }
      if (m['p_action'] == 'CLOSE' && m['p_seen'] != stamp(d)) { return say(400, {'code': 'P0001', 'hint': 'DAY_CHANGED', 'message': 'changed'}); }
      put(d, count: (m['p_physical'] as num?) ?? rows[d]?['physical_cash'] as num?, opening: m['p_opening'] as num, closed: m['p_action'] == 'CLOSE');
      return say(200, {'duplicate': false});
    }
    return say(200, []);
  }
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 25; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> open(WidgetTester t, Srv s) async {
  t.view.physicalSize = const Size(1200, 6000);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final client = (await t.runAsync(() async => SupabaseClient('http://standin.localhost', 'standin-key', httpClient: MockClient(s.call), authOptions: const AuthClientOptions(autoRefreshToken: false))))!;
  await t.pumpWidget(ProviderScope(overrides: [
    selectedDayBookDateProvider.overrideWith((ref) => a),
    syncServiceProvider.overrideWithValue(NoBills()),
    tenantContextProvider.overrideWith((ref) async => owner),
    daybookRepositoryProvider.overrideWithValue(DaybookRepository(client)),
  ], child: const MaterialApp(home: DayBookScreen())));
  await settle(t);
}

String field(WidgetTester t) => t.widget<TextField>(find.byType(TextField).last).controller!.text;

void main() {
  Future<void> useLast(WidgetTester t) async {
    await t.tap(find.text("Use yesterday's closing"));
    await settle(t);
  }

  testWidgets("yesterday's closing changed while the form was open: the old one is not saved", (t) async {
    final s = Srv()..put(b, opening: 500);
    await open(t, s);
    expect(find.text('₹500'), findsOneWidget);
    s.put(b, opening: 620);
    await useLast(t);
    expect(s.saves, isEmpty);
    expect(find.textContaining('is now ₹620'), findsOneWidget);
    expect(find.text('₹620'), findsOneWidget);
    await useLast(t);
    expect(s.saves.single['p_opening'], 620);
  });

  testWidgets('it cannot be checked: nothing is saved, and it says so', (t) async {
    final s = Srv()..put(b, opening: 500);
    await open(t, s);
    s.beforeDown = true;
    await useLast(t);
    expect(s.saves, isEmpty);
    expect(find.textContaining('could not be checked, so nothing was saved'), findsOneWidget);
  });

  testWidgets('unchanged: saved at once', (t) async {
    final s = Srv()..put(b, opening: 500);
    await open(t, s);
    await useLast(t);
    expect(s.saves.single['p_opening'], 500);
  });

  testWidgets('Edit opening balance offers the closing of now', (t) async {
    final s = Srv()..put(b, opening: 500)..put(a, opening: 480);
    await open(t, s);
    s.put(b, opening: 620);
    await t.tap(find.text('Edit opening balance'));
    await settle(t);
    expect(find.text('₹620'), findsOneWidget);
  });

  testWidgets('the row is unread: no old count, and the day is read again by itself', (t) async {
    final s = Srv()..put(a, count: 510);
    await open(t, s);
    expect(field(t), '510');
    expect(find.text('saved'), findsOneWidget);
    s.rowDown = true;
    ProviderScope.containerOf(t.element(find.byType(DayBookScreen))).invalidate(dayLedgerProvider(a));
    await settle(t);
    expect(field(t), '');
    expect(find.text('saved'), findsNothing);
    expect(find.text('The saved count could not be read yet.'), findsOneWidget);
    expect(find.textContaining('Reconnect to close this day'), findsOneWidget);
    s.put(a, count: 495);
    s.rowDown = false;
    await t.pump(dayReadAgainAfter);
    await settle(t);
    expect(field(t), '495');
    expect(find.textContaining('Reconnect to close this day'), findsNothing);
  });

  testWidgets('no connection at all: it says the day loads by itself, and it does', (t) async {
    final s = Srv()..put(a, count: 510)..listDown = true;
    await open(t, s);
    expect(find.textContaining('The day loads by itself when the connection is back.'), findsOneWidget);
    s.listDown = false;
    await t.pump(dayReadAgainAfter);
    await settle(t);
    expect(find.textContaining('Could not load this day'), findsNothing);
    expect(field(t), '510');
  });

  testWidgets('what was typed while the row was unread stays', (t) async {
    final s = Srv()..put(a, count: 510)..rowDown = true;
    await open(t, s);
    await t.enterText(find.byType(TextField).last, '470');
    s.rowDown = false;
    await t.pump(dayReadAgainAfter);
    await settle(t);
    expect(field(t), '470');
  });
}
