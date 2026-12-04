/// How a typed unit price compares with the last one paid.
enum PriceHint { higher, lower, same }

/// Compares at paise, the precision the hint is shown at. The last price is
/// a stored weighted average, so it can differ from what was typed by a
/// fraction of a paisa while printing identically; such prices are the same.
/// Null when either side is missing, so no hint is shown.
PriceHint? priceHintAgainstLast(double? unit, double? last) {
  if (unit == null || last == null || last <= 0) return null;
  final u = (unit * 100).round();
  final l = (last * 100).round();
  if (u == l) return PriceHint.same;
  return u > l ? PriceHint.higher : PriceHint.lower;
}
