// Collect Payment on the phone: one settle_client_payment call, the same one
// web makes, and nothing else. The server spreads it oldest bill first.

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_payment.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'support/fake_sync_transport.dart';

Map<String, dynamic> params({String id = 'CP-1', String? notes}) =>
    settleClientPaymentParams(
      id: id,
      tenantId: 'T1',
      clientId: 'C1',
      amount: 500,
      date: '2026-11-28',
      method: 'CASH',
      notes: notes,
      recordedBy: 'U1',
    );

void main() {
  test('sends exactly the eight parameters the server function takes', () {
    final p = params(notes: '  cheque 12 ');
    expect(p.keys.toSet(), {
      'p_id', 'p_tenant_id', 'p_client_id', 'p_amount', 'p_date', 'p_method',
      'p_notes', 'p_recorded_by',
    });
    expect(p.containsKey('p_invoice_ids'), isFalse,
        reason: 'the server cannot honour picked bills; PostgREST finds no function');
    expect(p['p_notes'], 'cheque 12');
    expect(params(notes: '   ')['p_notes'], isNull);
  });

  group('through the sync service', () {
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

    test('online: one call, no receipt row written by the phone', () async {
      final queued = await svc.rpcOnlineOrQueue(kSettleClientPayment, params());
      expect(queued, isFalse);
      expect(net.calls, ['settle_client_payment:CP-1']);
      expect(net.updates, isEmpty, reason: 'no client_payments upsert over the server receipt');
    });

    test('offline: queued, and the replay is the same call with the same id', () async {
      net.online = false;
      final queued = await svc.rpcOnlineOrQueue(kSettleClientPayment, params());
      expect(queued, isTrue);
      net.goOnline();
      await svc.sync();
      expect(net.calls, ['settle_client_payment:CP-1']);
      expect(net.recorded['CP-1'], params());
    });

    test('lost reply: kept to resend with the same id, counted once', () async {
      net.commitThenTimeout.add('CP-1');
      final queued = await svc.rpcOnlineOrQueue(kSettleClientPayment, params());
      expect(queued, isTrue);
      await svc.sync(force: true);
      expect(net.calls, ['settle_client_payment:CP-1', 'settle_client_payment:CP-1']);
      expect(net.recorded, hasLength(1));
    });

    test('a refusal is thrown with the server reason, nothing queued', () async {
      net.refuse['CP-1'] = 'Choose how the money was paid (Cash, UPI or Bank).';
      Object? err;
      try {
        await svc.rpcOnlineOrQueue(kSettleClientPayment, params());
      } catch (e) {
        err = e;
      }
      expect(err, isA<PostgrestException>());
      expect(collectFailText(err!), 'Payment not saved: Choose how the money was paid (Cash, UPI or Bank).');
      expect(await svc.pendingCount(), 0);
    });
  });

  test('a transport failure says it may have saved, never "not saved"', () {
    final t = collectFailText(TimeoutException('x'));
    expect(t, startsWith('May have saved'));
    expect(t.toLowerCase(), isNot(contains('not saved')));
    expect(collectDoneText('₹500', queued: true), contains('may already have saved'));
    expect(collectDoneText('₹500', queued: false), '₹500 payment recorded');
  });
}
