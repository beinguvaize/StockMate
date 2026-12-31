// Local (non-web-rendered) POS receipt PDF builder.
//
// This is the fallback used by every print/share entry point whenever the
// pixel-perfect web render (WebPrintService) fails or times out. Shared so
// checkout (add_sale_screen) and the invoice/sale detail screen produce an
// identical fallback slip instead of each hand-rolling their own.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:mobile_app/core/print/bill_settings.dart';
import 'package:mobile_app/core/utils/order_discount.dart';
import 'package:mobile_app/core/utils/units.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

class PdfLineItem {
  final String name;
  final String sku;
  final String unit;
  final double qty;
  final double price;
  final double taxRate;
  PdfLineItem({
    required this.name,
    this.sku = '',
    this.unit = 'PCS',
    required this.qty,
    required this.price,
    this.taxRate = 0,
  });
  double get lineTotal => qty * price;
  double get taxAmount => lineTotal * taxRate / 100;

  /// The quantity as it prints on the slip, and with its unit on the A4.
  String get qtyText => formatPrintQty(qty);
  String get qtyWithUnit => '$qtyText $unit'.trim();
}

List<PdfLineItem> parsePdfItems(Invoice invoice) {
  final raw = invoice.items;
  if (raw == null || raw.isEmpty) return [];
  return raw.map((item) {
    final m = item as Map<String, dynamic>? ?? {};

    final baseQty = double.tryParse((m['quantity'] ?? m['qty'])?.toString() ?? '1') ?? 1;
    // Web saves `rate`; old sales saved `price`. Also fall back to unitPrice/sellingPrice.
    final basePrice = double.tryParse(
          (m['rate'] ?? m['price'] ?? m['unitPrice'] ?? m['unit_price'] ?? m['sellingPrice'])
              ?.toString() ?? '0',
        ) ??
        0.0;

    // A line sold by the packet carries a snapshot of that view. Print what the
    // customer actually bought — "2 PACK @ 30" — rather than the base units the
    // line is stored in, which read as "0.5 KG @ 120" and look like a different
    // sale. Falls back to base whenever the snapshot is absent, so older sales
    // and non-packet goods are unaffected.
    final sellUnitName = m['sellUnitName']?.toString();
    final sellQty = double.tryParse(m['sellQty']?.toString() ?? '');
    final sellUnitPrice = double.tryParse(m['sellUnitPrice']?.toString() ?? '');
    final usePack = sellUnitName != null && sellUnitName.isNotEmpty &&
        sellQty != null && sellQty > 0 && sellUnitPrice != null && sellUnitPrice > 0;

    return PdfLineItem(
      name: m['name']?.toString() ?? m['productName']?.toString() ?? m['product_name']?.toString() ?? 'Item',
      sku: m['sku']?.toString() ?? '',
      unit: usePack ? sellUnitName : (m['unit']?.toString() ?? 'PCS'),
      // Was int.tryParse(...) ?? 1 — a stored 0.25 failed the parse and fell
      // back to 1, so lineTotal (qty * price) printed 4x the real amount on
      // the customer's receipt.
      qty: usePack ? sellQty : baseQty,
      price: usePack ? sellUnitPrice : basePrice,
      taxRate: double.tryParse(m['taxRate']?.toString() ?? '0') ?? 0.0,
    );
  }).toList();
}

/// The clock time a bill was rung up, or '' when there is none.
///
/// invoiceDate is date-only, so the receipt could only ever say which day. Two
/// bills to the same customer on one day were indistinguishable on paper --
/// which is exactly when a customer queries one.
///
/// Returns '' rather than a dash: the caller joins date and time and drops
/// empties, so a bill without a timestamp prints the date alone.
///
/// toLocal() matters. A timestamp from Supabase is UTC, and printing its raw
/// hour would put a Kerala shop's 2:57 pm bill at 9:27 am.
String fmtReceiptTime(DateTime? ts) {
  if (ts == null) return '';
  final d = ts.toLocal();
  final h24 = d.hour;
  final h = h24 % 12 == 0 ? 12 : h24 % 12;
  final min = d.minute.toString().padLeft(2, '0');
  return '$h:$min ${h24 < 12 ? 'am' : 'pm'}';
}

String fmtReceiptDate(String? iso) {
  if (iso == null) return '—';
  try {
    final d = DateTime.parse(iso);
    const m = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
    ];
    return '${d.day} ${m[d.month - 1]} ${d.year}';
  } catch (_) {
    return iso;
  }
}

String fmtReceiptAmount(double v) => v.toStringAsFixed(2);

