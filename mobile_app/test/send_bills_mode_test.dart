// send_bills_mode: at once is 1.7.41 unchanged; the batch modes keep sales on
// this phone (durably, with their ids) and send them in order on the timer,
// Send now, resume, sign-out/Close Day; a crash mid-send never makes a second
// bill; a refused bill is kept with its reason; anything that needs a bill on
// the server sends it first; every other write still goes at once.

import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_modes.dart';

import 'support/fake_sync_transport.dart';

Future<List<SyncMutation>> jobs(AppDatabase db) =>
    (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();

Map<String, dynamic> creditSale(String id, String client) =>
    {...saleParams(id, method: 'CREDIT'), 'p_shop_id': client};

Map<String, dynamic> settle(String id, String client, double amt) => settleClientPaymentParams(
    id: id, tenantId: 'T1', clientId: client, amount: amt, date: '2026-11-16', method: 'CASH');

class _Fixed implements Random {
  _Fixed(this.v);
  final double v;
  @override
  double nextDouble() => v;
  @override
  int nextInt(int max) => 0;
  @override
  bool nextBool() => false;
}

class _Mid implements Random {
  @override
  double nextDouble() => 0.5;
  @override
  int nextInt(int max) => 0;
  @override
  bool nextBool() => false;
}

void main() {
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

  group('at once (the default)', () {
    test('a sale is sent the moment it is made, as in 1.7.41', () async {
      expect(svc.sendBillsMode, SendBillsMode.atOnce);
      final queued = await svc.sendSale(saleParams('SAL-A'));
      expect(queued, isFalse, reason: 'sent online, not kept');
      expect(net.calls, ['process_sale:SAL-A']);
      expect(await jobs(db), isEmpty, reason: 'nothing in the outbox');
      expect(await svc.waitingBillCount(), 0);
    });

    test('home figures unchanged: nothing waiting is overlaid on the lists', () async {
      await svc.sendSale(saleParams('SAL-A'));
      final base = [
        {'id': 'SAL-A', 'totalAmount': 100.0},
      ];
      final ops = await unsyncedOps(db, 'T1');
      expect(overlayUnsyncedSales(base, ops), base);
    });

    test('offline at once: queued exactly like 1.7.41, sent when back', () async {
      net.online = false;
      expect(await svc.sendSale(saleParams('SAL-A')), isTrue);
      final j = (await jobs(db)).single;
      expect(j.targetTable, 'rpc:process_sale');
      expect(await svc.waitingBillCount(), 0, reason: 'offline is not "waiting"');
      net.online = true;
      await svc.sync(force: true);
      expect(net.recorded.keys, ['SAL-A']);
    });
  });

  group('batch modes', () {
    setUp(() => svc.sendBillsMode = SendBillsMode.tenMinutes);

    test('a sale is kept on this phone with its id, shown as waiting, not sent', () async {
      expect(await svc.sendSale(saleParams('SAL-1')), isTrue);
      expect(net.calls, isEmpty);
      final j = (await jobs(db)).single;
      expect(j.status, JobStatus.pending);
      expect(j.targetTable, SyncService.kWaitingSaleTable);
      expect(j.payload, contains('"p_id":"SAL-1"'));
      expect(await svc.waitingBillCount(), 1);
      // The worker leaves it alone, however often it runs.
      await svc.sync(force: true);
      await svc.sync();
      expect(net.calls, isEmpty);
      // In lists and totals on this phone, marked as not on the server.
      final rows = overlayUnsyncedSales([], await unsyncedOps(db, 'T1'));
      expect(rows.single['id'], 'SAL-1');
      expect(rows.single['_sync'], 'pending');
    });

    test('other writes still go at once, past waiting bills', () async {
      await svc.sendSale(saleParams('SAL-1'));
      await svc.rpcOnlineOrQueue('process_purchase', {'p_id': 'PUR-1', 'p_tenant_id': 'T1'});
      await svc.upsertOnlineOrQueue('expenses', {'id': 'EXP-1', 'amount': 5});
      await svc.rpcOnlineOrQueue('process_sales_return', {'p_id': 'RET-1'});
      await svc.rpcOnlineOrQueue(kSettleClientPayment, settle('CP-1', 'C-OTHER', 10));
      expect(net.calls, ['process_purchase:PUR-1', 'process_sales_return:RET-1', 'settle_client_payment:CP-1']);
      expect(net.updates, ['upsert:expenses:EXP-1']);
      expect(await svc.waitingBillCount(), 1);
    });

    test('Send now sends every waiting bill, in the order made, each once', () async {
      for (final id in ['SAL-1', 'SAL-2', 'SAL-3']) {
        await svc.sendSale(saleParams(id));
      }
      final r = await svc.flushWaitingBills();
      expect(r.sent, 3);
      expect(r.allSent, isTrue);
      expect(net.calls, ['process_sale:SAL-1', 'process_sale:SAL-2', 'process_sale:SAL-3']);
      expect(await svc.waitingBillCount(), 0);
      await svc.flushWaitingBills();
      expect(net.calls, hasLength(3), reason: 'nothing sent twice');
    });

    test('the follow-up of a waiting bill waits with it and goes after it', () async {
      await svc.sendSale(saleParams('SAL-1'));
      await svc.updateOnlineOrQueue('sales', 'SAL-1', {'amount_received': 100});
      expect(net.calls, isEmpty);
      await svc.flushWaitingBills();
      expect(net.calls, ['process_sale:SAL-1', 'update:SAL-1']);
      expect(net.saleFields['SAL-1'], {'amount_received': 100});
    });

    test('a UPI bill not paid is withdrawn before it is ever sent', () async {
      await svc.sendSale(saleParams('SAL-U', method: 'UPI'));
      final job = await svc.findPendingRpc('process_sale', 'SAL-U');
      expect(await svc.withdrawPendingJob(job!.id, 'UPI payment not received'), isTrue);
      await svc.flushWaitingBills();
      expect(net.calls, isEmpty);
    });

    test('a refused bill is kept with the reason, never retried on its own', () async {
      await svc.sendSale(saleParams('SAL-1'));
      await svc.sendSale(saleParams('SAL-2'));
      net.refuse['SAL-1'] = 'NEGATIVE_STOCK_BLOCKED: Salt has 0 in stock';
      final r = await svc.flushWaitingBills();
      expect(r.refused, 1);
      expect(r.sent, 1);
      final refused = await svc.refusedBills();
      expect(refused.single.lastError, contains('NEGATIVE_STOCK_BLOCKED'));
      expect(refused.single.status, JobStatus.failed);
      // The Sync diagnostics list (unsyncedOps) shows it as refused.
      final ops = await unsyncedOps(db, 'T1');
      expect(ops.where((o) => o.state == UnsyncedState.refused).single.opId, 'SAL-1');
      net.refuse.clear();
      await svc.sync(force: true);
      await svc.flushWaitingBills();
      expect(net.calls.where((c) => c == 'process_sale:SAL-1'), hasLength(1));
      expect((await jobs(db)).where((j) => j.status == JobStatus.failed), hasLength(1),
          reason: 'kept, not deleted');
    });

    test('no internet at send: still waiting, in order, for the next send', () async {
      await svc.sendSale(saleParams('SAL-1'));
      await svc.sendSale(saleParams('SAL-2'));
      net.online = false;
      final r = await svc.flushWaitingBills();
      expect(r.notSent, 2);
      expect(r.allSent, isFalse);
      expect(await svc.waitingBillCount(), 2);
      net.online = true;
      await svc.flushWaitingBills();
      expect(net.calls, ['process_sale:SAL-1', 'process_sale:SAL-2']);
    });
  });

  group('durability and crashes', () {
    test('a waiting bill survives an app kill and a phone restart (SQLite file)', () async {
      final dir = await Directory.systemTemp.createTemp('bills');
      final file = File('${dir.path}/ledgr_local.sqlite');
      var disk = AppDatabase.connect(NativeDatabase(file));
      var s1 = SyncService(disk, transport: net, autoStart: false)
        ..sendBillsMode = SendBillsMode.hour;
      await s1.sendSale(saleParams('SAL-1'));
      s1.dispose();
      await disk.close();

      disk = AppDatabase.connect(NativeDatabase(file));
      final s2 = SyncService(disk, transport: net, autoStart: false);
      expect(await s2.waitingBillCount(), 1);
      await s2.sync(force: true);
      expect(net.calls, isEmpty, reason: 'still waiting after the restart');
      await s2.flushWaitingBills();
      expect(net.recorded.keys, ['SAL-1']);
      s2.dispose();
      await disk.close();
      await dir.delete(recursive: true);
    });

    test('crash between "sent" and "marked sent", then restart: one bill', () async {
      final dir = await Directory.systemTemp.createTemp('bills');
      final file = File('${dir.path}/ledgr_local.sqlite');
      var disk = AppDatabase.connect(NativeDatabase(file));
      final s1 = SyncService(disk, transport: net, autoStart: false)
        ..sendBillsMode = SendBillsMode.tenMinutes;
      await s1.sendSale(saleParams('SAL-1'));
      await s1.sendSale(saleParams('SAL-2'));
      // The server commits SAL-1, then the phone dies before it records that.
      net.commitThenTimeout.add('SAL-1');
      await s1.flushWaitingBills();
      expect(net.recorded.keys, ['SAL-1']);
      // Simulate the kill mid-flight: the job is left PROCESSING on disk.
      await (disk.update(disk.syncMutations)..where((t) => t.id.equals(1)))
          .write(const SyncMutationsCompanion(status: Value(JobStatus.processing)));
      s1.dispose();
      await disk.close();

      disk = AppDatabase.connect(NativeDatabase(file));
      final s2 = SyncService(disk, transport: net, autoStart: false)
        ..sendBillsMode = SendBillsMode.tenMinutes;
      await s2.sync(force: true);
      await s2.flushWaitingBills();
      expect(net.calls.where((c) => c == 'process_sale:SAL-1').length, greaterThanOrEqualTo(2),
          reason: 'resent with the same id');
      expect(net.recorded.keys.toList(), ['SAL-1', 'SAL-2'], reason: 'no duplicate bill');
      expect((await jobs(disk)).map((j) => j.status), everyElement(JobStatus.success));
      s2.dispose();
      await disk.close();
      await dir.delete(recursive: true);
    });

    test('crash right after the release (before any send): sent once later', () async {
      svc.sendBillsMode = SendBillsMode.hour;
      await svc.sendSale(saleParams('SAL-1'));
      // The release committed, then the app died before the send.
      await (db.update(db.syncMutations)..where((t) => t.id.equals(1)))
          .write(const SyncMutationsCompanion(targetTable: Value(SyncService.kSaleTable)));
      final s2 = SyncService(db, transport: net, autoStart: false);
      await s2.sync(force: true);
      expect(net.recorded.keys, ['SAL-1']);
      expect(net.calls, ['process_sale:SAL-1']);
      s2.dispose();
    });
  });

  group('send first: actions that need the bill on the server', () {
    setUp(() => svc.sendBillsMode = SendBillsMode.endOfDay);

    test('print / share / return / edit / void: that bill and the ones before it, not later', () async {
      await svc.sendSale(saleParams('SAL-1'));
      await svc.sendSale(saleParams('SAL-2'));
      await svc.sendSale(saleParams('SAL-3'));
      await svc.ensureBillSent('SAL-2');
      expect(net.calls, ['process_sale:SAL-1', 'process_sale:SAL-2']);
      expect(await svc.waitingBillCount(), 1);
      // A bill already on the server (or never held): nothing to do.
      await svc.ensureBillSent('SAL-2');
      await svc.ensureBillSent('SAL-OLD');
      expect(net.calls, hasLength(2));
    });

    test('a collection for a client sends that client\'s waiting bills first', () async {
      await svc.sendSale(creditSale('SAL-1', 'C1'));
      await svc.sendSale(creditSale('SAL-2', 'C2'));
      await svc.sendSale(creditSale('SAL-3', 'C1'));
      await svc.rpcOnlineOrQueue(kSettleClientPayment, settle('CP-1', 'C1', 50));
      expect(net.calls, [
        'process_sale:SAL-1',
        'process_sale:SAL-2', // queued before SAL-3: order is kept
        'process_sale:SAL-3',
        'settle_client_payment:CP-1',
      ]);
    });

    test('send fails (offline): the action is refused with a plain reason', () async {
      await svc.sendSale(saleParams('SAL-1'));
      net.online = false;
      await expectLater(
          svc.ensureBillSent('SAL-1'),
          throwsA(isA<BillNotSentException>()
              .having((e) => e.reason, 'reason', SyncService.kNotSentReason)));
      await expectLater(svc.rpcOnlineOrQueue(kSettleClientPayment, settle('CP-1', null.toString(), 5)),
          completes, reason: 'a client with no waiting bill is not held up');
    });

    test('send refused by the server: the action is refused with the server\'s reason', () async {
      await svc.sendSale(creditSale('SAL-1', 'C1'));
      net.refuse['SAL-1'] = 'Credit limit exceeded for this client';
      await expectLater(
          svc.rpcOnlineOrQueue(kSettleClientPayment, settle('CP-1', 'C1', 5)),
          throwsA(isA<BillNotSentException>()
              .having((e) => e.refused, 'refused', isTrue)
              .having((e) => e.reason, 'reason', contains('Credit limit'))));
      expect(net.calls, ['process_sale:SAL-1'], reason: 'the payment was not sent');
    });

    test('Close Day / sign-out: all sent, or a reason', () async {
      await svc.sendSale(saleParams('SAL-1'));
      await svc.sendSale(saleParams('SAL-2'));
      net.online = false;
      await expectLater(svc.ensureAllBillsSent(), throwsA(isA<BillNotSentException>()));
      net.online = true;
      await svc.ensureAllBillsSent();
      expect(net.recorded.keys, ['SAL-1', 'SAL-2']);
    });
  });

  group('BillSender (timer; 10 min scaled to 200 ms, 1 h to 1.2 s)', () {
    const tenMin = Duration(milliseconds: 200);
    Duration? scaled(SendBillsMode m) => switch (m) {
          SendBillsMode.tenMinutes => tenMin,
          SendBillsMode.hour => tenMin * 6,
          _ => null,
        };

    Future<BillSender> make(SendBillsMode mode, {DateTime Function()? now}) async {
      final s = BillSender(svc,
          random: _Mid(), intervalFor: scaled, now: now, atOnceShop: () async => 'T1');
      s.setMode(mode);
      await s.start();
      addTearDown(s.dispose);
      return s;
    }

    Future<void> wait(Duration d) => Future<void>.delayed(d);

    test('ten_minutes: sends on the timer, in order, then schedules the next', () async {
      final s = await make(SendBillsMode.tenMinutes);
      final first = s.nextSendAt!;
      expect(first.difference(DateTime.now()).inMilliseconds, inInclusiveRange(150, 210));
      await svc.sendSale(saleParams('SAL-1'));
      await svc.sendSale(saleParams('SAL-2'));
      await wait(const Duration(milliseconds: 50));
      expect(s.pendingBillCount, 2);
      expect(net.calls, isEmpty);
      await wait(const Duration(milliseconds: 250));
      expect(net.calls, ['process_sale:SAL-1', 'process_sale:SAL-2']);
      expect(s.pendingBillCount, 0);
      expect(s.lastSentAt, isNotNull);
      expect(s.nextSendAt!.isAfter(first), isTrue);
    });

    test('jitter: the real 10 min / hour timers land within ±10 %', () async {
      for (final (mode, base) in [
        (SendBillsMode.tenMinutes, 600000),
        (SendBillsMode.hour, 3600000),
      ]) {
        for (final v in [0.0, 0.5, 0.999999]) {
          final t = DateTime(2026, 11, 29, 9);
          final s = BillSender(svc, random: _Fixed(v), now: () => t);
          s.setMode(mode);
          await s.start();
          final ms = s.nextSendAt!.difference(t).inMilliseconds;
          expect(ms, inInclusiveRange((base * 0.9).round(), (base * 1.1).round()));
          if (v == 0.5) expect(ms, base);
          s.dispose();
        }
      }
    });

    test('hour: nothing at ten minutes, all at the hour', () async {
      await make(SendBillsMode.hour);
      await svc.sendSale(saleParams('SAL-1'));
      await wait(const Duration(milliseconds: 400));
      expect(net.calls, isEmpty);
      await wait(const Duration(milliseconds: 1000));
      expect(net.calls, ['process_sale:SAL-1']);
    });

    test('never in the background; coming back after the time ran out sends at once', () async {
      final s = await make(SendBillsMode.tenMinutes);
      await svc.sendSale(saleParams('SAL-1'));
      s.background();
      await wait(const Duration(milliseconds: 400));
      expect(net.calls, isEmpty);
      s.foreground();
      await wait(const Duration(milliseconds: 30));
      expect(net.calls, ['process_sale:SAL-1']);
    });

    test('back before the time is up: waits for the rest of it', () async {
      final s = await make(SendBillsMode.tenMinutes);
      await svc.sendSale(saleParams('SAL-1'));
      s.background();
      await wait(const Duration(milliseconds: 60));
      s.foreground();
      await wait(const Duration(milliseconds: 30));
      expect(net.calls, isEmpty);
      await wait(const Duration(milliseconds: 200));
      expect(net.calls, ['process_sale:SAL-1']);
    });

    test('end_of_day: no timer at all; Send now sends', () async {
      final s = await make(SendBillsMode.endOfDay);
      expect(s.nextSendAt, isNull);
      await svc.sendSale(saleParams('SAL-1'));
      await wait(const Duration(milliseconds: 500));
      expect(net.calls, isEmpty);
      final r = await s.flushNow();
      expect(r.sent, 1);
      expect(net.calls, ['process_sale:SAL-1']);
    });

    test('sign-out / Close Day prompt: sendAllOrThrow sends everything or says why', () async {
      final s = await make(SendBillsMode.endOfDay);
      await svc.sendSale(saleParams('SAL-1'));
      net.online = false;
      await expectLater(s.sendAllOrThrow(), throwsA(isA<BillNotSentException>()));
      expect(s.pendingBillCount, 1, reason: 'still waiting: stay signed in');
      net.online = true;
      await s.sendAllOrThrow();
      expect(net.recorded.keys, ['SAL-1']);
      expect(s.pendingBillCount, 0);
    });

    test('switching to at once sends what was waiting', () async {
      final s = await make(SendBillsMode.hour);
      await svc.sendSale(saleParams('SAL-1'));
      s.setMode(SendBillsMode.atOnce);
      await wait(const Duration(milliseconds: 30));
      expect(net.calls, ['process_sale:SAL-1']);
      expect(svc.sendBillsMode, SendBillsMode.atOnce);
      await svc.sendSale(saleParams('SAL-2'));
      expect(net.calls.last, 'process_sale:SAL-2', reason: 'at once again');
    });

    test('a cold start with a bill older than the interval sends it at once', () async {
      svc.sendBillsMode = SendBillsMode.tenMinutes;
      await svc.sendSale(saleParams('SAL-OLD'));
      await make(SendBillsMode.tenMinutes,
          now: () => DateTime.now().add(const Duration(hours: 1)));
      expect(net.calls, ['process_sale:SAL-OLD']);
    });
  });
}
