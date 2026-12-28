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
/// the person sees before saving.
///
/// A bill of a shop without GST has no such mark, but its order discount was
/// given all the same: the refund is units x rate less their part by value of
/// it (20270294; the till's rule too). Any other bill keeps the old figure:
/// units x rate. The web has the same function (src/lib/returnRefund.js).
///
/// Told what the server knows of the bill ([KnownBill]; 20270295), the bill's
/// own GST way counts, not the shop's setting today, and a return that brings
/// back the last of the bill closes on what was paid for its goods less the
/// returns before it, so the parts add up to the bill. Only a rounding, up to
/// a rupee: a larger difference is a wrong price and stays, as on the server.
library;

import 'package:mobile_app/core/utils/order_discount.dart';

double _num(dynamic v) => v == null ? 0 : (double.tryParse(v.toString()) ?? 0);

String? _pidOf(Map<String, dynamic> it) =>
    (it['productId'] ?? it['product_id'] ?? it['id'])?.toString();

double _rateOf(Map<String, dynamic> it) =>
    _num(it['rate'] ?? it['price'] ?? it['unitPrice'] ?? it['unit_price']);

/// What the server knows of a bill before a return. [way]: the GST way it was
/// made in; [paid]: what was paid for its goods, null when its lines do not
/// explain its total; [back]: units already returned per product; [returned]:
/// their value.
class KnownBill {
  final String way;
  final double? paid;
  final Map<String, double> back;
  final double returned;
  const KnownBill(this.way, this.paid, [this.back = const {}, this.returned = 0]);

  /// From the row of sale_gst_way and the bill's live returns; null without a way.
  static KnownBill? fromRows(dynamic bill, List<dynamic> returns) {
    final row = bill is List ? (bill.isEmpty ? null : bill.first) : bill;
    if (row is! Map || row['way'] == null) return null;
    final back = <String, double>{};
    var returned = 0.0;
    for (final r in returns.cast<Map>()) {
      returned += _num(r['total_amount']);
      final items = r['items'];
      for (final it in items is List ? items.cast<Map>() : const <Map>[]) {
        final pid = '${it['id'] ?? it['productId'] ?? it['product_id'] ?? ''}';
        back[pid] = (back[pid] ?? 0) + _num(it['quantity']);
      }
    }
    return KnownBill('${row['way']}', row['paid'] == null ? null : _num(row['paid']), back, returned);
  }
}

/// With [lines], is everything on the bill back?
bool _allBack(List<dynamic> billItems, List<ReturnLine> lines, Map<String, double> back) {
  final left = <String, double>{};
  for (final it in billItems) {
    final m = (it as Map).cast<String, dynamic>();
    final pid = _pidOf(m);
    if (pid == null) return false;
    left[pid] = (left[pid] ?? 0) + _num(m['quantity'] ?? m['qty']);
  }
  back.forEach((pid, q) => left[pid] = (left[pid] ?? 0) - q);
  for (final l in lines) {
    left[l.id] = (left[l.id] ?? 0) - l.quantity;
  }
  return lines.isNotEmpty && left.isNotEmpty && left.values.every((q) => q <= 0.0005);
}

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
Map<String, ({double qty, double share, double taxRate})> billProductTerms(
    List<dynamic> items, double discount) {
  final maps = [for (final it in items) (it as Map).cast<String, dynamic>()];
  final values = [for (final m in maps) _num(m['quantity'] ?? m['qty']) * _rateOf(m)];
  final shares = orderDiscountShares(values, discount).shares;
  final out = <String, ({double qty, double share, double taxRate})>{};
  for (var i = 0; i < maps.length; i++) {
    final pid = _pidOf(maps[i]);
    if (pid == null) continue;
    final cur = out[pid];
    out[pid] = (
      qty: (cur?.qty ?? 0) + _num(maps[i]['quantity'] ?? maps[i]['qty']),
      share: (cur?.share ?? 0) + shares[i],
      taxRate: cur?.taxRate ?? _num(maps[i]['taxRate'] ?? maps[i]['tax_rate']),
    );
  }
  return out;
}

/// What [value] of goods goes back at in a shop without GST: less its part of
/// the bill's discount.
double _withoutGst(List<dynamic> billItems, double billDiscount, double value) {
  final goods = billItems.fold(0.0, (a, it) {
    final m = (it as Map).cast<String, dynamic>();
    return a + _num(m['quantity'] ?? m['qty']) * _rateOf(m);
  });
  if (!(goods > 0) || !(billDiscount > 0)) return value;
  final d = roundPaisa(billDiscount);
  return value - (d > goods ? goods : d) * value / goods;
}

/// [billItems] and [billDiscount] are the bill's; [flagged] its
/// gst_after_discount. [lines]: what is going back (id, quantity, rate).
/// With [known], by the bill's own way, and closing on what was paid.
ReturnRefund returnRefund({
  required List<dynamic> billItems,
  required double billDiscount,
  required bool flagged,
  required List<({String id, double quantity, double rate, double taxRate})> lines,
  String? taxMode,
  KnownBill? known,
}) {
  final r = _refundOf(
      billItems: billItems,
      billDiscount: billDiscount,
      flagged: flagged,
      lines: lines,
      taxMode: known?.way ?? taxMode);
  final paid = known?.paid;
  if (paid == null || !_allBack(billItems, r.lines, known!.back)) return r;
  final left = roundPaisa(paid - known.returned);
  final rest = left < 0 ? 0.0 : left;
  // In whole paise: 2.14 - 1.14 in doubles is a hair over the rupee the server allows.
  final apart = ((r.total * 100).round() - (rest * 100).round()).abs();
  return apart <= 100 ? ReturnRefund(rest, r.gst, r.flagged, r.lines) : r;
}

ReturnRefund _refundOf({
  required List<dynamic> billItems,
  required double billDiscount,
  required bool flagged,
  required List<({String id, double quantity, double rate, double taxRate})> lines,
  String? taxMode,
}) {
  final mode = (taxMode ?? 'EXCLUSIVE').toUpperCase();
  final terms = flagged ? billProductTerms(billItems, billDiscount) : const {};
  var net = 0.0, onTop = 0.0, inside = 0.0;
  final out = <ReturnLine>[];
  for (final l in lines) {
    final value = l.quantity * l.rate;
    final t = terms[l.id];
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
    final value = out.fold(0.0, (a, l) => a + l.quantity * l.rate);
    return ReturnRefund(
        roundPaisa(mode == 'NONE' ? _withoutGst(billItems, billDiscount, value) : value),
        0, false, out);
  }
  if (mode == 'NONE') return ReturnRefund(roundPaisa(net), 0, true, out);
  if (mode == 'INCLUSIVE') return ReturnRefund(roundPaisa(net), roundPaisa(inside), true, out);
  final gst = roundPaisa(onTop);
  return ReturnRefund(roundPaisa(roundPaisa(net) + gst), gst, true, out);
}
