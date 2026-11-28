import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/non_cash_expenses.dart';
import 'package:mobile_app/features/hr/data/pay_run.dart';
import 'package:mobile_app/features/hr/data/staff_advances.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, SupabaseClient;

PayLine line(Map<String, dynamic> m) =>
    PayLine({'employeeId': 'e1', 'employeeName': 'A', ...m});

void main() {
  test('no answer from the database means no advances, asked again next time', () async {
    resetAdvancesDetection();
    final dead = SupabaseClient('http://127.0.0.1:9', 'anon');
    final first = detectAdvances(dead);
    expect(await first, isFalse);
    // A transport failure is not kept: the next ask is a new question.
    expect(identical(detectAdvances(dead), first), isFalse);
    resetAdvancesDetection();
  });

  group('non-cash expenses (ADVANCE, ADJUSTMENT)', () {
    test('the method decides when it is known', () {
      expect(isNonCashExpense(method: 'ADVANCE', id: 'x'), isTrue);
      expect(isNonCashExpense(method: 'adjustment', id: 'x'), isTrue);
      expect(isNonCashExpense(method: 'CASH', id: 'PAYADV-r-e'), isFalse);
      expect(isNonCashExpense(method: 'UPI', id: 'x'), isFalse);
    });
    test('offline (no method) the server ids still tell an ADVANCE row', () {
      expect(isNonCashExpense(method: null, id: 'PAYADV-run1-e1'), isTrue);
      expect(isNonCashExpense(method: '', id: 'ADVWO-op1'), isTrue);
      expect(isNonCashExpense(method: null, id: 'PAY-run1-e1'), isFalse);
    });
    test('labels', () {
      expect(lockedExpenseLabel(method: 'ADVANCE', id: 'PAYADV-r-e'),
          'Advance taken back from pay');
      expect(lockedExpenseLabel(method: 'ADVANCE', id: 'ADVWO-1'),
          'Advance written off');
      expect(lockedExpenseLabel(method: 'ADJUSTMENT', id: 'u1'), 'Stock write-off');
      expect(lockedExpenseLabel(method: 'CASH', id: 'u1'), isNull);
    });
    test('a day splits into money and no-money expenses', () {
      final s = splitExpenses([
        {'id': 'a', 'amount': 500, 'payment_method': 'CASH'},
        {'id': 'PAYADV-r-e', 'amount': 1500, 'payment_method': 'ADVANCE'},
        {'id': 'b', 'amount': 200, 'payment_method': 'ADJUSTMENT'},
        {'id': 'ADVWO-1', 'amount': 300}, // offline row, no method
        {'id': 'c', 'amount': 100}, // offline ordinary row
      ]);
      expect(s.all, 2600);
      expect(s.nonCash, 2000);
      expect(s.money, 600);
    });
  });

  group('a failed advance write', () {
    test('a database refusal is a reason: nothing was saved', () {
      final o = advanceWriteOutcome(const PostgrestException(
          message: 'That is more than is owed (₹1200).', code: '22023'));
      expect(o.refused, isTrue);
      expect(o.reason, contains('more than is owed'));
    });
    test('a gateway error or lost reply may have saved', () {
      expect(advanceWriteOutcome(const PostgrestException(message: 'Bad gateway', code: '502')).refused,
          isFalse);
      expect(advanceWriteOutcome(const PostgrestException(message: 'x')).refused, isFalse);
      expect(advanceWriteOutcome(TimeoutException('t')).refused, isFalse);
      expect(advanceWriteOutcome(Exception('SocketException: Failed host lookup')).refused, isFalse);
    });
    test('the old-app refusal is recognised', () {
      expect(
          isAppUpdateRequired(const PostgrestException(
              message: 'APP_UPDATE_REQUIRED: A has a staff advance to take back.', code: 'P0001')),
          isTrue);
      expect(isAppUpdateRequired(Exception('other')), isFalse);
    });
  });

  test('p_options for a database with advances', () {
    expect(advanceOptions(skip: ['b', 'b'], recoverAll: ['c']), {
      'advance_aware': true,
      'skip_advance': ['b'],
      'recover_all': ['c'],
    });
    expect(advanceOptions()['advance_aware'], isTrue);
  });

  group('pay lines carry the server advance figures', () {
    test('with an advance', () {
      final l = line({
        'netPay': 8700,
        'advanceOutstanding': 5000,
        'advancePlanned': 1500,
        'netAfterAdvance': 7200,
        'advanceSplit': [
          {'advanceId': 'a1', 'amount': 500},
          {'advanceId': 'a2', 'amount': 1000},
        ],
        'needsConfirmation': true,
      });
      expect(l.owesAdvance, isTrue);
      expect(l.netAfterAdvance, 7200);
      expect(l.advanceSplit.map((x) => x.amount), [500, 1000]);
      expect(l.needsConfirmation, isTrue);
    });
    test('a server without advances: what is handed over is netPay', () {
      final l = line({'netPay': 3600});
      expect(l.owesAdvance, isFalse);
      expect(l.advancePlanned, 0);
      expect(l.netAfterAdvance, 3600);
      expect(l.advanceSplit, isEmpty);
    });
    test('a saved line: earned before the advance, recovered, paid', () {
      final l = line({'netPay': 7200, 'earnedNet': 8700, 'advanceRecovered': 1500});
      expect(l.earnedNet, 8700);
      expect(l.advanceRecovered, 1500);
      expect(line({'netPay': 100}).earnedNet, 100);
    });
  });

  group('pay run', () {
    PayRun run(Map<String, dynamic> extra, List<Map<String, dynamic>> items) =>
        PayRun.fromJson({
          'period': '2026-11',
          'run': {'from': '2026-11-01', 'to': '2026-11-30', 'items': items, 'held': []},
          ...extra,
        });

    test('footer sums the server lines, nothing worked out', () {
      final r = run({}, [
        {'employeeId': 'a', 'netPay': 8700, 'advancePlanned': 1500, 'netAfterAdvance': 7200},
        {'employeeId': 'b', 'netPay': 11000},
      ]);
      expect(r.advancePlanned, 1500);
      expect(r.handOver, 18200);
    });

    test('"paid before" asked per person when the server says whose', () {
      final r = run({
        'must_confirm_already_paid': true,
        'confirm_employee_ids': ['b'],
      }, [
        {'employeeId': 'a', 'netPay': 1},
        {'employeeId': 'b', 'netPay': 1},
      ]);
      expect(r.confirmEmployeeIds, ['b']);
      expect(r.needsConfirming([r.items.first]), isFalse);
      expect(r.needsConfirming(r.items), isTrue);
    });

    test('an older server answers for the whole run', () {
      final r = run({'must_confirm_already_paid': true}, [
        {'employeeId': 'a', 'netPay': 1},
      ]);
      expect(r.confirmEmployeeIds, isNull);
      expect(r.needsConfirming(r.items), isTrue);
    });
  });

  group('advance rows', () {
    test('status row', () {
      final a = StaffAdvance.fromJson({
        'advance_id': 'a1',
        'employee_id': 'e1',
        'given_on': '2026-11-18',
        'amount': 3000,
        'recovery_per_run': 1000,
        'outstanding': 2000,
        'taken_back': 1000,
        'runs_to_clear': 2,
        'editable': false,
        'cancellable': false,
        'note': 'Bike repair',
      });
      expect(a.isOpen, isTrue);
      expect(a.takenBack, 1000);
      expect(a.runsToClear, 2);
      expect(a.title, 'Bike repair');
      expect(StaffAdvance.fromJson({'advance_id': 'x', 'amount': 1, 'runs_to_clear': null}).runsToClear,
          isNull);
      expect(StaffAdvance.fromJson({'advance_id': 'x', 'amount': 1}).title, 'Advance');
    });
    test('balance', () {
      final b = AdvanceBalance.fromJson(
          {'employee_id': 'e1', 'outstanding': 0, 'collected': 1200, 'open_advances': 0});
      expect(b.owes, isFalse);
      expect(b.settled, isTrue);
      expect(AdvanceBalance.fromJson({'employee_id': 'e', 'outstanding': 0}).settled, isFalse);
    });
    test('history newest first', () {
      final h = newestFirst([
        AdvanceEvent.fromJson({'event_id': '1', 'event': 'GIVEN', 'on_date': '2026-11-02', 'amount': 2000}),
        AdvanceEvent.fromJson({'event_id': '2', 'event': 'RECOVERY', 'on_date': '2026-11-30', 'amount': 500}),
        AdvanceEvent.fromJson({'event_id': '3', 'event': 'GIVEN', 'on_date': '2026-11-18', 'amount': 3000}),
      ]);
      expect(h.map((e) => e.id), ['2', '3', '1']);
    });
  });

  group('wording', () {
    test('run names', () {
      AdvanceEvent ev(Map<String, dynamic> m) =>
          AdvanceEvent.fromJson({'event_id': 'x', 'event': 'RECOVERY', ...m});
      expect(runName(ev({'run_period': '2026-11'})), 'November run');
      expect(runName(ev({'run_period': '2026-11-16/2026-11-22', 'run_from': '2026-11-16', 'run_to': '2026-11-22'})),
          '16 – 22 Nov run');
      expect(runName(ev({'run_period': '2026-11-28/2026-12-04', 'run_from': '2026-11-28', 'run_to': '2026-12-04'})),
          '28 Nov – 4 Dec run');
      expect(eventTitle(ev({'run_period': '2026-11'})), 'Taken back in November run');
    });
    test('runs needed is a count of runs, at least', () {
      expect(runsNeeded(3000, 1000), 3);
      expect(runsNeeded(500, 250), 2);
      expect(runsNeeded(1000, 300), 4);
      expect(runsNeeded(1000, 0), isNull);
      expect(runsNeeded(0, 100), isNull);
    });
    test('days', () {
      expect(shortDay('2026-11-18'), '18 Nov');
      expect(shortDay('2026-11-18', year: true), '18 Nov 2026');
    });
  });
}
