// "Record payment" on a client's credit bill: one settle_client_payment call
// for that bill, one id per payment across retries, the real reason on a
// refusal, and no client_payments row written by the phone.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile_app/features/invoices/data/bill_payment_notes.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show writeFailureText;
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

final _store = PendingBillPayments.instance;

/// settle_sale_payment: an op id is applied once.
class _SaleServer {
  final calls = <Map<String, Object>>[];
  final ops = <String>{};
  Object? refuse;
  bool loseReply = false;

  Future<Map<String, dynamic>?> settle(
      {required double amount,
      required String method,
      required String date,
      required String opId}) async {
    calls.add(
        {'amount': amount, 'method': method, 'date': date, 'opId': opId});
    final r = refuse;
    if (r != null) {
      refuse = null;
      throw r;
    }
    final dup = !ops.add(opId);
    if (loseReply) {
      loseReply = false;
      throw TimeoutException('reply lost');
    }
    return {'status': 'PARTIAL', if (dup) 'duplicate': true};
  }
}

Future<Map<String, dynamic>?> _sale(_SaleServer s,
        {double amount = 400,
        String date = '2026-12-22',
        Set<String> checked = const {},
        SheetSession? sheet}) =>
    recordOnSaleBill(_store,
        tenantId: 'T1',
        saleId: 'SAL-1',
        amount: amount,
        date: date,
        method: 'CASH',
        settle: s.settle,
        sheet: sheet ?? SheetSession(checked: {...checked}));

Future<SettleAnswer> _record(_Server s,
        {double amount = 400,
        String method = 'UPI',
        String sale = 'SAL-1',
        String date = '2026-12-22',
        Set<String> checked = const {},
        SheetSession? sheet}) =>
    recordOnClientBill(s.rpc, _store,
        tenantId: 'T1',
        clientId: 'C1',
        saleId: sale,
        amount: amount,
        date: date,
        method: method,
        recordedBy: 'U1',
        sheet: sheet ?? SheetSession(checked: {...checked}));

Future<BillPaymentCheck> _check(_Server s, {double paid = 0}) =>
    checkPendingPayments(_store, 'SAL-1',
        readBill: (_) async => {'tenant_id': 'T1', 'paidAmount': paid, 'totalAmount': 1000},
        hasReceipt: (p, _) async => s.receipts.containsKey(p.id));