/// The money block of a receipt: Subtotal + Tax - Discount + Adjustment = Total.
///
/// [taxMode] is the shop's business_profile.tax_mode:
///   NONE       no tax split; the lines are the price.
///   INCLUSIVE  the line already contains tax: taxable = line / (1 + r),
///              tax = line - taxable. Subtotal is the taxable value.
///   EXCLUSIVE  (default) tax sits on top of the line.
///
/// The Total is ALWAYS the recorded total: a slip never prints a figure the
/// books do not hold. When the rows do not add up to it (sales recorded before
/// EXCLUSIVE totals carried their tax, delivery fees, rounding) the difference
/// is shown as an explicit signed [adjustment] line, never folded into a
/// made-up total or due. Only with no recorded total (<= 0) is it computed.
class ReceiptTotals {
  final double subtotal;
  final double tax;
  final double discount;
  final double adjustment;
  final double total;

  /// What the recorded total holds beyond the lines, their GST and the
  /// discount, worked out before any rounding: a delivery fee comes out to the
  /// paisa. [adjustment] is the same gap between the rounded rows.
  final double extra;

  /// [tax] by GST rate, lowest rate first; the parts add up to [tax].
  final List<({double rate, double tax})> byRate;
  const ReceiptTotals(this.subtotal, this.tax, this.discount, this.adjustment, this.total,
      {this.extra = 0, this.byRate = const []});

  static double _r2(double v) => (v * 100).round() / 100;

  /// [gstAfterDiscount] is the bill's own sales.gst_after_discount; null when
  /// the row at hand does not say.
  factory ReceiptTotals.compute(
    List<PdfLineItem> items, {
    String? taxMode,
    double recordedTotal = 0,
    double discount = 0,
    bool? gstAfterDiscount,
  }) {
    final mode = (taxMode ?? 'EXCLUSIVE').toUpperCase();
    double sub = 0, tax = 0;
    final rateTax = <double, double>{};
    void addTax(double rate, double t) {
      tax += t;
      if (rate > 0) rateTax[rate] = (rateTax[rate] ?? 0) + t;
    }

    for (final it in items) {
      final line = it.lineTotal;
      if (mode == 'NONE') {
        sub += line;
      } else if (mode == 'INCLUSIVE') {
        final taxable = line / (1 + it.taxRate / 100);
        sub += taxable;
        addTax(it.taxRate, line - taxable);
      } else {
        sub += line;
        addTax(it.taxRate, line * it.taxRate / 100);
      }
    }
    final disc = _r2(discount < 0 ? 0 : discount);
    var exact = sub + tax - disc;
    sub = _r2(sub);
    tax = _r2(tax);
    // EXCLUSIVE bills made since 20270170 work GST out after the order
    // discount, and the bill says so. Only a row that does not say is judged
    // by its recorded total: when that is the after-discount figure, that is
    // the GST shown. A total also holds fees and rounding, so it is never
    // asked when the bill's own word is there.
    if (mode != 'NONE' && mode != 'INCLUSIVE' && disc > 0 && gstAfterDiscount != false) {
      final raw = gstAfterOrderDiscount(
          [for (final it in items) it.lineTotal], [for (final it in items) it.taxRate], disc);
      final after = _r2(raw);
      if (gstAfterDiscount == true ||
          (recordedTotal > 0 && (_r2(recordedTotal) - _r2(sub + after - disc)).abs() <= 0.011)) {
        exact += raw - items.fold(0.0, (s, it) => s + it.taxAmount);
        tax = after;
      }
    }
    // INCLUSIVE bills made by the rule (20270171): GST is taken out of each
    // line less its share of the discount. Only when the bill says so; an
    // older INCLUSIVE bill prints the GST it was booked with.
    if (mode == 'INCLUSIVE' && gstAfterDiscount == true && disc > 0) {
      final lines = items.fold(0.0, (s, it) => s + it.lineTotal);
      final inside = _r2(gstInsideAfterOrderDiscount(
          [for (final it in items) it.lineTotal], [for (final it in items) it.taxRate], disc));
      tax = inside;
      sub = _r2(lines - inside);
    }
    // A bill discount is shared over the lines by value, so it takes the same
    // part off every rate's tax.
    final byRate = splitByWeight(tax, rateTax);
    final expected = _r2(sub + tax - disc);
    if (recordedTotal <= 0) return ReceiptTotals(sub, tax, disc, 0, expected, byRate: byRate);
    final total = _r2(recordedTotal);
    final gap = _r2(total - expected);
    return ReceiptTotals(sub, tax, disc, gap.abs() <= 0.01 ? 0 : gap, total,
        extra: roundPaisa(total - exact), byRate: byRate);
  }
}

/// [amount] shared out by each rate's weight, to the paisa, lowest rate first.
/// The last rate takes the rounding, so the parts add up to [amount].
List<({double rate, double tax})> splitByWeight(double amount, Map<double, double> weights) {
  final rates = weights.keys.where((r) => weights[r]! > 0).toList()..sort();
  final whole = rates.fold(0.0, (s, r) => s + weights[r]!);
  if (whole <= 0) return const [];
  var left = amount;
  return [
    for (final r in rates)
      () {
        final part = r == rates.last ? roundPaisa(left) : roundPaisa(amount * weights[r]! / whole);
        left -= part;
        return (rate: r, tax: part);
      }(),
  ];
}

