/// The refund for a return from a bill, as the server will record it.
///
/// A bill made by the "GST after the order discount" rule (sales.
/// gst_after_discount, migrations 20270170 / 20270171) charged each line its
/// share of the order discount less, and GST on what was left. A return of
/// some of its units gives back what the customer paid for them:
///
///   share     the product's part of the discount per unit sold x units back
///   net       units x rate - share
///   EXCLUSIVE refund = net + GST on net   (prices were before GST)
///   INCLUSIVE refund = net                (prices already held GST)
///
/// The server works the same figure out from the lines it records
/// (sales_return_refund_total) and that is the one stored; this copy is what
/// the person sees before saving. Any other bill keeps the old figure:
/// units x rate. The web has the same function (src/lib/returnRefund.js).
library;

import 'package:mobile_app/core/utils/order_discount.dart';

double _num(dynamic v) => v == null ? 0 : (double.tryParse(v.toString()) ?? 0);

String? _pidOf(Map<String, dynamic> it) =>
    (it['productId'] ?? it['product_id'] ?? it['id'])?.toString();

double _rateOf(Map<String, dynamic> it) =>
    _num(it['rate'] ?? it['price'] ?? it['unitPrice'] ?? it['unit_price']);

class ReturnLine {
  final String id;
  final double quantity;
  final double rate;
  final double taxRate;
  final double share;
  const ReturnLine(this.id, this.quantity, this.rate, this.taxRate, this.share);
}

class ReturnRefund {
  final double total;
  final double gst;
  final bool flagged;
  final List<ReturnLine> lines;
  const ReturnRefund(this.total, this.gst, this.flagged, this.lines);
  double get shareTotal => lines.fold(0.0, (a, l) => a + l.share);
}

/// Per product on the bill: GST rate (its first line's), units sold, and its
/// part of the order discount.
typedef BillTerms = ({double qty, double share, double taxRate});

Map<String, BillTerms> billProductTerms(List<dynamic> items, double discount) =>
    _terms(items, discount, (pid, rate, price) => pid);

/// The same for each GST rate and price a product was sold at, in bill order
/// (one product can be on two lines).
typedef _TermsKey = (String, double, double);

Map<_TermsKey, BillTerms> _billRateTerms(List<dynamic> items, double discount) =>
    _terms(items, discount, (pid, rate, price) => (pid, rate, price));

Map<K, BillTerms> _terms<K>(
    List<dynamic> items, double discount, K Function(String pid, double rate, double price) keyOf) {
  final maps = [for (final it in items) (it as Map).cast<String, dynamic>()];
  final values = [for (final m in maps) _num(m['quantity'] ?? m['qty']) * _rateOf(m)];
  final shares = orderDiscountShares(values, discount).shares;
  final out = <K, BillTerms>{};
  for (var i = 0; i < maps.length; i++) {
    final pid = _pidOf(maps[i]);
    if (pid == null) continue;
    final rate = _num(maps[i]['taxRate'] ?? maps[i]['tax_rate']);
    final key = keyOf(pid, rate, _rateOf(maps[i]));
    final cur = out[key];
    out[key] = (
      qty: (cur?.qty ?? 0) + _num(maps[i]['quantity'] ?? maps[i]['qty']),
      share: (cur?.share ?? 0) + shares[i],
      taxRate: cur?.taxRate ?? rate,
    );
  }
  return out;
}

/// [billItems] and [billDiscount] are the bill's; [flagged] its
/// gst_after_discount. [lines]: what is going back (id, quantity, rate).
ReturnRefund returnRefund({
  required List<dynamic> billItems,
  required double billDiscount,
  required bool flagged,
  required List<({String id, double quantity, double rate, double taxRate})> lines,
  String? taxMode,
}) {
  final mode = (taxMode ?? 'EXCLUSIVE').toUpperCase();
  final terms = flagged ? billProductTerms(billItems, billDiscount) : const <String, BillTerms>{};
  final byRate = flagged ? _billRateTerms(billItems, billDiscount) : const <_TermsKey, BillTerms>{};
  final used = <_TermsKey, double>{};
  // The terms one line takes (sales_return_line_terms, 20270253): those of the
  // price, then the GST rate it says while they have the units; else the first,
  // in bill order, that have them; else the product's. Units returned earlier are the
  // server's to count.
  BillTerms? termsFor(({String id, double quantity, double rate, double taxRate}) l) {
    final keys = [for (final k in byRate.keys) if (k.$1 == l.id) k];
    if (keys.length < 2 || l.quantity <= 0) return terms[l.id];
    final fits = [
      for (final k in keys)
        if (byRate[k]!.qty - (used[k] ?? 0) >= l.quantity - 0.0005) k
    ];
    if (fits.isEmpty) return terms[l.id];
    // The server's limit is 0.00501 in exact decimals. Here 10.00501 - 10 comes out a
    // hair above it, so the difference is rounded to a billionth of a rupee first.
    bool near(_TermsKey k) => ((k.$3 - l.rate).abs() * 1e9).round() <= 5010000;
    final own = [
      ...fits.where((k) => near(k) && k.$2 == l.taxRate),
      ...fits.where(near),
      ...fits.where((k) => k.$2 == l.taxRate),
      ...fits,
    ].first;
    used[own] = (used[own] ?? 0) + l.quantity;
    return byRate[own];
  }
  var net = 0.0, onTop = 0.0, inside = 0.0;
  final out = <ReturnLine>[];
  for (final l in lines) {
    final value = l.quantity * l.rate;
    final t = termsFor(l);
    final taxRate = t != null ? t.taxRate : l.taxRate;
    var share = 0.0;
    if (t != null && t.qty > 0 && t.share > 0) {
      share = roundPaisa(l.quantity * t.share / t.qty);
      if (share > value) share = value;
    }
    final lineNet = value - share;
    net += lineNet;
    if (taxRate > 0) {
      onTop += lineNet * taxRate / 100;
      inside += lineNet - lineNet / (1 + taxRate / 100);
    }
    out.add(ReturnLine(l.id, l.quantity, l.rate, taxRate, share));
  }
  if (!flagged) {
    return ReturnRefund(
        roundPaisa(out.fold(0.0, (a, l) => a + l.quantity * l.rate)), 0, false, out);
  }
  if (mode == 'NONE') return ReturnRefund(roundPaisa(net), 0, true, out);
  if (mode == 'INCLUSIVE') return ReturnRefund(roundPaisa(net), roundPaisa(inside), true, out);
  final gst = roundPaisa(onTop);
  return ReturnRefund(roundPaisa(roundPaisa(net) + gst), gst, true, out);
}