Future<Object?> _error(Future<Object?> f) async {
  try {
    await f;
  } catch (e) {
    return e;
  }
  return null;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    _store.forgetMemory();
  });

  test('one call, all nine parameters, for the bill it is recorded on', () async {
    for (final m in ['CASH', 'UPI', 'BANK']) {
      final s = _Server();
      expect(await _record(s, method: m), SettleAnswer.recorded);
      final p = s.calls.single;
      expect(p.keys.toSet(), kProductionRpcParams[kSettleClientPayment]);
      expect(p['p_bills'], ['SAL-1']);
      expect(p['p_client_id'], 'C1');
      expect(p['p_amount'], 400);
      expect(p['p_method'], m, reason: 'the method picked, never CREDIT');
      expect(p['p_date'], '2026-12-22');
      expect(p['p_recorded_by'], 'U1');
    }
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
  });

  test('a lost reply: the sheet reopened resends the id, date too, once', () async {
    final s = _Server()..loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    expect(await _error(_record(s, date: '2026-12-23')), isA<PaymentAlreadySaved>());
    expect(s.calls[1]['p_id'], s.calls[0]['p_id']);
    expect(s.calls[1]['p_date'], '2026-12-22');
    expect(s.receipts, hasLength(1));
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
  });

  test('it survives an app restart', () async {
    final s = _Server()..loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    _store.forgetMemory();
    expect(await _error(_record(s)), isA<PaymentAlreadySaved>());
    expect(s.receipts, hasLength(1));
  });

  test('a second payment of the same amount after a confirmed one records', () async {
    final s = _Server();
    await _record(s, amount: 500, method: 'CASH');
    await _record(s, amount: 500, method: 'CASH');
    expect(s.receipts, hasLength(2));
  });

  test('another amount or method waits for the bill to be read', () async {
    final s = _Server()..loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    for (final other in [
      () => _record(s, amount: 50),
      () => _record(s, method: 'CASH'),
    ]) {
      expect(await _error(other()), isA<UnconfirmedPaymentExists>());
    }
    expect(s.calls, hasLength(1), reason: 'nothing sent');
    // Another bill is not held back.
    await _record(s, sale: 'SAL-2', amount: 50);
  });

  test('amount changed and changed back keeps the first id', () async {
    final s = _Server()..loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    final first = s.calls.single['p_id'] as String;
    s.receipts.clear(); // it had not landed yet
    final c = await _check(s);
    expect(c.unconfirmed.single.id, first);
    s.loseReply = true;
    await expectLater(_record(s, amount: 50, checked: {first}),
        throwsA(isA<TimeoutException>()));
    expect(s.calls[1]['p_id'], isNot(first));
    await _record(s);
    expect(s.calls[2]['p_id'], first);
  });

  test('the check finds a landed receipt, drops it and shows the bill', () async {
    final s = _Server()..loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    final c = await _check(s, paid: 400);
    expect(await _store.forBill('T1', 'SAL-1'), hasLength(1),
        reason: 'not forgotten until it is said');
    final said = takeCleared(c);
    expect(c.landed, hasLength(1));
    expect(c.unconfirmed, isEmpty);
    expect(said, contains('was saved'));
    expect(billCheckNote(c), contains('paid of'));
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    // A genuine second payment now gets a new id.
    expect(await _error(_record(s)), isA<RepeatOfSaved>());
    expect(await _record(s, sheet: SheetSession()..another = true),
        SettleAnswer.recorded);
    expect(s.receipts, hasLength(2));
  });

  group('asked once before repeating a payment just said to be saved', () {
    Future<void> saved(_Server s) async {
      s.loseReply = true;
      await expectLater(_record(s), throwsA(isA<TimeoutException>()));
      takeCleared(await _check(s, paid: 400));
    }

    test('same amount and method: held, nothing sent or stored', () async {
      final s = _Server();
      await saved(s);
      final calls = s.calls.length;
      expect(await _error(_record(s)), isA<RepeatOfSaved>());
      expect(s.calls, hasLength(calls));
      expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
      final now = DateTime(2026, 12, 23, 18);
      String q(DateTime at) => repeatQuestion(500, 'CASH', at, now: now);
      expect(
          q(now.subtract(const Duration(minutes: 3))),
          '₹500 cash was already saved on this bill a moment ago. '
          'Record another ₹500 cash?');
      expect(q(DateTime(2026, 12, 23, 15, 40)),
          contains('on this bill today at 3:40 pm.'));
      expect(q(DateTime(2026, 12, 22, 19, 5)),
          contains('yesterday at 7:05 pm.'));
    });

    test('a different amount or method, or another bill, is not asked',
        () async {
      final s = _Server();
      await saved(s);
      await _record(s, amount: 300);
      await _record(s, method: 'CASH');
      await _record(s, sale: 'SAL-2');
    });

    test('after a restart it still asks at 23h, not at 25h', () async {
      final s = _Server();
      await saved(s);
      addTearDown(() => _store.clock = DateTime.now);
      for (final (hours, asked) in [(23, true), (25, false)]) {
        _store.forgetMemory(); // app restarted
        _store.clock = () => DateTime.now().add(Duration(hours: hours));
        final got = await _error(_record(s));
        expect(got is RepeatOfSaved, asked, reason: '${hours}h');
      }
    });

    test('kept by shop and bill', () async {
      final s = _Server();
      await saved(s);
      expect(_store.saidSavedAt('T1', 'SAL-1', 400, 'UPI'), isNotNull);
      expect(_store.saidSavedAt('T2', 'SAL-1', 400, 'UPI'), isNull);
    });

    test('"record another" ends the question, also after a restart', () async {
      final s = _Server();
      await saved(s);
      await _record(s, sheet: SheetSession()..another = true);
      _store.forgetMemory();
      expect(await _record(s), SettleAnswer.recorded);
    });
  });

  group('a damaged saved list', () {
    const attempts = 'pending_bill_payments_v1';
    const said = 'said_saved_bill_payments_v1';
    final good = {
      attempts: jsonEncode([
        PendingBillPayment(
                id: 'CP-1',
                tenantId: 'T1',
                saleId: 'SAL-1',
                amount: 400,
                method: 'UPI',
                date: '2026-12-22',
                savedAt: DateTime.now())
            .toJson()
      ]),
      said: jsonEncode([
        SavedReport('T1', 'SAL-1', 500, 'CASH', DateTime.now()).toJson()
      ]),
    };
    final damage = <String, Object>{
      'not JSON': 'xx{',
      'cut short': '[{"id":"CP-9",',
      'not a list': '{"a":1}',
      'entry not a map': '[7]',
      'entry missing fields': '[{"id":"CP-9"}]',
      'not text at all': 42,
    };
    for (final bad in [attempts, said]) {
      for (final kind in damage.entries) {
        test('${bad == attempts ? 'attempts' : 'saved reports'}: ${kind.key}',
            () async {
          final other = bad == attempts ? said : attempts;
          SharedPreferences.setMockInitialValues(
              {bad: kind.value, other: good[other]!});
          _store.forgetMemory();
          expect(await _store.warning(), PendingBillPayments.damagedLine);
          expect((await _store.forBill('T1', 'SAL-1')).length,
              other == attempts ? 1 : 0);
          expect(_store.saidSavedAt('T1', 'SAL-1', 500, 'CASH') != null,
              other == said);
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.get('$bad.damaged'), '${kind.value}');
          // A save writes over neither the aside copy nor the good list.
          await _store.add(PendingBillPayment(
              id: 'CP-2',
              tenantId: 'T1',
              saleId: 'SAL-2',
              amount: 1,
              method: 'CASH',
              date: '2026-12-22',
              savedAt: DateTime.now()));
          _store.forgetMemory();
          expect((await _store.forBill('T1', 'SAL-1')).length,
              other == attempts ? 1 : 0);
          expect(prefs.get('$bad.damaged'), '${kind.value}');
          expect(await _store.warning(), PendingBillPayments.damagedLine,
              reason: 'still said after a restart');
        });
      }
    }

    test('nothing damaged says nothing', () async {
      SharedPreferences.setMockInitialValues({...good});
      _store.forgetMemory();
      expect(await _store.warning(), isNull);
    });
  });

  test('a clock set back says "earlier", with no time', () {
    final now = DateTime(2026, 12, 23, 12);
    expect(
        repeatQuestion(500, 'CASH', now.add(const Duration(hours: 2)), now: now),
        '₹500 cash was already saved on this bill earlier. '
        'Record another ₹500 cash?');
  });

  test('a check that cannot read drops nothing', () async {
    final s = _Server()..loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    await expectLater(
        checkPendingPayments(_store, 'SAL-1',
            readBill: (_) async => throw TimeoutException('no'),
            hasReceipt: (_, _) async => true),
        throwsA(isA<TimeoutException>()));
    expect(await _store.forBill('T1', 'SAL-1'), hasLength(1));
    expect(readFailureReason(TimeoutException('no')), contains('could not be reached'));
    expect(earlierPaymentNote(await _store.forBill('T1', 'SAL-1')),
        allOf(contains('may have been saved'), contains('Checking')));
  });

  test('a refusal comes back as it was, and clears the attempt', () async {
    final s = _Server()
      ..refuse = const PostgrestException(
          message: 'Bill SAL-1 was voided or deleted.',
          code: 'P0001',
          hint: 'BILL_NOT_LIVE');
    final got = await _error(_record(s));
    expect(got, isA<PostgrestException>());
    expect(writeFailureText(got!), 'Bill SAL-1 was voided or deleted.');
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    expect(s.receipts, isEmpty);
  });

  test('a first send that never left clears; a resend keeps and says why', () async {
    final s = _Server()..refuse = const SocketException('Failed host lookup');
    await expectLater(_record(s), throwsA(isA<SocketException>()));
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);

    s.loseReply = true;
    await expectLater(_record(s), throwsA(isA<TimeoutException>()));
    s.refuse = const SocketException('Failed host lookup');
    final got = await _error(_record(s));
    expect(writeFailureText(got!), kResendNotSent);
    expect(await _store.forBill('T1', 'SAL-1'), hasLength(1));
  });

  test('a lost reply never reads as not saved', () async {
    final s = _Server()..loseReply = true;
    final got = await _error(_record(s));
    expect(writeFailureText(got!).toLowerCase(), isNot(contains('not saved')));
    expect(writeFailureText(got).toLowerCase(), isNot(contains('nothing was')));
  });

  test('an id the server had from another payment is not called recorded', () async {
    final s = _Server();
    final other = _Server();
    // The server answers duplicate to a first send.
    Future<dynamic> dup(String n, Map<String, dynamic> p) async {
      other.calls.add(p);
      return {'duplicate': true};
    }

    await expectLater(
        recordOnClientBill(dup, _store,
            tenantId: 'T1', clientId: 'C1', saleId: 'SAL-1',
            amount: 400, date: '2026-12-22', method: 'UPI'),
        throwsA(kSettleNotRecorded));
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    expect(s.calls, isEmpty);
  });

  test('a server without p_bills: a plain sentence, nothing sent untargeted', () async {
    final s = _Server()
      ..refuse = const PostgrestException(message: 'no function', code: 'PGRST202');
    final got = await _error(_record(s));
    expect(got, kBillPaymentNotOnServer);
    expect(writeFailureText(got!), kBillPaymentNotOnServer);
    expect(s.calls, hasLength(1));
    expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
  });

  group('after the Tester run', () {
    test('two genuine 500s on a walk-in bill end with 1000 recorded', () async {
      var paid = 0.0;
      var lose = true;
      final ops = <String>{};
      Future<Map<String, dynamic>?> settle(
          {required double amount,
          required String method,
          required String date,
          required String opId}) async {
        final dup = !ops.add(opId);
        if (!dup) paid += amount;
        if (lose) {
          lose = false;
          throw TimeoutException('reply lost');
        }
        return {'paid_amount': paid, if (dup) 'duplicate': true};
      }

      Future<Object?> go({SheetSession? sheet}) => _error(recordOnSaleBill(_store,
          sheet: sheet,
          tenantId: 'T1',
          saleId: 'SAL-1',
          paidBefore: paid,
          amount: 500,
          date: '2026-12-22',
          method: 'CASH',
          settle: settle));

      expect(await go(), isA<TimeoutException>());
      final again = await go();
      expect(again, isA<PaymentAlreadySaved>());
      final note = alreadySavedNote((again as PaymentAlreadySaved).attempt,
          const BillPaymentCheck(
              paid: 500, total: 1000, landed: [], unconfirmed: []));
      expect(note, contains('cash payment from 22 Dec was already saved'));
      expect(note, contains('slide again to record it'));
      expect(await go(), isA<RepeatOfSaved>());
      expect(paid, 500, reason: 'nothing sent before the answer');
      expect(await go(sheet: SheetSession()..another = true), isNull);
      expect(paid, 1000);
    });

    test('a refusal on a resend keeps the id and counts once', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      s.refuse =
          const PostgrestException(message: 'Access denied', code: 'P0001');
      final got = await _error(_sale(s));
      expect(writeFailureText(got!), contains('Access denied'));
      expect(writeFailureText(got), contains('may have been saved'));
      expect(await _error(_sale(s)), isA<PaymentAlreadySaved>());
      expect(s.ops, hasLength(1));
    });

    test('less recorded than sent is said exactly', () async {
      for (final (answer, before, want) in [
        ({'recorded': 0, 'paid_amount': 1000}, 1000.0, 0.0),
        ({'recorded': 100, 'paid_amount': 1000}, 900.0, 100.0),
      ]) {
        final got = await _error(recordOnSaleBill(_store,
            tenantId: 'T1',
            saleId: 'SAL-1',
            paidBefore: before,
            amount: 400,
            date: '2026-12-22',
            method: 'CASH',
            settle: (
                    {required amount,
                    required method,
                    required date,
                    required opId}) async =>
                answer));
        expect((got as PaymentNotFullyRecorded).recorded, want);
        final note = notFullyRecordedNote(got.attempt, got.recorded, null);
        expect(note, contains(want == 0 ? 'Nothing was recorded' : 'was not'));
      }
      expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    });

    test('the note carries the attempt\'s own date', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(
          _sale(s, date: '2026-12-02'), throwsA(isA<TimeoutException>()));
      expect(earlierPaymentNote(await _store.forBill('T1', 'SAL-1')),
          contains('from 2 Dec'));
    });

    test('kept by shop; over 30 days it goes, and says so', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      expect(await _store.forBill('T2', 'SAL-1'), isEmpty);
      addTearDown(() => _store.clock = DateTime.now);
      Future<BillPaymentCheck> check() => checkPendingPayments(_store, 'SAL-1',
          readBill: (_) async =>
              {'tenant_id': 'T1', 'paidAmount': 0, 'totalAmount': 1000},
          hasReceipt: (_, _) async => null);
      _store.clock = () => DateTime.now().add(const Duration(days: 29));
      expect((await check()).expired, isEmpty);
      _store.clock = () => DateTime.now().add(const Duration(days: 31));
      expect(await _store.forBill('T1', 'SAL-1'), hasLength(1),
          reason: 'never dropped silently');
      expect(takeCleared(await check()), contains('over 30 days old'));
      _store.forgetMemory();
      expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    });

    test('nothing else in the app removes an attempt', () {
      final users = [
        for (final f
            in Directory('lib').listSync(recursive: true).whereType<File>())
          if (f.path.endsWith('.dart') &&
              f.readAsStringSync().contains('.forget('))
            f.path.split('/').last,
      ];
      // Collections (open_collections.dart) keep their own notes in the same
      // store, under the client and never under a bill.
      expect(users.toSet(), {'client_bill_payment.dart', 'open_collections.dart'});
      final collections = File('lib/features/cash_collection/data/open_collections.dart').readAsStringSync();
      expect(collections, contains("String _slot(String clientId) => 'client:\$clientId';"));
      expect(RegExp(r'_store\.forBill\(').allMatches(collections).length, 1);
      expect(collections, contains('_store.forBill(tenantId, _slot(clientId))'));
      expect(collections, contains('assert(p.route == PendingBillPayment.collectionRoute)'));
      // The other remover, the check's release, is private to that file.
      final outside = [
        for (final f
            in Directory('lib').listSync(recursive: true).whereType<File>())
          if (f.path.endsWith('.dart') &&
              !f.path.endsWith('/client_bill_payment.dart') &&
              RegExp(r'\b_?release\(').hasMatch(f.readAsStringSync()) &&
              f.readAsStringSync().contains('BillPaymentCheck'))
            f.path,
      ];
      expect(outside, isEmpty);
      expect(
          File('lib/features/invoices/data/client_bill_payment.dart')
              .readAsStringSync(),
          isNot(contains(' release(')),
          reason: 'a public release() would remove without saying so');
    });

    test('a voided or deleted bill takes no payment', () {
      expect(billClosedReason({'voided_at': '2026-12-01'}), isNotNull);
      expect(billClosedReason({'deleted_at': '2026-12-01'}), isNotNull);
      expect(billClosedReason({'paymentStatus': 'voided'}), isNotNull);
      expect(billClosedReason({'paymentStatus': 'UNPAID'}), isNull);
      expect(billClosedReason(null), isNull);
    });
  });

  group('old attempts and walk-in re-read', () {
    final later = const Duration(days: 3);
    Future<void> age() async {
      final t = DateTime.now().add(later);
      _store.clock = () => t;
      addTearDown(() => _store.clock = DateTime.now);
    }

    Future<BillPaymentCheck> checkSale(bool? found, {Set<String> sent = const {}}) =>
        checkPendingPayments(_store, 'SAL-1',
            session: sent,
            readBill: (_) async =>
                {'tenant_id': 'T1', 'paidAmount': 0, 'totalAmount': 1000},
            hasReceipt: (_, _) async => found);

    test('client bill: an old attempt with no receipt is dropped, new date',
        () async {
      final s = _Server()..loseReply = true;
      await expectLater(_record(s), throwsA(isA<TimeoutException>()));
      s.receipts.clear();
      await age();
      expect(await _error(_record(s, date: '2026-12-25')),
          isA<UnconfirmedPaymentExists>(), reason: 'not resent unasked');
      final c = await checkSale(false);
      expect(c.dropped, hasLength(1));
      expect(takeCleared(c), contains('did not reach the server'));
      await _record(s, date: '2026-12-25');
      expect(s.calls.last['p_id'], isNot(s.calls.first['p_id']));
      expect(s.calls.last['p_date'], '2026-12-25');
    });

    test('the same sheet session resends the id and date however late',
        () async {
      final s = _Server()..loseReply = true;
      final sheet = SheetSession();
      await expectLater(
          _record(s, sheet: sheet), throwsA(isA<TimeoutException>()));
      await age();
      expect(await _error(_record(s, sheet: sheet, date: '2026-12-25')),
          isA<PaymentAlreadySaved>());
      expect(s.calls.last['p_id'], s.calls.first['p_id']);
      expect(s.calls.last['p_date'], '2026-12-22');
    });

    test('walk-in: old attempt needs a choice; resend or new', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      await age();
      final c = await checkSale(null);
      final old = c.choose.single;
      expect(resendLabel(old), contains('from 22 Dec (safe: counted once)'));
      final sheet = SheetSession(checked: {old.id});
      expect(await _error(_sale(s, sheet: sheet)),
          isA<UnconfirmedPaymentExists>());
      sheet.resend = old.id;
      expect(await _error(_sale(s, sheet: sheet, date: '2026-12-25')),
          isA<PaymentAlreadySaved>());
      expect(s.calls.last['opId'], old.id);
      expect(s.calls.last['date'], '2026-12-22');

      s.loseReply = true;
      await expectLater(_sale(s, sheet: SheetSession()..another = true),
          throwsA(isA<TimeoutException>()));
      _store.clock = () => DateTime.now().add(later * 2);
      final second = (await checkSale(null)).choose.single;
      takeAsNewPayment(_store, second, null); // "This is a new payment today"
      await _sale(s, date: '2026-12-28');
      expect(s.calls.last['opId'], isNot(second.id));
      expect(s.calls.last['date'], '2026-12-28');
    });

    test('the bill\'s shop is used, whatever shop is signed in', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      expect(await _store.forBill('OTHER', 'SAL-1'), isEmpty);
      final c = await checkSale(null);
      expect(c.cannotTell, hasLength(1), reason: 'read under the bill\'s shop');
    });

    test('walk-in: the bill not reading before + sent is never "recorded"',
        () async {
      Future<Object?> go(double after) => _error(recordOnSaleBill(_store,
          tenantId: 'T1',
          saleId: 'SAL-1',
          paidBefore: 100,
          readPaid: () async => after,
          amount: 400,
          date: '2026-12-22',
          method: 'CASH',
          settle: (
                  {required amount,
                  required method,
                  required date,
                  required opId}) async =>
              {'paid_amount': 500}));
      expect(await go(500), isNull);
      expect(await go(900), isA<PaymentBillChanged>()); // another device
      expect(await go(300), isA<PaymentBillChanged>());
      final got = await go(900) as PaymentBillChanged;
      expect(
          billChangedNote(
              got.attempt,
              const BillPaymentCheck(
                  paid: 900, total: 1000, landed: [], unconfirmed: [])),
          allOf(contains('another device'), contains('left'),
              contains('Check before taking more')));
    });
  });

  test('walk-in: a failed re-read keeps the attempt unconfirmed', () async {
    final s = _SaleServer();
    Future<Object?> go(Future<double?> Function() read) =>
        _error(recordOnSaleBill(_store,
            tenantId: 'T1',
            saleId: 'SAL-1',
            paidBefore: 0,
            readPaid: read,
            amount: 400,
            date: '2026-12-22',
            method: 'CASH',
            settle: s.settle));
    final got = await go(() async => throw TimeoutException('x'));
    expect(got, isA<PaymentNotReadBack>());
    expect(kNotReadBackNote, isNot(contains('another device')));
    final kept = (await _store.forBill('T1', 'SAL-1')).single;
    expect(await go(() async => 400), isA<PaymentAlreadySaved>());
    expect(s.calls.last['opId'], kept.id);
    expect(s.ops, hasLength(1));
  });

  group('the settle_sale_payment route', () {
    test('a lost reply then reopen resends the op id, date too, once', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      _store.forgetMemory(); // and an app restart
      final got = await _error(_sale(s, date: '2026-12-23'));
      expect(got, isA<PaymentAlreadySaved>());
      expect(s.ops, hasLength(1));
      expect(s.calls[1], s.calls[0]);
      expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    });

    test('a confirmed payment then another of the same amount records', () async {
      final s = _SaleServer();
      expect((await _sale(s))!['status'], 'PARTIAL');
      await _sale(s);
      expect(s.ops, hasLength(2));
    });

    test('a different amount, or the other route, waits for the bill', () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      expect(await _error(_sale(s, amount: 50)), isA<UnconfirmedPaymentExists>());
      expect(await _error(_record(_Server(), amount: 400, method: 'CASH')),
          isA<UnconfirmedPaymentExists>());
      expect(s.calls, hasLength(1));
      final first = s.calls.single['opId'] as String;
      await _sale(s, amount: 50, checked: {first});
      expect(await _error(_sale(s)), isA<PaymentAlreadySaved>());
      expect(s.calls.last['opId'], first);
    });

    test('a refusal clears the attempt', () async {
      final s = _SaleServer()
        ..refuse = const PostgrestException(message: 'voided', code: 'P0001');
      expect(await _error(_sale(s)), isA<PostgrestException>());
      expect(await _store.forBill('T1', 'SAL-1'), isEmpty);
    });

    test('the check says so when a walk-in bill has no receipt to look for',
        () async {
      final s = _SaleServer()..loseReply = true;
      await expectLater(_sale(s), throwsA(isA<TimeoutException>()));
      final c = await checkPendingPayments(_store, 'SAL-1',
          readBill: (_) async => {'tenant_id': 'T1', 'paidAmount': 0, 'totalAmount': 1000},
          hasReceipt: (_, _) async => null);
      expect(c.cannotTell, hasLength(1));
      expect(c.landed, isEmpty);
      expect(billCheckNote(c), contains('cannot count twice'));
      expect(await _store.forBill('T1', 'SAL-1'), hasLength(1));
    });

    test('the receipt id is the server\'s', () {
      expect(saleRouteReceiptId('t-1', 'SAL-1', 'CP-AB'), 'CP-SAL-1-98697b1a00');
    });
  });

  test('no screen writes client_payments itself', () {
    final write = RegExp(
        r"""from\(\s*['"]client_payments['"]\s*\)\s*\.\s*(insert|upsert|update|delete)\(""");
    final bad = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') && write.hasMatch(f.readAsStringSync())) f.path,
    ];
    expect(bad, isEmpty);
  });
}