/// '9' for 9.0, '2.5' for 2.5, '0.125' for 0.125.
String fmtRate(double v) =>
    v.toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '');

/// The rows between the item list and the Total: [label, value] pairs.
/// Subtotal + tax - Discount + Adjustment = Total, always: a row the shop
/// switched off is folded into the Subtotal, as on the web receipt.
List<List<String>> receiptSummaryRows(ReceiptTotals t, {BillSettings settings = const BillSettings()}) {
  final showTax = settings.on('show_tax_breakdown');
  final showDiscount = settings.on('show_discount');
  final sub = t.subtotal + (showTax ? 0 : t.tax) - (showDiscount ? 0 : t.discount);
  final rows = <List<String>>[
    [settings.label('subtotal', 'Subtotal'), 'Rs.${fmtReceiptAmount(sub)}'],
  ];
  // One pair per rate. A single percentage over a bill with mixed rates was a
  // rate that does not exist ("CGST (1.9%)").
  if (showTax && t.tax > 0) {
    for (final r in t.byRate) {
      // SGST is the remainder, so the two halves always add to the tax.
      final cgst = (r.tax * 50).round() / 100;
      final pct = fmtRate(r.rate / 2);
      rows.add(['CGST ($pct%)', 'Rs.${fmtReceiptAmount(cgst)}']);
      rows.add(['SGST ($pct%)', 'Rs.${fmtReceiptAmount(r.tax - cgst)}']);
    }
  }
  if (showDiscount && t.discount > 0.001) rows.add(['Discount', '-Rs.${fmtReceiptAmount(t.discount)}']);
  if (t.adjustment.abs() > 0.001) {
    rows.add(['Adjustment', '${t.adjustment < 0 ? '-' : ''}Rs.${fmtReceiptAmount(t.adjustment.abs())}']);
  }
  return rows;
}

/// One row per GST rate for the A4 tax summary. The invoice's own taxable,
/// CGST and SGST are shared over the rates, so the rows add up to them.
List<({double rate, double taxable, double cgst, double sgst})> taxSummaryByRate(
  List<PdfLineItem> items, {
  required double taxable,
  required double cgst,
  required double sgst,
  String? taxMode,
}) {
  final inclusive = (taxMode ?? '').toUpperCase() == 'INCLUSIVE';
  final base = <double, double>{};
  final tax = <double, double>{};
  for (final it in items) {
    final net = inclusive ? it.lineTotal / (1 + it.taxRate / 100) : it.lineTotal;
    base[it.taxRate] = (base[it.taxRate] ?? 0) + net;
    tax[it.taxRate] = (tax[it.taxRate] ?? 0) + net * it.taxRate / 100;
  }
  double of(List<({double rate, double tax})> parts, double rate) =>
      parts.where((p) => p.rate == rate).fold(0.0, (s, p) => s + p.tax);
  final c = splitByWeight(cgst, tax), s = splitByWeight(sgst, tax);
  return [
    for (final b in splitByWeight(taxable, base))
      (rate: b.rate, taxable: b.tax, cgst: of(c, b.rate), sgst: of(s, b.rate)),
  ];
}

/// One row of the A4 items table: #, description, HSN, qty, rate, taxable,
/// GST%, CGST, SGST, amount. The GST is found the shop's way, as the web
/// invoice does: added to the line (EXCLUSIVE), taken out of it (INCLUSIVE),
/// or none at all (NONE). Taxable + CGST + SGST = amount, to the paisa.
List<String> a4ItemCells(int number, PdfLineItem it, String? taxMode) {
  final mode = (taxMode ?? 'EXCLUSIVE').toUpperCase();
  final line = roundPaisa(it.lineTotal);
  final tax = switch (mode) {
    'NONE' => 0.0,
    'INCLUSIVE' => roundPaisa(it.lineTotal - it.lineTotal / (1 + it.taxRate / 100)),
    _ => roundPaisa(it.taxAmount),
  };
  final taxable = mode == 'INCLUSIVE' ? line - tax : line;
  // SGST is the remainder, so the two halves always add to the tax.
  final cgst = (tax * 50).round() / 100;
  return [
    '$number',
    it.name,
    it.sku.isEmpty ? '---' : it.sku,
    it.qtyWithUnit,
    fmtReceiptAmount(it.price),
    fmtReceiptAmount(taxable),
    mode == 'NONE' ? '---' : '${fmtRate(it.taxRate)}%',
    fmtReceiptAmount(cgst),
    fmtReceiptAmount(tax - cgst),
    fmtReceiptAmount(taxable + tax),
  ];
}

