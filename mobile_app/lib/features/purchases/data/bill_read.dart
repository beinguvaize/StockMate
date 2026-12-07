/// What the bill reader (extract-bill) read off a photo, and how it fills the
/// Add Purchase form.
library;

import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

double _d(Object? v) =>
    v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;

class ReadBillLine {
  final String? name;
  final double qty;

  /// Unit price as printed.
  final double rate;

  /// The line amount as printed (see [ReadBill.amountsIncludeGst]).
  final double amount;
  final double? taxRate;

  const ReadBillLine(
      {this.name, this.qty = 0, this.rate = 0, this.amount = 0, this.taxRate});

  factory ReadBillLine.fromJson(Map<String, dynamic> it) {
    final qty = _d(it['qty']);
    final rate = _d(it['rate']);
    final amount = it['amount'] is num ? _d(it['amount']) : qty * rate;
    final name = (it['name'] as String?)?.trim();
    return ReadBillLine(
        name: (name == null || name.isEmpty) ? null : name,
        qty: qty,
        rate: rate,
        amount: amount,
        taxRate: lineRate(it['tax_rate']));
  }
}

class ReadBill {
  final String? supplierName;
  final String? gstin;
  final String? billNo;
  final DateTime? date;
  final List<ReadBillLine> lines;

  /// The totals printed on the bill; 0 when not read.
  final double taxable;
  final double cgst;
  final double sgst;
  final double igst;
  final double total;

  const ReadBill({
    this.supplierName,
    this.gstin,
    this.billNo,
    this.date,
    this.lines = const [],
    this.taxable = 0,
    this.cgst = 0,
    this.sgst = 0,
    this.igst = 0,
    this.total = 0,
  });

  factory ReadBill.fromJson(Map<String, dynamic> d) {
    String? s(Object? v) {
      final t = (v as String?)?.trim();
      return (t == null || t.isEmpty) ? null : t;
    }

    final g = cleanGstin(s(d['gstin']));
    return ReadBill(
      supplierName: s(d['supplier_name']),
      gstin: g.length == 15 ? g : null,
      billNo: s(d['invoice_no']) ?? s(d['bill_no']),
      date: DateTime.tryParse('${d['date'] ?? ''}'),
      lines: [
        for (final raw in (d['items'] as List?) ?? const [])
          if (raw is Map) ReadBillLine.fromJson(Map<String, dynamic>.from(raw)),
      ],
      taxable: _d(d['taxable']),
      cgst: _d(d['cgst']),
      sgst: _d(d['sgst']),
      igst: _d(d['igst']),
      total: _d(d['total']),
    );
  }

  double get printedTax => r2(cgst + sgst + igst);
  double get lineSum => r2(lines.fold(0.0, (s, l) => s + l.amount));
  bool get totalsRead => taxable > 0 || total > 0;

  /// The reader is asked for line amounts before GST (they add up to the
  /// taxable value). Some bills print each line with GST in it: then the
  /// lines add up to the bill total instead.
  bool get amountsIncludeGst {
    if (!totalsRead || printedTax <= 0) return false;
    bool near(double a, double b) => (a - b).abs() <= (b * 0.005).clamp(1, 50);
    if (taxable > 0 && near(lineSum, taxable)) return false;
    return total > 0 && near(lineSum, total);
  }
}

/// The line total the form fills in when the shop does not record GST on
/// purchases (or the GST fields are off): the line as it is on the bill, GST
/// included, because the amount saved for such a shop is what it paid.
/// [rateOverride] is a rate the person corrected on the check screen.
double readBillLineTotal(ReadBillLine l,
    {required bool amountsIncludeGst, double? rateOverride}) {
  final rate = rateOverride ?? l.taxRate;
  if (amountsIncludeGst || rate == null || rate == 0) return r2(l.amount);
  return r2(l.amount * (1 + rate / 100));
}

// ── The check against the bill ──────────────────────────────────────────────

class BillCheckRow {
  final String label;
  final double onBill;
  final double workedOut;
  final bool ok;
  const BillCheckRow(this.label, this.onBill, this.workedOut, this.ok);
}

enum BillCheckVerdict { matches, differs, totalsNotRead }

class BillCheck {
  final List<BillCheckRow> rows;
  final BillCheckVerdict verdict;
  final String message;
  const BillCheck(this.rows, this.verdict, this.message);
  bool get ok => verdict != BillCheckVerdict.differs;
}

