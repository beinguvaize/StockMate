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

  String say(List<VanLineResult> r, {int units = 0}) => vanLoadWords(r, units: units, vehicle: 'Van 1');
  const busy = (line: VanLine.busy, text: 'deadlock detected');

  test('all busy: plain words and the code, never the database text', () {
    expect(say([busy]), '1 product did not move: the server was busy. Load it again. (SRV-02)');
    expect(say([busy, busy]), '2 products did not move: the server was busy. Load them again. (SRV-02)');
  });

  test('moved, refused and not confirmed are told apart, each with its reason', () {
    expect(say([(line: VanLine.moved, text: '')], units: 3), 'Loaded 3 units onto Van 1.');
    expect(
        say([
          (line: VanLine.moved, text: ''),
          (line: VanLine.refused, text: 'Rice has 2 at the source and this moves 5'),
          (line: VanLine.unsure, text: 'no answer'),
        ], units: 3),
        'Loaded 3 units onto Van 1. 1 product did not move. (Rice has 2 at the source and this moves 5) '
        '1 product could not be confirmed. Load the same number again: what already moved is not moved twice. (no answer)');
  });
}