/// The A4's TOTAL row for taxable, CGST, SGST and amount: what the [rows] above
/// it print, added up.
({String taxable, String cgst, String sgst, String amount}) a4ColumnTotals(List<List<String>> rows) {
  String sum(int c) => fmtReceiptAmount(roundPaisa(rows.fold(0.0, (s, r) => s + double.parse(r[c]))));
  return (taxable: sum(5), cgst: sum(7), sgst: sum(8), amount: sum(9));
}

/// The most the A4 calls "Round Off". A total rounded to the rupee is at most
/// 0.50 away, and the lines' own paise come on top. More may be a small bill's
/// GST.
bool isRoundOff(double amount) => amount.abs() < 0.605;

/// What stands between a sum on the A4 and the recorded total, named: null when
/// they agree. Rounding apart, the phone does not know what it is (the bill's
/// discount or fee could not be read, or the shop changed its GST mode since),
/// so the name claims nothing. [known]: the bill's own rows; an amount that is
/// one of them takes its name.
({String name, double amount})? a4Difference(double sum, double recordedTotal,
    {List<List<String>> known = const []}) {
  final amount = roundPaisa(recordedTotal - sum);
  if (amount.abs() < 0.005) return null;
  for (final r in known) {
    if ((double.parse(r[9]) - amount).abs() < 0.025) return (name: r[1], amount: amount);
  }
  final name = isRoundOff(amount)
      ? 'Round Off'
      : amount > 0
          ? 'Other charges'
          : 'Discount / other charges';
  return (name: name, amount: amount);
}

/// The lines above GRAND TOTAL beside it. With the GST the invoice recorded,
/// that; else the rows' own, so the two never print different sums. Either way
/// the lines add up to [recordedTotal], a delivery fee by its name.
///
/// Empty when the rows do not lead to the total: the table has said what is
/// between them, and figures worked out from such rows are not repeated here.
List<({String name, double amount})> a4SideRows(List<List<String>> rows, List<List<String>> billRows,
    {required double subtotal, required double cgst, required double sgst, required double igst, required double recordedTotal}) {
  if (cgst + sgst + igst <= 0) {
    final t = a4ColumnTotals(rows);
    if (!isRoundOff(recordedTotal - double.parse(t.amount))) return const [];
    // The rows after the discount: a fee, rounding.
    final apart = billRows.where((r) => r[1] != 'Discount').fold(0.0, (s, r) => s + double.parse(r[9]));
    subtotal = roundPaisa(double.parse(t.taxable) - apart);
    cgst = double.parse(t.cgst);
    sgst = double.parse(t.sgst);
  }
  return [
    (name: 'Subtotal', amount: subtotal),
    if (cgst > 0) (name: 'CGST', amount: cgst),
    if (sgst > 0) (name: 'SGST', amount: sgst),
    if (igst > 0) (name: 'IGST', amount: igst),
    ?a4Difference(subtotal + cgst + sgst + igst, recordedTotal, known: billRows),
  ];
}

/// The A4 items table. Its last [keep] rows stay on one page, so a page never
/// opens with the column names and TOTAL alone.
class A4ItemsTable extends pw.Table {
  final int keep;
  A4ItemsTable({required this.keep, super.children, super.border, super.columnWidths});

  @override
  void layout(pw.Context context, pw.BoxConstraints constraints, {bool parentUsesSize = false}) {
    super.layout(context, constraints, parentUsesSize: parentUsesSize);
    final at = saveContext() as pw.TableContext;
    final from = children.length - keep;
    // All of them fit here, or none is here, or there is nothing else to leave
    // on this page (rows taller than a page split as they must).
    if (at.lastLine == children.length || at.lastLine <= from || from <= math.max(at.firstLine, 1)) return;
    var height = 0.0;
    for (final (i, row) in children.indexed) {
      if (i >= from) break;
      if (i < at.firstLine && !row.repeat) continue;
      height += row.children.fold(0.0, (h, c) => math.max(h, c.box!.height));
    }
    super.layout(context, constraints.copyWith(maxHeight: height + 0.01), parentUsesSize: parentUsesSize);
  }
}