/// Allowed gap on taxable value and on each tax: half a rupee of rounding.
const double kBillCheckTaxGap = 0.5;

/// Allowed gap on the bill total: a printed round-off of up to one rupee.
/// The server enforces the round-off limit when it is saved.
const double kBillCheckRoundOff = 1.0;

String _inr(double v) {
  final s = v.abs().toStringAsFixed(2);
  final parts = s.split('.');
  var w = parts[0];
  if (w.length > 3) {
    final head = w.substring(0, w.length - 3);
    final tail = w.substring(w.length - 3);
    w = '${head.replaceAllMapped(RegExp(r'(\d)(?=(\d{2})+$)'), (m) => '${m[1]},')},$tail';
  }
  return '₹$w.${parts[1]}';
}

/// Compares the totals printed on [bill] with the totals worked out from the
/// lines as read (and as corrected).
BillCheck checkBill(ReadBill bill, BillGstTotals worked) {
  final inter = bill.igst > 0 || worked.igst > 0;
  bool near(double a, double b, double gap) => (a - b).abs() <= gap + 1e-9;
  final rows = <BillCheckRow>[
    BillCheckRow('Taxable', bill.taxable, worked.taxable,
        near(bill.taxable, worked.taxable, kBillCheckTaxGap)),
    if (inter)
      BillCheckRow('IGST', bill.igst, worked.igst,
          near(bill.igst, worked.igst, kBillCheckTaxGap))
    else ...[
      BillCheckRow('CGST', bill.cgst, worked.cgst,
          near(bill.cgst, worked.cgst, kBillCheckTaxGap)),
      BillCheckRow('SGST', bill.sgst, worked.sgst,
          near(bill.sgst, worked.sgst, kBillCheckTaxGap)),
    ],
    BillCheckRow('Bill total', bill.total, worked.billTotal,
        near(bill.total, worked.billTotal, kBillCheckRoundOff)),
  ];
  if (!bill.totalsRead) {
    return BillCheck(rows, BillCheckVerdict.totalsNotRead,
        'The totals on the bill could not be read. Check each line against the bill.');
  }
  if (rows.every((r) => r.ok)) {
    final roundOff = r2(bill.total - worked.billTotal);
    return BillCheck(
        rows,
        BillCheckVerdict.matches,
        roundOff.abs() >= 0.01
            ? 'Matches the bill, with a round-off of ${_inr(roundOff)} on the total. The GST rates are used as read.'
            : 'Matches the bill. The GST rates are used as read.');
  }
  final taxGap = r2(worked.tax - bill.printedTax);
  if (taxGap.abs() > kBillCheckTaxGap) {
    return BillCheck(
        rows,
        BillCheckVerdict.differs,
        'GST is ${_inr(taxGap)} ${taxGap < 0 ? 'less' : 'more'} than the bill. '
        'Check the rate on each line: one may be misread.');
  }
  final taxableGap = r2(worked.taxable - bill.taxable);
  if (taxableGap.abs() > kBillCheckTaxGap) {
    return BillCheck(
        rows,
        BillCheckVerdict.differs,
        'The lines add up to ${_inr(taxableGap)} ${taxableGap < 0 ? 'less' : 'more'} than the bill. '
        'Check the amount on each line: one may be misread.');
  }
  final totalGap = r2(worked.billTotal - bill.total);
  return BillCheck(
      rows,
      BillCheckVerdict.differs,
      'The bill total is ${_inr(totalGap)} ${totalGap < 0 ? 'more' : 'less'} than worked out. '
      'Check the total printed on the bill.');
}

/// The usual GST slabs, for guessing which line was misread.
const List<double> kGstSlabs = [0, 5, 12, 18, 28];

/// Lines whose rate, changed to another slab, would make the GST match the
/// bill: the ones to point at when the totals differ. [work] works out the
/// bill's totals for a list of rates.
List<int> suspectRateLines(ReadBill bill, List<double?> rates,
    BillGstTotals Function(List<double?> rates) work) {
  if (!bill.totalsRead) return const [];
  final now = work(rates);
  if ((now.tax - bill.printedTax).abs() <= kBillCheckTaxGap) return const [];
  final out = <int>[];
  for (var i = 0; i < rates.length; i++) {
    for (final s in kGstSlabs) {
      if (s == rates[i]) continue;
      final trial = [...rates]..[i] = s;
      if ((work(trial).tax - bill.printedTax).abs() <= kBillCheckTaxGap) {
        out.add(i);
        break;
      }
    }
  }
  return out;
}
