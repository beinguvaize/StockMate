/// An order discount on a bill, spread over its lines.
///
/// On a shop whose prices are before GST (EXCLUSIVE), a discount given on the
/// bill reduces the taxable value, so GST is worked out on what is left. The
/// discount is shared out in proportion to each line's value (quantity x
/// rate), each share rounded to the paisa; the LAST line takes whatever
/// rounding leaves, so the shares add up to the discount exactly.
///
/// The server holds the same rule (sale_order_discount_shares, migration
/// 20270170) and its figure is what the books and GSTR-3B use. This copy is
/// so the checkout, the saved total and the receipt agree with it. The web
/// has the same function (src/lib/orderDiscount.js).
library;

/// Round half away from zero to the paisa, like Postgres ROUND(numeric, 2).
double roundPaisa(double v) {
  final s = v < 0 ? -1 : 1;
  return s * ((v.abs() * 100 + 1e-7).roundToDouble()) / 100;
}

/// [discount] is what is actually given (rounded, never below 0 or above the
/// lines' total); [shares] each line's part, adding up to it exactly.
({double discount, List<double> shares}) orderDiscountShares(
    List<double> lineValues, double discount) {
  final total = lineValues.fold(0.0, (a, b) => a + b);
  final d = roundPaisa(discount).clamp(0.0, roundPaisa(total)).toDouble();
  if (!(d > 0) || !(total > 0)) {
    return (discount: 0.0, shares: List<double>.filled(lineValues.length, 0));
  }
  final last = lineValues.length - 1;
  final shares = <double>[
    for (var i = 0; i < lineValues.length; i++)
      i == last ? 0 : roundPaisa(d * lineValues[i] / total),
  ];
  final others = shares.fold(0.0, (a, b) => a + b);
  shares[last] = roundPaisa(d - others);
  return (discount: d, shares: shares);
}

/// GST on an EXCLUSIVE bill after the order discount: each line's value less
/// its share, at the line's own rate (unrounded, as the server sums it).
double gstAfterOrderDiscount(
    List<double> lineValues, List<double> taxRates, double discount) {
  final s = orderDiscountShares(lineValues, discount);
  var tax = 0.0;
  for (var i = 0; i < lineValues.length; i++) {
    tax += (lineValues[i] - s.shares[i]) * taxRates[i] / 100;
  }
  return tax;
}

/// GST inside an INCLUSIVE bill after the order discount (20270171): each
/// line's value less its share, with the GST taken out at the line's own
/// rate (unrounded, as the server sums it).
double gstInsideAfterOrderDiscount(
    List<double> lineValues, List<double> taxRates, double discount) {
  final s = orderDiscountShares(lineValues, discount);
  var tax = 0.0;
  for (var i = 0; i < lineValues.length; i++) {
    final net = lineValues[i] - s.shares[i];
    final r = taxRates[i];
    if (r > 0) tax += net - net / (1 + r / 100);
  }
  return tax;
}