/// What the bill holds besides its lines, as rows of the A4 items table in
/// [a4ItemCells]' columns, so the lines and these rows add up to TOTAL.
///
/// Discount: its GST is what the discount took off the lines' GST: a share on a
/// bill made by the GST-after-discount rule, none on an older one.
/// The rest: a delivery's fee, which the bill keeps only inside its total, so
/// it is the total less everything else, as on the web. On another discounted
/// bill the rest prints as the web names it. When the rest may be GST instead it
/// is "Other charges", which claims nothing. An ordinary bill gets no row.
/// Print only: [recordedTotal] is never changed.
List<List<String>> a4BillRows(List<PdfLineItem> items, String? taxMode,
    {required double discount,
    required bool? gstAfterDiscount,
    required bool delivery,
    required double recordedTotal}) {
  final discounted = discount >= 0.005;
  if (items.isEmpty || !(discounted || delivery)) return const [];
  final t = ReceiptTotals.compute(items,
      taxMode: taxMode, recordedTotal: recordedTotal, discount: discount, gstAfterDiscount: gstAfterDiscount);
  double column(int c) => items.fold(0.0, (s, it) => s + double.parse(a4ItemCells(1, it, taxMode)[c]));
  String cell(double v) => fmtReceiptAmount(v.abs() < 0.005 ? 0 : v);
  List<String> row(String name, double amount, double tax) {
    final cgst = (tax * 50).round() / 100;
    return ['', name, '', '', '', cell(amount - tax), '', cell(cgst), cell(tax - cgst), cell(amount)];
  }

  // The lines' own rounding (a paisa or two) goes into the discount when there
  // is one, else into the fee, so the sum is exact.
  final over = roundPaisa(t.total - column(9));
  final rest = !discounted ? over : (t.extra.abs() <= 0.011 ? 0.0 : t.extra);
  // The rows go by the shop's tax mode of today; the bill does not keep its
  // own. One made with GST on top, before the shop changed, leaves that GST in
  // the remainder, so a remainder large enough to hold it is not called a fee.
  // Nor is it when a bill with GST on top does not say which rule its GST
  // followed.
  final mode = (taxMode ?? 'EXCLUSIVE').toUpperCase();
  final onTop = gstAfterOrderDiscount([for (final it in items) it.lineTotal],
      [for (final it in items) it.taxRate], discounted ? discount : 0);
  final unsure = onTop > 0 &&
      (mode == 'NONE' || mode == 'INCLUSIVE'
          ? rest >= onTop - 0.05
          : discounted && gstAfterDiscount == null);
  return [
    if (discounted) row('Discount', roundPaisa(over - rest), roundPaisa(t.tax - column(7) - column(8))),
    if (discounted ? rest != 0 : rest > 0.05)
      row(
          unsure
              ? 'Other charges'
              : delivery && rest > 0
                  ? 'Delivery fee'
                  : isRoundOff(rest)
                      ? 'Round Off'
                      : 'Other charges',
          rest,
          0),
  ];
}

/// The number on the slip and in its barcode: the invoice number, or the last
/// part of a sale's id, as the web receipt prints it.
String receiptNumber(Invoice invoice) {
  final n = invoice.invoiceNumber?.trim() ?? '';
  return n.isNotEmpty ? n : invoice.id.split('-').last;
}

/// The slip's title. The shop's own when it typed one; otherwise the words
/// this slip has always used.
String receiptTitle(Invoice invoice, BusinessProfile? biz) =>
    biz?.billSettings.billTitle ??
    ((biz?.invoiceTerms?.toLowerCase().contains('estimate') == true)
        ? 'ESTIMATE'
        : invoice.isSaleSource ? 'SALE RECEIPT' : 'TAX INVOICE');

/// Shop lines under the name: address, phone, GSTIN, each by its switch.
List<String> receiptShopLines(BusinessProfile? biz) {
  if (biz == null) return const [];
  final s = biz.billSettings;
  bool has(String? v) => v != null && v.trim().isNotEmpty;
  return [
    if (s.on('show_address') && has(biz.address)) biz.address!,
    if (s.on('show_phone') && has(biz.phone)) '${s.label('phone', 'Ph:')} ${biz.phone}',
    if (s.on('show_gstin') && has(biz.gstNo)) '${s.label('gstin', 'GSTIN:')} ${biz.gstNo}',
  ];
}

/// Customer lines: [prefix, value] pairs. A walk-in prints none.
List<List<String>> receiptCustomerLines(Invoice invoice, BillSettings s) {
  bool has(String? v) => v != null && v.trim().isNotEmpty;
  final name = invoice.displayClientName;
  final named = name.isNotEmpty && name != 'Walk-in Customer' && name != 'Unknown';
  return [
    if (s.on('show_customer_name') && named) [s.label('billTo', 'Bill To:'), name],
    if (s.on('show_customer_phone') && has(invoice.clientPhone)) [s.label('phone', 'Ph:'), invoice.clientPhone!],
    if (s.on('show_customer_gstin') && has(invoice.clientGstin)) [s.label('gstin', 'GSTIN:'), invoice.clientGstin!],
  ];
}

/// The first two lines of the shop's terms, as the web receipt prints them:
/// "payment due" sentences are dropped once nothing is owed. A line the slip's
/// font cannot draw is left out and the other one still prints.
String? receiptTerms(BusinessProfile? biz, {required bool owesNothing}) {
  if (biz == null || !biz.billSettings.on('show_terms')) return null;
  final raw = (biz.invoiceTerms ?? '').split(lineBreak).take(2).map(printableText).nonNulls.join('\n');
  if (raw.isEmpty) return null;
  if (!owesNothing) return raw;
  final kept = raw.split('.').map((x) => x.trim()).where((x) =>
      x.isNotEmpty && !RegExp(r'payment\s+due', caseSensitive: false).hasMatch(x));
  return kept.isEmpty ? null : '${kept.join('. ')}.';
}

