import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/logistics/presentation/delivery_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

void main() {
  group('ending a trip: what the driver reads when it fails', () {
    test('a server refusal (P0001) is the bare server sentence', () {
      const e = PostgrestException(message: 'This trip is already ended (route R1). It cannot be ended again.', code: 'P0001');
      expect(completeRouteFailureText(e), 'This trip is already ended (route R1). It cannot be ended again.');
    });
    test('the over-return refusal names the item, nothing else', () {
      const e = PostgrestException(message: 'More is being returned than the van holds: Rice 5kg (returning 4, the van has 2)', code: 'P0001');
      expect(completeRouteFailureText(e), startsWith('More is being returned'));
      expect(completeRouteFailureText(e), isNot(contains('May not have closed')));
    });
    test('a transport failure keeps "may not have closed"', () {
      expect(completeRouteFailureText(Exception('SocketException: Failed host lookup')), startsWith('May not have closed.'));
    });
    test('another database error keeps "may not have closed"', () {
      const e = PostgrestException(message: 'canceling statement due to statement timeout', code: '57014');
      expect(completeRouteFailureText(e), startsWith('May not have closed.'));
    });
  });
}
