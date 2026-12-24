import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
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
/// and a closed day refuses a new one. [loseAnswers] answers are lost after
/// the write.
class Server {
  final seen = <String>{};
  final requests = <Map<String, dynamic>>[];
  bool closed = false;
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
    prevClosing: null, sales: const [], expenses: const [], collections: const [],
    purchases: const [], saleLedger: const [], refunds: const [],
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
    expect(dayBookFailureWords(failure!), 'This day is already closed. Nothing was changed.');
    await c.read(dayBookListProvider.future);
    expect([s.posted, s.listReads], [0, 2]);
  });

  test('a refusal never shows the raw error', () {
    final words = dayBookFailureWords(const PostgrestException(
        message: 'deadlock detected', code: '40P01'));
    expect(words, contains('SRV-02'));
    expect(words, isNot(contains('deadlock')));
  });
}
