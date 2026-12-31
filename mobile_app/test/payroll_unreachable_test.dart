import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/hr/data/pay_run.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show FunctionException, PostgrestException;

// A server stall (gateway 504 / payroll-run 502) is not a refusal: the screen
// says "Couldn't reach the server", the same words as the web.
void main() {
  group('payroll: the server did not answer, or said no', () {
    test('payroll-run 502 read_failed and gateway statuses are unreachable', () {
      expect(
          payrollUnreachable(const FunctionException(status: 502, details: {
            'reason': 'read_failed',
            'message': "Could not read the shop's payroll data: upstream request timeout",
          })),
          isTrue);
      expect(payrollUnreachable(const FunctionException(status: 504, details: 'upstream request timeout')), isTrue);
      expect(payrollUnreachable(TimeoutException('no answer')), isTrue);
      // postgrest-dart reports a gateway's HTTP status as the code.
      expect(payrollUnreachable(const PostgrestException(message: 'upstream request timeout', code: '504')), isTrue);
    });

    test("the server's own refusals stay refusals", () {
      expect(payrollUnreachable(const FunctionException(status: 400, details: {'reason': 'bad_dates', 'message': 'Choose a start and an end date.'})), isFalse);
      expect(payrollUnreachable(const PostgrestException(message: 'permission denied', code: '42501')), isFalse);
    });

    test('the words', () {
      expect(kUnreachableText, "Couldn't reach the server. Nothing was changed. Try again.");
      expect(payrollProblem(const FunctionException(status: 504), 'Could not load employees.'), kUnreachableText);
      expect(
          payrollProblem(const PostgrestException(message: 'permission denied', code: '42501'), 'Could not load employees.'),
          'Could not load employees. (permission denied — (42501))');
    });
  });
}
