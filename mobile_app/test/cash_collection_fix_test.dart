// Collect from a client: one settle_client_payment call with production's
// exact parameters, and no payment row written by the phone.
//
// The fake transport refuses any parameter production's function does not
// have (PGRST202), so an extra key fails these tests the way it failed every
// Collect on production.

import 'dart:convert';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/cash_collection/data/collect_client_payment.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart'
    show creditReceiptRow;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'support/fake_sync_transport.dart';

Future<List<SyncMutation>> jobs(AppDatabase db) =>
    (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();

const prodParams = {
  'p_id', 'p_tenant_id', 'p_client_id', 'p_amount',
  'p_date', 'p_method', 'p_notes', 'p_recorded_by',
};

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

  Future<CollectOutcome> collect(ActionId payId, double amount) =>
      collectClientPayment(svc, payId,
          tenantId: 'T1',
          clientId: 'CLI-1',
          amount: amount,
          date: '2026-11-29',
          method: 'CASH',
          recordedBy: 'U1');

  test('the call carries exactly production\'s eight parameters', () {
    // The known list also has p_bills (server 20270132), sent only with
    // ticked bills; an untargeted collection is the eight every server has.
    expect(kProductionRpcParams[kSettleClientPayment], {...prodParams, 'p_bills'});
    final p = settleClientPaymentParams(
        id: 'CP-1', tenantId: 'T1', clientId: 'C', amount: 1, date: 'd', method: 'CASH');
    expect(p.keys.toSet(), prodParams, reason: 'nothing left to a default');
  });

  test('the old Collect shape is refused by production', () async {
    await expectLater(
        svc.rpcOnlineOrQueue(kSettleClientPayment, {
          ...settleClientPaymentParams(
              id: 'CP-1', tenantId: 'T1', clientId: 'C', amount: 1, date: 'd', method: 'CASH'),
          'p_invoice_ids': <String>[],
        }),
        throwsA(isA<PostgrestException>().having((e) => e.code, 'code', 'PGRST202')));
  });

  test('worked example: credit bill 1,000, collect 400', () async {
    final out = await collect(ActionId('CP'), 400);
    expect(out.queued, isFalse);
    expect(out.answer, SettleAnswer.recorded);
    expect(net.settlements.single.keys.toSet(), prodParams);
    // The server wrote the receipt row for 400 (no cash bill to put it on).
    expect(net.serverPaymentRows, {out.id: 400});
    // The phone wrote nothing else: no client_payments upsert over it.
    expect(net.updates, isEmpty);
    expect(await jobs(db), isEmpty);
    // Shown as collected: what the server recorded.
    expect(out.recorded, 400);
  });

  test('part goes on a cash bill: the server\'s row is not overwritten', () async {
    net.openCashBills = 300;
    final out = await collect(ActionId('CP'), 400);
    // Server: 300 onto the open cash bill, a 100 receipt row for the rest.
    expect(net.serverPaymentRows, {out.id: 100});
    // Before the fix the phone upserted client_payments {amount: 400} over
    // that 100 row, so the 300 counted twice. Now nothing is written.
    expect(net.updates.where((u) => u.contains('client_payments')), isEmpty);
    expect(out.recorded, 400, reason: '300 on the cash bill + 100 receipt');
  });

  test('a lost reply is kept with its id, never "not saved"; counted once', () async {
    final payId = ActionId('CP');
    final id = payId.forAction('CLI-1|400.0|CASH|2026-11-29|');
    net.commitThenTimeout.add(id);
    final out = await collect(payId, 400);
    expect(out.id, id);
    expect(out.queued, isTrue);
    expect(out.answer, isNot(SettleAnswer.notRecorded));
    await svc.sync(force: true);
    expect(net.settlements, hasLength(1));
    expect((await jobs(db)).single.status, JobStatus.success);
  });

  test('a queued old-shape Collect replays without p_invoice_ids', () async {
    // Exactly what 1.7.38 queued when offline.
    await svc.queueMutation(
      targetTable: 'rpc:settle_client_payment',
      action: 'rpc',
      rpcName: kSettleClientPayment,
      payload: {
        'p_id': 'CP-1732867200000',
        'p_tenant_id': 'T1',
        'p_client_id': 'CLI-1',
        'p_amount': 400,
        'p_method': 'CASH',
        'p_date': '2026-11-29',
        'p_invoice_ids': <String>[],
        'p_notes': null,
      },
      fireAndForgetFlush: false,
    );
    await svc.sync(force: true);
    final job = (await jobs(db)).single;
    expect(job.status, JobStatus.success, reason: 'not refused forever');
    expect(net.settlements.single.containsKey('p_invoice_ids'), isFalse);
    expect(net.settlements.single['p_id'], 'CP-1732867200000', reason: 'same id');
    // The stored job is untouched (an older id keeps working as it is).
    expect(jsonDecode(job.payload), containsPair('p_invoice_ids', <dynamic>[]));
  });

  test('a refusal is rethrown and the id is kept for the retry', () async {
    final payId = ActionId('CP');
    final id = payId.forAction('CLI-1|400.0|CASH|2026-11-29|');
    net.refuse[id] = 'Access denied';
    await expectLater(collect(payId, 400), throwsA(isA<PostgrestException>()));
    expect(payId.current, id);
  });

  test('invoice payment keeps the method picked in the sheet', () {
    for (final m in ['CASH', 'UPI', 'BANK']) {
      final row = creditReceiptRow(
          id: 'CP-1', tenantId: 'T1', clientId: 'C', amount: 50,
          date: '2026-11-29', pickedMethod: m);
      expect(row['payment_method'], m);
    }
  });
}