/// A line the shop numbered or marked itself: "2.", "(3)", "a)", a bullet.
final _ownMark = RegExp('^\\s*(?:\\(?(?:\\d{1,2}|[A-Za-z])\\)|\\d{1,2}[.:](?!\\d)|\\d\uFE0F?\u20E3|\u{1F51F}|[-*\u2013\u2014$bulletSigns\u2460-\u249B\u2776-\u2793])', unicode: true);

/// The shop's terms as the A4 prints them, or null when nothing is left.
///
/// Each line is judged alone, by the letters [font] has: offline that is the
/// PDF's built-in font. See [drawableLine] for the signs it lacks. A line in
/// an Indian script is left out also when the font has the letters: the pdf
/// package neither joins nor reorders them, so the words would come out wrong.
///
/// "1." goes before the text, unless the shop marked its lines itself.
String? a4Terms(String terms, pw.Font? font) {
  final glyphs = font is pw.TtfFont ? TtfParser(font.data).charToGlyphIndexMap : null;
  final lines = terms.split(lineBreak);
  final kept = [
    for (final l in lines) l.trim().isEmpty ? '' : drawableLine(l, glyphs?.containsKey ?? inBuiltInFont),
  ].nonNulls.toList();
  final text = kept.join('\n').trim();
  if (text.isEmpty) return null;
  return lines.any(_ownMark.hasMatch) || kept.any(_ownMark.hasMatch) ? text : '1. $text';
}

/// Bill amount, paid, and (only when something is really owed) still due.
/// Both inputs are the recorded figures; nothing here is invented.
List<List<String>> receiptMoneyRows(double total, double paid) {
  final due = (total - paid).clamp(0, double.infinity).toDouble();
  return [
    ['Bill amount', 'Rs.${fmtReceiptAmount(total)}'],
    ['Paid on this bill', 'Rs.${fmtReceiptAmount(paid)}'],
    if (due > 0.001) ['Still due on this bill', 'Rs.${fmtReceiptAmount(due)}'],
  ];
}

