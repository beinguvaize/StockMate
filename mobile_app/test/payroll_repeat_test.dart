import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/hr/data/pay_run.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

// 20270224: the save carries the runs its costing saw; the server refuses
// (PT409) only a run saved since. The phone shows the server's words and
// hint, not "May not have saved", and costs again.
void main() {
  const refusal = PostgrestException(
    message: 'Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.',
    code: 'PT409',
    hint: 'The figures have been worked out again with that run counted. Check them, then pay what is still owed.',
  );
  test('a refused repeat is recognised and worded by the server', () {
    expect(isRepeatRefused(refusal), isTrue);
    expect(repeatRefusalText(refusal), '${refusal.message} ${refusal.hint}');
    expect(isRepeatRefused(const PostgrestException(message: 'x', code: '23505')), isFalse);
    expect(isRepeatRefused(Exception('x')), isFalse);
  });

  Map<String, dynamic> answer([Object? seen]) => {
        'period': '2026-11',
        'run': {'from': '2026-11-01', 'to': '2026-11-30', 'items': [], 'held': [], 'totalBase': 0, 'totalNet': 0},
        'already_paid_runs': [],
        'must_confirm_already_paid': false,
        if (seen != null) 'seen_run_ids': seen,
      };

  test('the runs the costing saw are read from payroll-run', () {
    expect(PayRun.fromJson(answer(['r1', 'r2'])).seenRunIds, ['r1', 'r2']);
    // An older payroll-run gives no list: nothing is sent, no check.
    expect(PayRun.fromJson(answer()).seenRunIds, isNull);
  });

  test('both pay screens send the list with the save', () {
    for (final path in [
      'lib/features/hr/presentation/run_payroll_screen.dart',
      'lib/features/hr/presentation/hr_screen.dart',
    ]) {
      final src = File(path).readAsStringSync();
      expect(src.contains('seenRunIds: run.seenRunIds'), isTrue, reason: path);
      expect(src.contains('acknowledgedRepeat'), isFalse, reason: path);
    }
    expect(File('lib/features/hr/data/pay_run.dart').readAsStringSync()
        .contains("if (seenRunIds != null) 'p_options': {'seen_run_ids': seenRunIds}"), isTrue);
  });
}
