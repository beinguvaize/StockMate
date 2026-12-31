// Stock adjustments carry one op id (p_op_id) per adjustment the user made,
// so the server's resend guard (migration 20270105_adjust_inventory_resend_
// guard) applies each once. With the id the call replays like a sale; a job
// queued by an older build without an id keeps the old Unconfirmed handling.

import 'dart:convert';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart' hide Invoice, Client, Sale;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/inventory/data/repositories/product_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'support/fake_sync_transport.dart';

Future<List<SyncMutation>> jobs(AppDatabase db) =>
    (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();

Map<String, dynamic> payloadOf(SyncMutation j) =>
    Map<String, dynamic>.from(jsonDecode(j.payload) as Map);

Map<String, dynamic> adjust({String? op = 'ADJ-1', double amount = -2}) => {
      'p_product_id': 'P1',
      'p_location_id': null,
      'p_amount': amount,
      'p_reason': 'Manual adjustment',
      'p_tenant_id': 'T1',
      'p_consume_batches': true,
      'p_unit_cost': null,
      'p_op_id': ?op,
    };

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

  group('which calls are unsafe to resend', () {
    test('adjust without an op id is unsafe, with one it is not', () {
      expect(SyncService.unsafeToResend('adjust_inventory_atomic', adjust(op: null)), isTrue);
      expect(SyncService.unsafeToResend('adjust_inventory_atomic', adjust(op: '')), isTrue);
      expect(SyncService.unsafeToResend('adjust_inventory_atomic', adjust()), isFalse);
      expect(SyncService.unsafeToResend('process_sale', {'p_id': 'S1'}), isFalse);
    });
  });

  group('the op id is made once per adjustment', () {
    late ProductRepository repo;
    setUp(() async {
      repo = ProductRepository(db: db, syncService: svc);
      await db.into(db.products).insert(ProductsCompanion.insert(
          id: 'P1', tenantId: 'T1', name: 'Item', stock: const Value(10)));
    });

    test('adjustStock sends p_op_id and the queued job keeps it', () async {
      await repo.adjustStock('P1', -3);
      final job = (await jobs(db)).single;
      final op = payloadOf(job)['p_op_id'] as String;
      expect(op, startsWith('ADJ-'));
      expect(job.status, JobStatus.pending);

      net.online = true;
      net.commitThenTimeout.add('P1');
      await svc.sync(force: true); // committed, reply lost -> owed again
      await svc.sync(force: true); // replay
      expect(net.adjustSends.map((p) => p['p_op_id']), [op, op],
          reason: 'every replay sends the same id');
      expect(net.adjustments, hasLength(1), reason: 'applied once');
      expect((await jobs(db)).single.status, JobStatus.success);
    });

    test('two adjustments get two ids', () async {
      await repo.adjustStock('P1', -3);
      await repo.adjustStock('P1', 2);
      final ops = [for (final j in await jobs(db)) payloadOf(j)['p_op_id']];
      expect(ops, hasLength(2));
      expect(ops.toSet(), hasLength(2));
    });

    test('newAdjustOpId is unique per call', () {
      final ids = {for (var i = 0; i < 200; i++) newAdjustOpId()};
      expect(ids, hasLength(200));
    });
  });

  group('with an op id the adjustment replays like a sale', () {
    test('timeout after commit online: owed (not Unconfirmed), replay applies nothing new',
        () async {
      net.online = true;
      net.commitThenTimeout.add('P1');
      expect(await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust()), isTrue);
      expect(net.adjustments, hasLength(1));
      var job = (await jobs(db)).single;
      expect(job.status, JobStatus.pending);
      expect(job.lastError, isNull);

      await svc.sync(force: true);
      job = (await jobs(db)).single;
      expect(job.status, JobStatus.success);
      expect(net.adjustSends, hasLength(2));
      expect(net.adjustments, hasLength(1), reason: 'the server ignored the resend');
      expect(await svc.failedCount(), 0);
    });

    test('a timeout on replay goes back in the queue and retries by itself', () async {
      await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust());
      net.goOnline();
      net.commitThenTimeout.add('P1');
      await svc.sync();
      var job = (await jobs(db)).single;
      expect(job.status, JobStatus.pending);
      expect(job.lastError ?? '', isNot(startsWith(SyncService.kUnconfirmed)));

      await svc.sync(force: true);
      expect((await jobs(db)).single.status, JobStatus.success);
      expect(net.adjustments, hasLength(1));
    });

    test('found mid-flight (app killed) it is resent, and applied once', () async {
      await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust());
      net.goOnline();
      net.adjustOps.add('T1:ADJ-1'); // the lost first delivery had landed
      await db.customStatement("UPDATE sync_mutations SET status = 'PROCESSING'");
      await svc.sync(force: true);
      expect(net.adjustSends, hasLength(1));
      expect(net.adjustments, isEmpty);
      expect((await jobs(db)).single.status, JobStatus.success);
    });

    test('a refusal online is thrown with the server reason, nothing queued', () async {
      net.online = true;
      net.refuse['P1'] = 'Insufficient stock';
      await expectLater(svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust()),
          throwsA(isA<PostgrestException>()
              .having((e) => e.message, 'message', 'Insufficient stock')));
      expect(await jobs(db), isEmpty);
    });

    test('a refusal on replay is parked with its reason; Retry resends the same id',
        () async {
      await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust());
      net.goOnline();
      net.refuse['P1'] = 'Insufficient stock';
      await svc.sync();
      var job = (await jobs(db)).single;
      expect(job.status, JobStatus.failed);
      expect(job.lastError, contains('Insufficient stock'));
      expect(job.lastError, isNot(startsWith(SyncService.kUnconfirmed)));

      net.refuse.clear();
      await svc.retryJob(job.id);
      job = (await jobs(db)).single;
      expect(job.status, JobStatus.success);
      expect(net.adjustments.single['p_op_id'], 'ADJ-1');
    });

    test('Retry after a lost reply cannot double it', () async {
      await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust());
      net.goOnline();
      net.commitThenTimeout.add('P1');
      await svc.sync();
      final id = (await jobs(db)).single.id;
      await svc.retryJob(id); // owner presses Retry / Sync now
      await svc.retryFailed();
      await svc.sync(force: true);
      expect(net.adjustments, hasLength(1));
    });
  });

  group('a job an older build queued without an id is still guarded', () {
    test('timeout after commit -> Unconfirmed, never auto-resent', () async {
      net.online = true;
      net.commitThenTimeout.add('P1');
      await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust(op: null));
      final job = (await jobs(db)).single;
      expect(job.status, JobStatus.failed);
      expect(job.lastError, startsWith(SyncService.kUnconfirmed));
      await svc.retryFailed();
      await svc.sync(force: true);
      expect(net.adjustments, hasLength(1));
    });

    test('found mid-flight without an id -> Unconfirmed, not sent', () async {
      await svc.rpcOnlineOrQueue('adjust_inventory_atomic', adjust(op: null));
      await db.customStatement("UPDATE sync_mutations SET status = 'PROCESSING'");
      net.goOnline();
      await svc.sync(force: true);
      expect(net.adjustSends, isEmpty);
      expect((await jobs(db)).single.lastError, startsWith(SyncService.kUnconfirmed));
    });
  });
}