/// Builds a 58 or 80mm thermal-style receipt PDF straight from an [Invoice] +
/// [BusinessProfile] — no network, no WebView, always succeeds.
/// [clientOutstanding] is the client's balance AFTER this sale (negative = an
/// advance). Pass null for walk-ins — the account lines are then skipped.
/// [amountReceived] is the cash actually handed over (may exceed the bill).
/// [taxMode] is the shop's tax_mode (NONE / INCLUSIVE / EXCLUSIVE); [noGst]
/// is the older way of saying NONE.
Future<Uint8List> buildPosReceiptPdf(
  Invoice invoice,
  BusinessProfile? biz, {
  double? clientOutstanding,
  double? amountReceived,
  bool noGst = false,
  String? taxMode,
}) async {
  final pdf   = pw.Document();
  final items = parsePdfItems(invoice);
  final invoiceNo = receiptNumber(invoice);
  final settings  = biz?.billSettings ?? const BillSettings();
  final dateStr   = !settings.on('show_date') ? '' : [
    fmtReceiptDate(invoice.invoiceDate),
    fmtReceiptTime(invoice.createdAt),
  ].where((x) => x.isNotEmpty).join(' · ');

  final totals = ReceiptTotals.compute(
    items,
    taxMode: noGst ? 'NONE' : taxMode,
    recordedTotal: invoice.grandTotal,
    discount: invoice.discount,
    gstAfterDiscount: invoice.gstAfterDiscount,
  );
  final double grandTotal = totals.total;
  final double paidAmount = invoice.paidAmount;
  final double balance    = (grandTotal - paidAmount).clamp(0, double.infinity).toDouble();

  // ── Money summary (mirrors web POSReceipt) ──────────────────────────────
  final bool   showAccount = clientOutstanding != null && settings.on('show_party_balance');
  final double totalOut    = clientOutstanding ?? 0;
  final double olderDue    = totalOut - balance;          // unpaid earlier bills
  final double received    = amountReceived ?? 0;
  final bool   showReceived = amountReceived != null && received > paidAmount + 0.01;
  final double excess      = showReceived ? received - grandTotal : 0;

  // A voided bill owes nothing: no money block, no pay line, no QR.
  final payStatus = invoice.paymentStatus.toUpperCase();
  final bool isVoid = invoice.isVoided || const {'FAILED', 'CANCELLED'}.contains(payStatus);
  final bool isPaid = payStatus == 'PAID' || balance <= 0.001;
  final upiId = biz?.upiId?.trim() ?? '';
  final showUpi = settings.on('show_upi') && upiId.isNotEmpty;
  final upiUri = 'upi://pay?pa=$upiId&pn=${Uri.encodeComponent(biz?.name ?? 'Merchant')}'
      '&am=${balance.toStringAsFixed(2)}&cu=INR&tn=${Uri.encodeComponent('Sale $invoiceNo (Bal Due)')}';
  // CODE128 takes plain characters only; anything else prints no barcode.
  final showBarcode = settings.on('show_barcode') &&
      RegExp(r'^[\x20-\x7E]+$').hasMatch(invoiceNo);
  final terms = receiptTerms(biz, owesNothing: isVoid || (balance <= 0.001 && totalOut <= 0.001));
  final perLineGst = !noGst && (taxMode ?? '').toUpperCase() != 'NONE';

  const ink    = PdfColors.black;
  const subtle = PdfColor.fromInt(0xFF555555);

  pw.Widget dashedLine() => pw.Divider(height: 8, thickness: 0.6, color: subtle);
  pw.Widget solidLine() => pw.Divider(height: 8, thickness: 1.0, color: ink);

  pw.Widget amtRow(String label, String value, {bool isBold = false, double fs = 8}) =>
      pw.Padding(
        padding: const pw.EdgeInsets.symmetric(vertical: 1),
        child: pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            pw.Text(label, style: pw.TextStyle(fontSize: fs, color: isBold ? ink : subtle)),
            pw.Text(value,
                style: isBold
                    ? pw.TextStyle(fontSize: fs, fontWeight: pw.FontWeight.bold, color: ink)
                    : pw.TextStyle(fontSize: fs, color: ink)),
          ],
        ),
      );

  final docLabel = receiptTitle(invoice, biz);

  pdf.addPage(
    pw.Page(
      pageFormat: (settings.narrow ? PdfPageFormat.roll57 : PdfPageFormat.roll80).copyWith(
        marginLeft: 8, marginRight: 8, marginTop: 12, marginBottom: 16,
      ),
      build: (ctx) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          if (settings.on('show_business_name'))
            pw.Center(child: pw.Text(
              (biz?.name ?? 'YOUR BUSINESS').toUpperCase(),
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: ink),
            )),
          for (final l in receiptShopLines(biz)) ...[
            pw.SizedBox(height: 1),
            pw.Center(child: pw.Text(l,
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(fontSize: 8, color: subtle))),
          ],

          dashedLine(),

          pw.Center(child: pw.Text(docLabel,
              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink,
                  letterSpacing: 1.5))),

          dashedLine(),

          // Wraps on to two lines when the number and date do not fit one.
          pw.Wrap(
            alignment: pw.WrapAlignment.spaceBetween,
            spacing: 6,
            children: [
              pw.Text(settings.on('show_bill_no') ? 'Receipt #: $invoiceNo' : '',
                  style: pw.TextStyle(fontSize: 8, color: subtle)),
              pw.Text(dateStr, style: pw.TextStyle(fontSize: 8, color: subtle)),
            ],
          ),
          for (final c in receiptCustomerLines(invoice, settings)) ...[
            pw.SizedBox(height: 2),
            pw.Row(children: [
              pw.Text('${c[0]} ', style: pw.TextStyle(fontSize: 8, color: subtle)),
              pw.Expanded(child: pw.Text(c[1],
                  style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold, color: ink))),
            ]),
          ],

          dashedLine(),

          pw.Row(children: [
            pw.Expanded(child: pw.Text('Item',
                style: pw.TextStyle(fontSize: 8, color: subtle))),
            pw.SizedBox(width: 22, child: pw.Text('Qty',
                textAlign: pw.TextAlign.right,
                style: pw.TextStyle(fontSize: 8, color: subtle))),
            pw.SizedBox(width: 40, child: pw.Text('Price',
                textAlign: pw.TextAlign.right,
                style: pw.TextStyle(fontSize: 8, color: subtle))),
            pw.SizedBox(width: 46, child: pw.Text('Amount',
                textAlign: pw.TextAlign.right,
                style: pw.TextStyle(fontSize: 8, color: subtle))),
          ]),
          dashedLine(),

          // The name has its own line, so a long one is not squeezed beside
          // the figures on a 58 mm roll.
          ...items.map((it) => pw.Padding(
            padding: const pw.EdgeInsets.symmetric(vertical: 2),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.stretch,
              children: [
                pw.Text(it.name, style: pw.TextStyle(fontSize: 8, color: ink)),
                pw.Row(children: [
                  // Name the unit when it is not plain pieces. The quantity
                  // column prints a bare number, so a packet sale read as
                  // "2" with nothing saying two of what — and 2 packets and
                  // 2 pieces are different purchases at the same price.
                  pw.Expanded(child: pw.Text(
                      [
                        if (perLineGst && it.taxRate > 0) 'GST ${fmtRate(it.taxRate)}%',
                        if (it.unit.isNotEmpty && it.unit.toUpperCase() != 'PCS') 'per ${it.unit}',
                      ].join(' · '),
                      style: pw.TextStyle(fontSize: 7, color: subtle))),
                  // A long quantity shrinks to its column, never wraps.
                  pw.SizedBox(width: 22, height: 10, child: pw.FittedBox(
                      fit: pw.BoxFit.scaleDown,
                      alignment: pw.Alignment.centerRight,
                      child: pw.Text(it.qtyText, style: pw.TextStyle(fontSize: 8, color: ink)))),
                  pw.SizedBox(width: 40, child: pw.Text(fmtReceiptAmount(it.price),
                      textAlign: pw.TextAlign.right,
                      style: pw.TextStyle(fontSize: 8, color: subtle))),
                  pw.SizedBox(width: 46, child: pw.Text(fmtReceiptAmount(it.lineTotal),
                      textAlign: pw.TextAlign.right,
                      style: pw.TextStyle(fontSize: 8, color: ink))),
                ]),
              ],
            ),
          )),

          dashedLine(),

          for (final r in receiptSummaryRows(totals, settings: settings)) amtRow(r[0], r[1]),

          solidLine(),

          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text(settings.label('total', 'Total'),
                  style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold, color: ink)),
              pw.Text('Rs.${fmtReceiptAmount(grandTotal)}',
                  style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold, color: ink)),
            ],
          ),

          solidLine(),

          // Money summary — same wording and order as the web slip, so the
          // offline fallback tells the customer the same story.
          if (!isVoid) for (final r in receiptMoneyRows(grandTotal, paidAmount))
            amtRow(r[0], r[1], isBold: r[0].startsWith('Still due')),

          if (!isVoid && showReceived) ...[
            dashedLine(),
            amtRow('Cash received', 'Rs.${fmtReceiptAmount(received)}'),
            if (excess > 0.01)
              amtRow(showAccount ? 'Paid over this bill' : 'Change returned',
                  'Rs.${fmtReceiptAmount(excess)}'),
          ],

          if (!isVoid && showAccount) ...[
            dashedLine(),
            if (olderDue > 0.001)
              amtRow('Older bills still due', 'Rs.${fmtReceiptAmount(olderDue)}'),
            amtRow(totalOut < -0.001 ? 'ADVANCE WITH US' : 'YOU OWE NOW',
                'Rs.${fmtReceiptAmount(totalOut.abs())}', isBold: true, fs: 10),
            if (totalOut < -0.001)
              pw.Center(child: pw.Text('(we will use it on your next bill)',
                  style: pw.TextStyle(fontSize: 7, color: subtle))),
          ],
          dashedLine(),

          if (invoice.paymentMethod?.isNotEmpty == true) ...[
            pw.Text('Payment Method:',
                style: pw.TextStyle(fontSize: 8, color: subtle)),
            pw.SizedBox(height: 1),
            pw.Text(invoice.paymentMethod!.toUpperCase(),
                style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold, color: ink)),
            dashedLine(),
          ],

          if (settings.on('show_payment_status'))
            pw.Center(child: pw.Text(
                isVoid ? '*** VOIDED ***' : isPaid ? '*** PAID ***' : '*** PAYMENT DUE ***',
                style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 1))),

          if (showBarcode) ...[
            pw.SizedBox(height: 6),
            pw.Center(child: pw.BarcodeWidget(
              barcode: pw.Barcode.code128(),
              data: invoiceNo,
              width: settings.narrow ? 110 : 150,
              height: 32,
              textStyle: const pw.TextStyle(fontSize: 7),
            )),
          ],

          pw.SizedBox(height: 4),

          // Set only for a bill still waiting on this phone: always printed.
          if (biz?.footerMessage?.isNotEmpty == true)
            pw.Center(child: pw.Text(biz!.footerMessage!,
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(fontSize: 8, color: subtle))),
          if (settings.on('show_footer'))
            pw.Center(child: pw.Text(settings.footerMessage,
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold, color: ink))),
          if (showUpi) ...[
            pw.SizedBox(height: 3),
            pw.Center(child: pw.Text('${settings.label('upi', 'UPI:')} $upiId',
                style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold, color: ink))),
            if (!isVoid && !isPaid) ...[
              pw.SizedBox(height: 4),
              pw.Center(child: pw.BarcodeWidget(
                  barcode: pw.Barcode.qrCode(), data: upiUri, width: 72, height: 72)),
              pw.SizedBox(height: 2),
              pw.Center(child: pw.Text('Scan to pay Rs.${fmtReceiptAmount(balance)}',
                  style: pw.TextStyle(fontSize: 8, color: subtle))),
            ],
          ],
          if (terms != null) ...[
            pw.SizedBox(height: 3),
            pw.Center(child: pw.Text(terms,
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(fontSize: 7, color: subtle))),
          ],

          pw.SizedBox(height: 8),
          dashedLine(),
        ],
      ),
    ),
  );

  return pdf.save();
}
