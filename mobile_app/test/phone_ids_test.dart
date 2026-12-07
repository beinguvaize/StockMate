// Ids the phone makes for server rows (core/utils/ids.dart).
//
// Two ways an id can lose money:
//   * two different actions draw the SAME id: the server's replay guard reads
//     the second as "already landed" and drops it (CP-<ms> did this);
//   * one action draws a NEW id on a retry: the server cannot see the repeat
//     and records it twice.
// These tests pin both directions, and that ids made before this change keep
// working unchanged.

import 'dart:async';
import 'dart:math';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart'
    show newPurchaseId;
import 'package:mobile_app/features/sales/presentation/add_sale_screen.dart'
    show newSaleId;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'support/fake_sync_transport.dart';

Future<List<SyncMutation>> jobs(AppDatabase db) =>
    (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();

Map<String, dynamic> pay(String id, {String tenant = 'T1', double amount = 500}) => {
      'p_id': id,
      'p_tenant_id': tenant,
      'p_client_id': 'CLI-1',
      'p_amount': amount,
      'p_date': '2026-11-29',
      'p_method': 'CASH',
    };

// The schemes this change replaces, evaluated at a stubbed (fixed) clock.
String oldCp(int ms) => 'CP-$ms';
String oldRef(String prefix, int ms, Random r) {
  final t = ms.toRadixString(36).toUpperCase();
  final tail = t.substring(t.length >= 4 ? t.length - 4 : 0);
  final rand = (r.nextInt(1295) + 1000).toRadixString(36).toUpperCase().substring(0, 2);
  return '$prefix-${tail + rand}';
}

void main() {
  group('newId', () {
    test('is the prefix and 16 upper-case hex digits', () {
      for (final p in ['CP', 'CRN', 'PRN', 'EXP', 'PROD', 'CLI', 'SUP', 'VEH', 'VAN']) {
        expect(newId(p), matches(RegExp('^$p-[0-9A-F]{16}\$')));
      }
      expect(newSaleId(), matches(RegExp(r'^SAL-[0-9A-F]{16}$')));
      expect(newPurchaseId(), matches(RegExp(r'^PUR-[0-9A-F]{16}$')));
    });

    test('1,000,000 ids at one frozen instant: zero collisions', () {
      // newId reads no clock, so a stubbed clock cannot make two ids equal.
      // The old schemes, at the same stubbed instant, collapse.
      const frozenMs = 1732867200000;
      final r = Random(7);
      expect({for (var i = 0; i < 1000; i++) oldCp(frozenMs)}, hasLength(1),
          reason: 'CP-<ms>: every payment in that millisecond shares one id');
      expect({for (var i = 0; i < 100000; i++) oldRef('CRN', frozenMs, r)}.length,
          lessThanOrEqualTo(1296),
          reason: 'old CRN-: 1,296 values for the whole window');

      final ids = <String>{};
      for (var i = 0; i < 1000000; i++) {
        ids.add(newId('CP'));
      }
      expect(ids, hasLength(1000000));
    });

    test('uses all 64 bits (no fixed UUID version digit)', () {
      final digitsAt12 = {for (var i = 0; i < 2000; i++) newId('CP')[3 + 12]};
      expect(digitsAt12.length, greaterThan(8));
    });
  });

  group('ActionId: one id per user action', () {
    test('the same action keeps its id across retries', () {
      final a = ActionId('CP');
      final first = a.forAction('CLI-1|500.0|CASH|2026-11-29');
      expect(a.sentBefore, isFalse);
      a.markSent();
      // Failure, person presses again for the same payment.
      expect(a.forAction('CLI-1|500.0|CASH|2026-11-29'), first);
      expect(a.sentBefore, isTrue);
      // A screen rebuild reads it again: still the same.
      expect(a.current, first);
    });

    test('a changed action is a new id; a settled one too', () {
      final a = ActionId('CP');
      final first = a.forAction('CLI-1|500.0');
      a.markSent();
      final changed = a.forAction('CLI-1|600.0');
      expect(changed, isNot(first));
      expect(a.sentBefore, isFalse);
      a.done();
      expect(a.current, isNull);
      expect(a.forAction('CLI-1|600.0'), isNot(changed));
    });
  });

  group('settle_client_payment answer', () {
    test('plain answer is recorded', () {
      expect(readSettleAnswer({'allocated': 5}, resend: false), SettleAnswer.recorded);
      expect(readSettleAnswer(null, resend: false), SettleAnswer.recorded);
    });

    test('duplicate on a resend of our own id is "already recorded"', () {
      expect(readSettleAnswer({'duplicate': true}, resend: true),
          SettleAnswer.alreadyRecorded);
    });

    test('duplicate on a FIRST send is NOT recorded, never success', () {
      expect(readSettleAnswer({'duplicate': true}, resend: false),
          SettleAnswer.notRecorded);
    });
  });

  group('retry and replay with the real outbox', () {
    late AppDatabase db;
    late FakeSyncTransport net;
    late SyncService svc;

    setUp(() {
      db = AppDatabase.connect(NativeDatabase.memory());
      net = FakeSyncTransport(online: true);
      svc = SyncService(db, transport: net, autoStart: false);
    });
    tearDown(() async {
      svc.dispose();
      await db.close();
    });

    test('reply lost after commit: the replay reuses the id, paid once', () async {
      final a = ActionId('CP');
      final id = a.forAction('CLI-1|500|CASH');
      a.markSent();
      net.commitThenTimeout.add(id);
      final queued = await svc.rpcOnlineOrQueue('settle_client_payment', pay(id));
      expect(queued, isTrue, reason: 'ambiguous failure goes to the outbox');
      expect((await jobs(db)).single.payload, contains('"p_id":"$id"'));

      await svc.sync(force: true);
      expect(net.calls, ['settle_client_payment:$id', 'settle_client_payment:$id']);
      expect(net.settlements, hasLength(1), reason: 'same id: one payment');
      expect((await jobs(db)).single.status, JobStatus.success);
    });

    test('offline: the queued payment carries its id and replays it unchanged', () async {
      net.online = false;
      final id = newId('CP');
      await svc.rpcOnlineOrQueue('settle_client_payment', pay(id));
      net.goOnline();
      await svc.sync(force: true);
      await svc.sync(force: true);
      expect(net.calls, ['settle_client_payment:$id']);
      expect(net.settlements, hasLength(1));
    });

    test('pressing again after a timeout resends the id: "already recorded"', () async {
      final a = ActionId('CP');
      final key = 'CLI-1|500|CASH';
      var id = a.forAction(key);
      var resend = a.sentBefore;
      a.markSent();
      net.commitThenTimeout.add(id);
      await expectLater(net.rpc('settle_client_payment', pay(id)),
          throwsA(isA<TimeoutException>()));
      expect(resend, isFalse);

      id = a.forAction(key);
      resend = a.sentBefore;
      final answer = await net.rpc('settle_client_payment', pay(id));
      expect(readSettleAnswer(answer, resend: resend), SettleAnswer.alreadyRecorded);
      expect(net.settlements, hasLength(1), reason: 'not paid twice');
    });

    test('an id another shop already used is NOT shown as success', () async {
      // Two shops on the old scheme in the same millisecond.
      const clash = 'CP-1732867200000';
      await net.rpc('settle_client_payment', pay(clash, tenant: 'T2'));
      String? said;
      final queued = await svc.rpcOnlineOrQueue(
          'settle_client_payment', pay(clash, tenant: 'T1'),
          onResult: (r) => said = readSettleAnswer(r, resend: false).name);
      expect(queued, isFalse);
      expect(said, SettleAnswer.notRecorded.name);
      expect(net.settlements, hasLength(1), reason: 'T1 money was not recorded');
    });

    test('old-format ids already queued replay unchanged', () async {
      net.online = false;
      for (final old in ['CP-1732867200000', 'EXP-1732867200000-123']) {
        await svc.rpcOnlineOrQueue('settle_client_payment', pay(old));
      }
      await svc.upsertOnlineOrQueue('expenses', {'id': 'EXP-1732867200000-123', 'amount': 40});
      expect(await svc.findPendingRpc('settle_client_payment', 'CP-1732867200000'), isNotNull);
      net.goOnline();
      await svc.sync(force: true);
      expect(net.calls, [
        'settle_client_payment:CP-1732867200000',
        'settle_client_payment:EXP-1732867200000-123',
      ]);
      expect(net.updates, ['upsert:expenses:EXP-1732867200000-123']);
      expect((await jobs(db)).every((j) => j.status == JobStatus.success), isTrue);
    });

    test('Save again on a purchase line that landed is "already saved"', () async {
      final line = ActionId('PUR');
      final id = line.forAction('{"p_product_id":"P1","p_quantity":2}');
      line.markSent();
      net.purchases.add(id);
      net.purchaseTenant[id] = 'T1';
      // Same line resent online: its own key collides, owned by this shop.
      final queued = await svc.rpcOnlineOrQueue(
          'process_purchase', {'p_id': id, 'p_tenant_id': 'T1', 'p_total_amount': 5});
      expect(queued, isFalse);
      expect(await jobs(db), isEmpty);
    });

    test('a purchase id owned by another shop is still refused online', () async {
      net.purchases.add('PUR-X');
      net.purchaseTenant['PUR-X'] = 'T-OTHER';
      await expectLater(
          svc.rpcOnlineOrQueue(
              'process_purchase', {'p_id': 'PUR-X', 'p_tenant_id': 'T1', 'p_total_amount': 5}),
          throwsA(isA<PostgrestException>()));
    });
  });
}
