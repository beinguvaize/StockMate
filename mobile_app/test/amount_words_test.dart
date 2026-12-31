// The words under a total say the same rupees and paise as the figure printed
// beside them (toStringAsFixed(2) on the phone's A4 invoice).

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/amount_words.dart';

const _ones = [
  '', 'One', 'Two', 'Three', 'Four', 'Five', 'Six', 'Seven', 'Eight', 'Nine',
  'Ten', 'Eleven', 'Twelve', 'Thirteen', 'Fourteen', 'Fifteen', 'Sixteen',
  'Seventeen', 'Eighteen', 'Nineteen',
];
const _tens = ['', '', 'Twenty', 'Thirty', 'Forty', 'Fifty', 'Sixty', 'Seventy', 'Eighty', 'Ninety'];

String _under100(int n) => n < 20
    ? _ones[n]
    : [_tens[n ~/ 10], _ones[n % 10]].where((w) => w.isNotEmpty).join(' ');

const _rupees = {
  0: 'Zero',
  1: 'One',
  10: 'Ten',
  99: 'Ninety Nine',
  100: 'One Hundred',
  1000: 'One Thousand',
  100000: 'One Lakh',
  10000000: 'One Crore',
};

String _expected(int rupees, int paise) {
  if (rupees == 0 && paise == 0) return 'Zero Rupees Only';
  final tail = paise > 0 ? ' and ${_under100(paise)} Paise' : '';
  return 'Rupees ${_rupees[rupees]}$tail Only';
}

void main() {
  for (final rupees in _rupees.keys) {
    test('every paise value of $rupees rupees', () {
      final wrong = <String>[];
      for (var p = 0; p < 100; p++) {
        final got = amountInWords((rupees * 100 + p) / 100);
        if (got != _expected(rupees, p)) wrong.add('$rupees.$p: $got');
      }
      expect(wrong, isEmpty);
    });
  }

  test('float results read as the figure printed beside them', () {
    for (final v in [0.1 + 0.2, 1.005, 2.675, 10.999, 2.9999999999999996, 99.995, 999.999, 100.00499999]) {
      final parts = v.toStringAsFixed(2).split('.');
      final rupees = int.parse(parts[0]);
      final words = amountInWords(v);
      expect(words, isNot(contains('One Hundred Paise')), reason: '$v');
      if (_rupees.containsKey(rupees)) {
        expect(words, _expected(rupees, int.parse(parts[1])), reason: '$v');
      }
    }
  });
}
