// Google Play: a server's raw plan refusal is shown or shared without the
// sentence that asks for an upgrade. The diagnostics screen must take its
// words from syncErrorText, both for the card and for the export.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/update/distribution.dart';
import 'package:mobile_app/features/logistics/presentation/delivery_screen.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

const _refusal = 'PLAN_BILL_LIMIT: This shop has made 50 of its 50 bills on the Free plan. '
    'Upgrade the plan to make more bills this month.';

void main() {
  tearDown(() => debugDistribution = null);

  test('the screen uses it in both places', () {
    final src = File('lib/features/settings/presentation/sync_diagnostics_screen.dart').readAsStringSync();
    expect(src, contains("'last_error': syncErrorText(j.lastError)"));
    expect(src, contains('? syncErrorText(j.lastError)!.trim()'));
  });

  for (final d in Distribution.values) {
    final play = d == Distribution.play;
    test('${d.name}: the sentence taken from a refusal', () {
      debugDistribution = d;
      const e = PostgrestException(message: _refusal, code: 'P0001');
      for (final said in [serverReason(e), completeRouteFailureText(e)]) {
        expect(said, contains('50 of its 50 bills'));
        expect(said.contains('Upgrade'), !play);
      }
    });

    test('${d.name}: the unsent changes screen and its export', () {
      debugDistribution = d;
      final said = syncErrorText(_refusal)!;
      expect(said, contains('50 of its 50 bills'));
      expect(said.contains('Upgrade'), !play);
      expect(syncErrorText(null), isNull);
    });
  }
}
