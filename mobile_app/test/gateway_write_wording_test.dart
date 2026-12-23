import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// A direct (not queued) write that got a bare gateway answer may have
// committed behind the gateway: the screen must not say it failed.
void main() {
  test('a bare 504 / 502 body reads "may have gone through"', () {
    for (final code in ['504', '502', '503']) {
      // postgrest-dart: a non-JSON body becomes code = the HTTP status.
      final e = PostgrestException(message: 'upstream request timeout', code: code);
      expect(isUnclearFailure(e), isTrue, reason: code);
      expect(writeFailureText(e, where: 'the purchase list'),
          'May have gone through. Check the purchase list before trying again.');
    }
  });

  test('a refusal is still the server reason', () {
    final e = PostgrestException(message: 'Amount must be more than 0', code: 'P0001');
    expect(isUnclearFailure(e), isFalse);
    expect(writeFailureText(e), contains('Amount must be more than 0'));
  });

  test('the direct-write screens no longer call every failure a failure', () {
    final checks = {
      'lib/features/purchases/presentation/purchases_screen.dart': [
        "'Could not save: \${e.message}'",
        "'Could not save. Check your internet and try again.'",
        "'Create failed: \$e'",
      ],
      'lib/features/inventory/presentation/inventory_screen.dart': ["'Could not delete. \$e'"],
      'lib/features/invoices/presentation/invoice_detail_screen.dart': [
        "'IRN enqueue failed: \$e'",
        "'Convert failed: \$e'",
        "'Failed to record payment: \$e'",
      ],
    };
    checks.forEach((path, gone) {
      final src = File(path).readAsStringSync();
      for (final g in gone) {
        expect(src.contains(g), isFalse, reason: '$path still has $g');
      }
      expect(src.contains('isUnclearFailure(e)'), isTrue, reason: path);
    });
  });
}
