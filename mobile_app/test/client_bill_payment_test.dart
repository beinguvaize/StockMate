// "Record payment" on a client's credit bill: one settle_client_payment call
// for that bill, one id per payment across retries, the real reason on a
// refusal, and no client_payments row written by the phone.

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show writeFailureText;
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/invoices/data/client_bill_payment.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class _Server {
  final calls = <Map<String, dynamic>>[];
  final receipts = <String, num>{}; // id -> amount
  Object? refuse; // before anything is written
  bool loseReply = false; // written, then the reply is lost

  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    expect(name, kSettleClientPayment);
    calls.add(Map.of(params));
    final r = refuse;
    if (r != null) {
      refuse = null;
      throw r;
    }
    final id = params['p_id'] as String;
    final dup = receipts.containsKey(id);
    if (!dup) receipts[id] = params['p_amount'] as num;
    if (loseReply) {
      loseReply = false;
      throw TimeoutException('reply lost');
    }
    return {if (dup) 'duplicate': true, 'payment_id': id};
  }
}

Future<SettleAnswer> _record(_Server s, ActionId payId,
        {double amount = 400, String method = 'UPI'}) =>
    recordOnClientBill(s.rpc, payId,
        tenantId: 'T1',
        clientId: 'C1',
        saleId: 'SAL-1',
        amount: amount,
        date: '2026-12-22',
        method: method,
        recordedBy: 'U1');

void main() {
  test('one call, all nine parameters, for the bill it is recorded on', () async {
    for (final m in ['CASH', 'UPI', 'BANK']) {
      final s = _Server();
      expect(await _record(s, ActionId('CP'), method: m), SettleAnswer.recorded);
      final p = s.calls.single;
      expect(p.keys.toSet(), kProductionRpcParams[kSettleClientPayment]);
      expect(p['p_bills'], ['SAL-1']);
      expect(p['p_client_id'], 'C1');
      expect(p['p_amount'], 400);
      expect(p['p_method'], m, reason: 'the method picked, never CREDIT');
      expect(p['p_date'], '2026-12-22');
      expect(p['p_recorded_by'], 'U1');
    }
  });

  test('a lost reply: pressing again resends the id and is recorded once', () async {
    final s = _Server()..loseReply = true;
    final payId = ActionId('CP');
    await expectLater(_record(s, payId), throwsA(isA<TimeoutException>()));
    expect(await _record(s, payId), SettleAnswer.alreadyRecorded);
    expect(s.calls[1]['p_id'], s.calls[0]['p_id']);
    expect(s.receipts, hasLength(1));
  });

  test('a confirmed payment, or another amount or method, gets a new id', () async {
    final s = _Server();
    final payId = ActionId('CP');
    await _record(s, payId);
    await _record(s, payId);
    s.refuse = TimeoutException('x');
    await expectLater(_record(s, payId, amount: 50), throwsA(isA<TimeoutException>()));
    await _record(s, payId, amount: 60);
    await _record(s, payId, amount: 60, method: 'CASH');
    expect({for (final c in s.calls) c['p_id']}, hasLength(5));
  });

  test('a refusal comes back as it was, and the id is kept', () async {
    final s = _Server()
      ..refuse = const PostgrestException(
          message: 'Bill SAL-1 was voided or deleted.',
          code: 'P0001',
          hint: 'BILL_NOT_LIVE');
    final payId = ActionId('CP');
    Object? got;
    try {
      await _record(s, payId);
    } catch (e) {
      got = e;
    }
    expect(got, isA<PostgrestException>());
    expect(writeFailureText(got!), 'Bill SAL-1 was voided or deleted.');
    expect(payId.current, s.calls.single['p_id']);
    expect(s.receipts, isEmpty);
  });

  test('an id the server had from another payment is not called recorded', () async {
    final s = _Server();
    final payId = ActionId('CP');
    final id = payId.forAction(salePaymentKey('SAL-1', 400, 'UPI'));
    s.receipts[id] = 999;
    await expectLater(_record(s, payId), throwsA(kSettleNotRecorded));
    expect(payId.current, isNull, reason: 'the next try draws a new id');
  });

  test('a server without p_bills: a plain sentence, nothing sent untargeted', () async {
    final s = _Server()
      ..refuse = const PostgrestException(message: 'no function', code: 'PGRST202');
    Object? got;
    try {
      await _record(s, ActionId('CP'));
    } catch (e) {
      got = e;
    }
    expect(got, kBillPaymentNotOnServer);
    expect(writeFailureText(got!), kBillPaymentNotOnServer);
    expect(s.calls, hasLength(1));
  });

  test('no screen writes client_payments itself', () {
    final write = RegExp(
        r"from\(\s*'client_payments'\s*\)\s*\.\s*(insert|upsert|update|delete)\(");
    final bad = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') && write.hasMatch(f.readAsStringSync())) f.path,
    ];
    expect(bad, isEmpty);
  });
}
