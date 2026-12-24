// Boards pgst-07 / pgst-08: check what the bill reader read before it goes
// on the form. Nothing is saved here.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/purchases/data/bill_read.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:mobile_app/features/purchases/presentation/purchase_gst_widgets.dart';

/// Pops with the GST rate of each line as read and corrected, or nothing
/// when the person backs out.
class BillReadCheckScreen extends StatefulWidget {
  final ReadBill bill;
  final PurchaseGstShop shop;

  /// The supplier the bill was matched to, if any.
  final String? supplierName;
  final bool matchedByGstin;
  final Uint8List? photo;

  const BillReadCheckScreen({
    super.key,
    required this.bill,
    required this.shop,
    this.supplierName,
    this.matchedByGstin = false,
    this.photo,
  });

  @override
  State<BillReadCheckScreen> createState() => _BillReadCheckScreenState();
}

class _BillReadCheckScreenState extends State<BillReadCheckScreen> {
  late final List<double?> _rates = [
    for (final l in widget.bill.lines) l.taxRate
  ];

  static const _mon = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];

  BillGstTotals _work(List<double?> rates) => BillGstTotals.of([
        for (var i = 0; i < widget.bill.lines.length; i++)
          computePurchaseLineTax(
              amount: widget.bill.lines[i].amount,
              rate: rates[i],
              inclusive: widget.bill.amountsIncludeGst,
              shop: widget.shop,
              supplierGstin: widget.bill.gstin),
      ]);

  String _n(double v) {
    final s = v.toStringAsFixed(2);
    final p = s.split('.');
    var w = p[0];
    final neg = w.startsWith('-');
    if (neg) w = w.substring(1);
    if (w.length > 3) {
      final head = w.substring(0, w.length - 3);
      w = '${head.replaceAllMapped(RegExp(r'(\d)(?=(\d{2})+$)'), (m) => '${m[1]},')},${w.substring(w.length - 3)}';
    }
    return '${neg ? '-' : ''}$w.${p[1]}';
  }

  String _q(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString();

  Future<void> _fixRate(int i) async {
    final l = widget.bill.lines[i];
    final c = await showGstRateSheet(context,
        productName: l.name ?? 'this line', current: _rates[i]);
    if (c != null && mounted) setState(() => _rates[i] = c.rate);
  }

  Future<void> _differsTap() async {
    final go = await showBlDialog<bool>(
      context: context,
      title: 'Totals do not match the bill',
      message: 'Fix the rate that was misread, or use the figures as read and check them on the next steps.',
      actions: (ctx) => [
        Row(children: [
          Expanded(
            child: BlButton('Use as read',
                kind: BlButtonKind.soft,
                fontSize: 14,
                onTap: () => Navigator.of(ctx).pop(true)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: BlButton('Fix a rate',
                fontSize: 14, onTap: () => Navigator.of(ctx).pop(false)),
          ),
        ]),
      ],
    );
    if (go == true && mounted) Navigator.pop(context, List<double?>.of(_rates));
  }

  Widget _readRow(String k, String v, {bool ok = true, String? note, bool last = false}) =>
      Container(
        padding: const EdgeInsets.symmetric(vertical: 9),
        decoration: BoxDecoration(
            border: last ? null : const Border(bottom: BorderSide(color: Bl.sep))),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(k, style: Bl.inter(13, w: FontWeight.w500, c: Bl.body)),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Flexible(
                        child: Text(v,
                            textAlign: TextAlign.right,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Bl.tight(14, w: FontWeight.w600, ls: 0)),
                      ),
                      const SizedBox(width: 6),
                      ok
                          ? const BlIcon(BlIcons.check, size: 14, color: kGstGreen, stroke: 2.6)
                          : const BlIcon(gstWarnIcon, size: 14, color: kGstAmberText),
                    ],
                  ),
                  if (note != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Text(note, style: Bl.inter(11.5, c: kGstMute)),
                    ),
                ],
              ),
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final bill = widget.bill;
    final worked = _work(_rates);
    final check = checkBill(bill, worked);
    final suspects = check.verdict == BillCheckVerdict.differs
        ? suspectRateLines(bill, _rates, _work).toSet()
        : const <int>{};
    final d = bill.date;

    final head = Container(
      margin: const EdgeInsets.fromLTRB(18, 12, 18, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      decoration: BoxDecoration(color: Bl.wellSoft, borderRadius: BorderRadius.circular(16)),
      child: Column(children: [
        _readRow(
          'Supplier',
          widget.supplierName ?? bill.supplierName ?? 'Not read',
          ok: widget.supplierName != null,
          note: widget.supplierName == null
              ? 'not one of your suppliers: pick one on the next step'
              : widget.matchedByGstin
                  ? 'matched by GSTIN'
                  : 'matched by name',
        ),
        _readRow('GSTIN', bill.gstin ?? 'Not read', ok: bill.gstin != null),
        _readRow('Bill no', bill.billNo ?? 'Not read',
            ok: bill.billNo != null,
            note: bill.billNo != null ? 'read from the bill' : 'type it on the next step'),
        _readRow('Bill date', d == null ? 'Not read' : '${d.day} ${_mon[d.month - 1]} ${d.year}',
            ok: d != null, last: true),
      ]),
    );

    final lines = Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Row(children: [
              Expanded(
                  child: Text(
                      '${bill.lines.length} ${bill.lines.length == 1 ? 'item' : 'items'} read'.toUpperCase(),
                      style: Bl.eyebrow)),
              Text((bill.amountsIncludeGst ? 'With GST' : 'Before GST').toUpperCase(),
                  style: Bl.eyebrow),
            ]),
          ),
          for (var i = 0; i < bill.lines.length; i++)
            _lineRow(i, warn: suspects.contains(i)),
        ],
      ),
    );

    final table = Container(
      margin: const EdgeInsets.fromLTRB(18, 12, 18, 0),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFECEBE9))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(children: [
              const Expanded(child: SizedBox()),
              SizedBox(
                  width: 92,
                  child: Text('ON THE BILL', textAlign: TextAlign.right, style: Bl.eyebrow)),
              SizedBox(
                  width: 92,
                  child: Text('WORKED OUT', textAlign: TextAlign.right, style: Bl.eyebrow)),
            ]),
          ),
          for (final r in check.rows)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 6),
              decoration: const BoxDecoration(border: Border(top: BorderSide(color: Bl.sep))),
              child: Row(children: [
                Expanded(child: Text(r.label, style: Bl.inter(13, w: FontWeight.w500, c: Bl.body))),
                SizedBox(
                    width: 92,
                    child: Text(_n(r.onBill),
                        textAlign: TextAlign.right,
                        style: Bl.tight(13.5, w: FontWeight.w600, ls: 0))),
                SizedBox(
                    width: 92,
                    child: Text(_n(r.workedOut),
                        textAlign: TextAlign.right,
                        style: Bl.tight(13.5,
                            w: FontWeight.w600, ls: 0, c: r.ok ? Bl.ink : kGstAmberText))),
              ]),
            ),
          Container(
            margin: const EdgeInsets.only(top: 8),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            decoration: BoxDecoration(
                color: check.verdict == BillCheckVerdict.matches ? kGstGreenSoft : kGstNoteBg,
                borderRadius: BorderRadius.circular(10)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                check.verdict == BillCheckVerdict.matches
                    ? const BlIcon(BlIcons.check, size: 14, color: kGstGreen, stroke: 2.6)
                    : const BlIcon(gstWarnIcon, size: 14, color: kGstNoteText),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(check.message,
                      style: Bl.inter(12.5,
                          w: FontWeight.w500,
                          h: 1.35,
                          c: check.verdict == BillCheckVerdict.matches ? kGstGreen : kGstNoteText)),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Scan a bill'),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 16),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
                    child: Row(children: [
                      Container(
                        width: 64,
                        height: 84,
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                            color: const Color(0xFFFBFAF8),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: kGstLine)),
                        child: widget.photo == null
                            ? null
                            : Image.memory(widget.photo!, fit: BoxFit.cover,
                                semanticLabel: 'Bill photo'),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('Check what was read',
                                style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.2)),
                            const SizedBox(height: 3),
                            Text(
                                'Tap any rate to correct it. Nothing is saved until you finish all three steps.',
                                style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
                          ],
                        ),
                      ),
                    ]),
                  ),
                  head,
                  lines,
                  table,
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
              child: check.verdict == BillCheckVerdict.differs
                  ? BlButton('Fix a rate first', kind: BlButtonKind.soft, onTap: _differsTap)
                  : BlButton('Looks right: next',
                      onTap: () => Navigator.pop(context, List<double?>.of(_rates))),
            ),
          ],
        ),
      ),
    );
  }

  Widget _lineRow(int i, {bool warn = false}) {
    final l = widget.bill.lines[i];
    final r = _rates[i];
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Bl.sep))),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.name ?? 'Unnamed line',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.tight(13.5, w: FontWeight.w600, ls: 0)),
                Text('${_q(l.qty)} × ${_n(l.rate)}', style: Bl.inter(11.5, c: kGstMute)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Semantics(
            button: true,
            label: r == null ? 'No GST rate. Change' : 'GST ${gstPct(r)}. Change',
            excludeSemantics: true,
            child: BlTap(
              onTap: () => _fixRate(i),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(
                    color: warn ? kGstNoteBg : null,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: warn ? const Color(0xFFF0B54F) : kGstLine)),
                child: Text(r == null ? 'No GST' : 'GST ${gstPct(r)}',
                    style: Bl.tight(12, w: FontWeight.w600, ls: 0, c: warn ? kGstAmberText : Bl.ink)),
              ),
            ),
          ),
          SizedBox(
            width: 84,
            child: Text(_n(l.amount),
                textAlign: TextAlign.right,
                style: Bl.tight(13.5, w: FontWeight.w600, ls: 0)),
          ),
        ],
      ),
    );
  }
}
