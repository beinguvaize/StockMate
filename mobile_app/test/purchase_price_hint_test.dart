// The "higher / lower than last" line under a purchase line's unit price.
// Typing the last price itself used to read "Lower than last".
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/purchases/data/price_hint.dart';

void main() {
  test('the same price is neither higher nor lower', () {
    expect(priceHintAgainstLast(40, 40), PriceHint.same);
  });

  test('a last price that only differs below a paisa is the same price', () {
    // The stored cost is a weighted average; 40.004 prints as 40.00.
    expect(priceHintAgainstLast(40, 40.004), PriceHint.same);
    expect(priceHintAgainstLast(40, 39.996), PriceHint.same);
  });

  test('higher and lower by a paisa or more', () {
    expect(priceHintAgainstLast(40.01, 40), PriceHint.higher);
    expect(priceHintAgainstLast(39.99, 40), PriceHint.lower);
  });

  test('no hint without a typed price or a last price', () {
    expect(priceHintAgainstLast(null, 40), isNull);
    expect(priceHintAgainstLast(40, null), isNull);
    expect(priceHintAgainstLast(40, 0), isNull);
  });
}
