import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/logistics/data/van_load_words.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

void main() {
  const deadlock = PostgrestException(message: 'deadlock detected', code: '40P01');

  test('a deadlock is the server being busy; a broken connection is not', () {
    expect(refusedBusy(deadlock), true);
    expect(refusedBusy(const PostgrestException(message: 'x', code: '57014')), true);
    expect(refusedBusy(const PostgrestException(message: 'x', code: 'PGRST001')), false);
    expect(refusedBusy(const PostgrestException(message: 'NEGATIVE_STOCK_BLOCKED', code: '23514')), false);
    expect(refusedBusy(Exception('Connection closed')), false);
  });

  test('all busy: plain words and the code, never the database text', () {
    final one = vanLoadFailureWords([(clean: true, text: 'Deduct P1: $deadlock')]);
    expect(one, '1 product did not move: the server was busy. Load it again. (SRV-02)');
    expect(vanLoadFailureWords([(clean: true, text: 'a'), (clean: true, text: 'b')]),
        '2 products did not move: the server was busy. Load them again. (SRV-02)');
  });

  test('one that is not sure keeps the careful words and its own reason', () {
    expect(vanLoadFailureWords([(clean: true, text: 'busy one'), (clean: false, text: 'Add P2: no answer')]),
        '2 products may not have moved. Check the van stock before loading again. (Add P2: no answer)');
  });
}
