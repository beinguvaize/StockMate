import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/hr/data/pay_run.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

// 20270224: the server refuses a repeat (PT409) unless confirmed. The phone
// shows the server's words and hint, not "May not have saved".
void main() {
  const refusal = PostgrestException(
    message: 'Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.',
    code: 'PT409',
    hint: 'Open the pay run again to see what is still owed. To pay these dates again anyway, confirm the repeat and press again.',
  );
  test('a refused repeat is recognised and worded by the server', () {
    expect(isRepeatRefused(refusal), isTrue);
    expect(repeatRefusalText(refusal), '${refusal.message} ${refusal.hint}');
    expect(isRepeatRefused(const PostgrestException(message: 'x', code: '23505')), isFalse);
    expect(isRepeatRefused(Exception('x')), isFalse);
  });
}
