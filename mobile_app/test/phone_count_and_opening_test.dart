// The delete-client sheet counts a client's bills on the server, and the Day
// Book finds the closing before a date older than the 60 rows it lists.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// day_book rows, one a day from 1 January 2026; the last is 100 days on.
final book = [
  for (var i = 0; i < 100; i++)
    {
      'id': 'd$i',
      'tenant_id': 'T1',
      'date': DateTime.utc(2026, 1, 1 + i).toIso8601String().substring(0, 10),
      'opening_balance': i,
      'closing_balance': i + 1,
      'is_closed': true,
    }
];

/// 2,500 bills of one client, a server answering 1,000 rows at most.
/// Refuses the question "what is this day's row"; and the writes made.
bool dayRowDown = false;
String? deletedDay;
int writes = 0;

Future<http.Response> serve(http.Request r) async {
  http.Response json(Object? body, [Map<String, String> more = const {}]) => http.Response(
      jsonEncode(body), 200,
      request: r, headers: {'content-type': 'application/json', ...more});
  final table = r.url.pathSegments.last;
  final q = r.url.queryParameters;
  final limit = int.tryParse(q['limit'] ?? '') ?? 1000;
  if (table == 'sales') {
    if (r.method == 'HEAD') return json(null, {'content-range': '0-999/2500'});
    final rows = q['date'] != null ? const [] : List.filled(limit < 1000 ? limit : 1000, {'date': '2026-12-20'});
    return json(rows);
  }
  if (table == 'day_book') {
    // A deleted day is answered only to a read that does not leave it out.
    if (deletedDay != null && r.method == 'GET' && q['deleted_at'] != 'is.null') {
      return json([
        {...book[10], 'date': deletedDay, 'deleted_at': '2026-05-02T00:00:00Z'}
      ]);
    }
    if (r.method != 'GET') {
      writes++;
      return json(const []);
    }
    if (dayRowDown && (q['date'] ?? '').startsWith('eq.')) {
      return http.Response('{"message":"down"}', 500, request: r);
    }
    var rows = [...book]..sort((a, b) => '${b['date']}'.compareTo('${a['date']}'));
    final f = q['date'];
    if (f != null) {
      final v = f.substring(f.indexOf('.') + 1);
      rows = [
        for (final row in rows)
          if (f.startsWith('eq.') ? row['date'] == v : '${row['date']}'.compareTo(v) < 0) row
      ];
    }
    return json(rows.take(limit).toList());
  }
  return json(const []);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient(serve),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  test('a client with 2,500 bills is counted as 2,500', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final kept = await c.read(moneyActionsProvider).clientBillsKept('T1', 'C1');
    expect(kept.count, 2500);
    expect(kept.last, '2026-12-20');
  });

  setUp(() {
    dayRowDown = false;
    deletedDay = null;
    writes = 0;
  });

  Future<dynamic> ledger(String date) async {
    final repo = DaybookRepository(Supabase.instance.client);
    final list = await repo.fetchDayBookList('T1');
    expect(list, hasLength(60));
    return repo.buildLedger(tenantId: 'T1', date: date, dayBookList: list);
  }

  test('a day older than the list has its opening, its lock and the closing before it', () async {
    final l = await ledger('2026-01-11');
    expect(l.openingBal, 10);
    expect(l.isLocked, isTrue);
    expect(l.prevClosing, 10);
  });

  test('the oldest day in the list has the closing before it', () async {
    final l = await ledger(book[40]['date'] as String);
    expect(l.prevClosing, 40);
  });

  test('a day whose row cannot be read is not offered for opening or closing', () async {
    dayRowDown = true;
    final l = await ledger('2026-01-11');
    expect(l.dayUnknown, isTrue);
  });

  test('a day with no row is known to have none', () async {
    final l = await ledger('2026-05-01');
    expect(l.dayUnknown, isFalse);
    expect(l.hasOpening, isFalse);
  });

  test('a closed day that was deleted is not "already closed"', () async {
    deletedDay = '2026-05-01';
    final l = await ledger('2026-05-01');
    expect(l.isLocked, isFalse);
    expect(l.hasOpening, isFalse);
  });

  test('a closed day is never written again', () async {
    final c = ProviderContainer(overrides: [
      tenantContextProvider.overrideWith((ref) async => const TenantContext(
            userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
            tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
          )),
      daybookRepositoryProvider.overrideWithValue(DaybookRepository(Supabase.instance.client)),
    ]);
    addTearDown(c.dispose);
    await expectLater(
        c.read(daybookMutationsProvider.notifier).saveOpening(date: '2026-01-11', amount: 5),
        throwsA(isA<DayAlreadyClosed>()));
    expect(writes, 0);
  });

}
