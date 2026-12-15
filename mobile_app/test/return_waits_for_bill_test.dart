// A return needs its bill on the server (sales_returns_sale_id_fkey). In the
// default at-once mode a sale made offline is queued as 'rpc:process_sale';
// before a return of it the phone sends it through the ordinary queue (FIFO,
// whatever was queued before it goes first), waits a bounded time, and only
// then lets the return go. Offline, or still not sent: the return is not
// sent and the person is told the bill is still being saved.

import 'dart:async';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/database/sync_service.dart';

import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'support/fake_sync_transport.dart';

Future<List<SyncMutation>> _jobs(AppDatabase db) =>
    (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();

/// A server that answers process_sale only when [release] completes.
class _SlowTransport extends FakeSyncTransport {
  _SlowTransport() : super(online: true);
  final release = Completer<void>();

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    if (name == 'process_sale' && online) await release.future;
    return super.rpc(name, params);
  }
}

void main() {
  late AppDatabase db;
  late FakeSyncTransport net;
  late SyncService svc;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: false);
    svc = SyncService(db, transport: net, autoStart: false);
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  test('the sentence', () {
    expect(SyncService.kBillStillSaving,
        'This bill is still being saved. Try again in a moment.');
    expect(kBillStillSavingText, SyncService.kBillStillSaving);
  });

  test('queued at once, back online: the bill is sent first, in queue order',
      () async {
    await svc.sendSale(saleParams('SAL-0'));
    await svc.sendSale(saleParams('SAL-A'));
    final queued = await _jobs(db);
    expect([for (final j in queued) j.targetTable],
        ['rpc:process_sale', 'rpc:process_sale']);
    net.online = true; // no connectivity event: nothing has replayed yet
    expect(net.calls, isEmpty);

    await svc.ensureSaleOnServer('SAL-A');

    expect(net.calls, ['process_sale:SAL-0', 'process_sale:SAL-A'],
        reason: 'FIFO: the older job goes first, then the bill');
    expect(net.recorded.keys, containsAll(['SAL-0', 'SAL-A']));
    expect((await _jobs(db)).every((j) => j.status == JobStatus.success), isTrue);
  });

  test('offline: the return is not let through, and nothing is sent', () async {
    await svc.sendSale(saleParams('SAL-A'));
    await expectLater(
      svc.ensureSaleOnServer('SAL-A'),
      throwsA(isA<BillNotSentException>()
          .having((e) => e.reason, 'reason', SyncService.kBillStillSaving)
          .having((e) => e.refused, 'refused', isFalse)),
    );
    expect(net.calls, isEmpty);
    expect((await _jobs(db)).single.status, JobStatus.pending,
        reason: 'the bill stays queued; nothing is lost');
  });

  test('a slow send: waits at most the bound, then says still saving', () async {
    final slow = _SlowTransport();
    final s2 = SyncService(db, transport: slow, autoStart: false);
    addTearDown(s2.dispose);
    // Queued while offline (the guard sees an owed rpc:process_sale).
    slow.online = false;
    await s2.sendSale(saleParams('SAL-A'));
    slow.online = true;

    final sw = Stopwatch()..start();
    await expectLater(
      s2.ensureSaleOnServer('SAL-A', wait: const Duration(milliseconds: 100)),
      throwsA(isA<BillNotSentException>()
          .having((e) => e.reason, 'reason', SyncService.kBillStillSaving)),
    );
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)));

    // The send carries on in the background and lands; a second try passes.
    slow.release.complete();
    await s2.sync(force: true);
    await s2.ensureSaleOnServer('SAL-A', wait: const Duration(milliseconds: 100));
    expect(slow.recorded.keys, ['SAL-A']);
  });

  test('a refused bill: the server reason, marked refused', () async {
    await svc.sendSale(saleParams('SAL-A'));
    net.online = true;
    net.refuse['SAL-A'] = 'Not enough stock for Salt';
    await expectLater(
      svc.ensureSaleOnServer('SAL-A'),
      throwsA(isA<BillNotSentException>()
          .having((e) => e.refused, 'refused', isTrue)
          .having((e) => e.reason, 'reason', contains('Not enough stock'))),
    );
    // Asked again later: still the refusal, not "still being saved".
    await expectLater(
      svc.ensureSaleOnServer('SAL-A'),
      throwsA(isA<BillNotSentException>().having((e) => e.refused, 'refused', isTrue)),
    );
  });

  test('a bill already on the server (nothing queued): no wait, no call',
      () async {
    net.online = true;
    await svc.sendSale(saleParams('SAL-A')); // sent online at once
    net.calls.clear();
    await svc.ensureSaleOnServer('SAL-A');
    await svc.ensureSaleOnServer('SAL-UNKNOWN');
    expect(net.calls, isEmpty);
  });

  test('FK refusal of a return is recognised, other errors are not', () {
    expect(
        isReturnBillMissing(const PostgrestException(
            message: 'insert or update on table "sales_returns" violates '
                'foreign key constraint "sales_returns_sale_id_fkey"',
            code: '23503')),
        isTrue);
    expect(isReturnBillMissing(TimeoutException('slow')), isFalse);
  });
}
