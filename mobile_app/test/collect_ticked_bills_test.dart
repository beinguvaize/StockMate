// Collect payment with bills ticked: one settle_client_payment call with
// p_bills (server 20270132), the same p_id on Try again, and a hold when the
// server does not take p_bills yet.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_with_bills.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class _Server {
  _Server({this.hasBills = true});
  final bool hasBills;
  final calls = <Map<String, dynamic>>[];
  final claimed = <String>{};
  final outcomes = <Object>[]; // errors to throw, in order, before answering

  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    expect(name, kSettleClientPayment);
    // PostgREST matches by names: an unknown one finds no function, and
    // nothing runs.
    final known = {
      'p_id', 'p_tenant_id', 'p_client_id', 'p_amount', 'p_date', 'p_method',
      'p_notes', 'p_recorded_by', if (hasBills) 'p_bills',
    };
    if (!known.containsAll(params.keys)) {
      throw const PostgrestException(
          message: 'Could not find the function public.settle_client_payment',
          code: 'PGRST202');
    }
    calls.add(Map.of(params));
    final dup = !claimed.add(params['p_id'] as String);
    if (outcomes.isNotEmpty) throw outcomes.removeAt(0);
    return {
      if (dup) 'duplicate': true,
      'payment_row_amount': params['p_amount'],
      'cash_sale_portion': 0,
      'payment_id': params['p_id'],
    };
  }
}

Future<dynamic> _send(_Server s, String id, List<String> ticked) =>
    sendClientCollection(s.rpc,
        id: id,
        tenantId: 'T1',
        clientId: 'C1',
        amount: 900,
        date: '2026-12-06',
        method: 'UPI',
        notes: '  ',
        recordedBy: 'U1',
        bills: billsForServer(ticked));

void main() {
  test('ticked bills go as p_bills, in tick order, ids as the rows have them', () async {
    final s = _Server();
    await _send(s, 'CP-1', ['INV-0007', 'SALE:S-3', 'INV-0002', 'SALE:S-3', ' ']);
    final p = s.calls.single;
    expect(p['p_bills'], ['INV-0007', 'SALE:S-3', 'INV-0002']);
    expect(p['p_id'], 'CP-1');
    expect(p['p_client_id'], 'C1');
    expect(p['p_amount'], 900);
    expect(p['p_method'], 'UPI');
    expect(p['p_notes'], isNull);
    expect(p.keys.toSet(), {...kProductionRpcParams[kSettleClientPayment]!});
  });

  test('nothing ticked: the eight parameters every server has, no p_bills', () async {
    final s = _Server(hasBills: false);
    await _send(s, 'CP-1', const []);
    expect(s.calls.single.containsKey('p_bills'), isFalse);
  });

  test('Try again after an unclear failure resends the same p_id; recorded once', () async {
    final s = _Server();
    s.outcomes.add(TimeoutException('reply lost')); // committed, reply lost
    final payId = ActionId('CP');
    String key() => ['C1', 900.0, 'UPI', '2026-12-06', '', 'INV-0002', 'INV-0007'].join('|');
    final first = payId.forAction(key());
    payId.markSent();
    await expectLater(_send(s, first, ['INV-0007', 'INV-0002']),
        throwsA(isA<TimeoutException>()));
    final again = payId.forAction(key());
    expect(again, first, reason: 'kept until a confirmed answer');
    final answer = await _send(s, again, ['INV-0007', 'INV-0002']);
    expect(readSettleAnswer(answer, resend: payId.sentBefore),
        SettleAnswer.alreadyRecorded);
    expect(s.claimed, {first}, reason: 'one receipt on the server');
  });

  test('a server without p_bills: held with a reason, never re-sent untargeted', () async {
    final s = _Server(hasBills: false);
    await expectLater(_send(s, 'CP-1', ['INV-0007']),
        throwsA(isA<TickedBillsNotOnServer>()));
    expect(s.calls, isEmpty, reason: 'nothing ran, nothing written');
    expect(const TickedBillsNotOnServer().toString(), kTickedBillsNotOnServer);
  });

  test('a queued job carrying p_bills is never stripped to an untargeted one', () {
    final p = settleClientPaymentParams(
        id: 'CP-1', tenantId: 'T1', clientId: 'C1', amount: 1, date: 'd',
        method: 'CASH', bills: ['INV-1']);
    expect(fitToProduction(kSettleClientPayment, p)['p_bills'], ['INV-1']);
  });

  test('a server refusal comes back as it was sent', () async {
    final s = _Server();
    const refusal = PostgrestException(
        message: 'Bill INV-0007 belongs to another client. Refresh the list and tick the bills again.',
        code: '22023',
        hint: 'BILL_OF_ANOTHER_CLIENT');
    s.outcomes.add(refusal);
    await expectLater(_send(s, 'CP-1', ['INV-0007']), throwsA(same(refusal)));
  });
}
