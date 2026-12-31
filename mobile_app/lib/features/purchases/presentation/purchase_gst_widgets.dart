// Pieces of the "Purchase GST" boards (pgst-01..13), shared by Add Purchase,
// the bill reader check, the bill view and Edit bill.
import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/gst_states.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';

const kGstGreen = Color(0xFF17663A);
const kGstGreenSoft = Color(0xFFE9F6EE);
const kGstAmberText = Color(0xFFB86A0A);
const kGstAmberSoft = Color(0xFFFFF8EC);
const kGstNoteBg = Color(0xFFFFF6DD);
const kGstNoteTitle = Color(0xFF5C3D00);
const kGstNoteText = Color(0xFF8A5A00);
const kGstMute = Color(0xFF7A8088);
const kGstLine = Color(0xFFE6E5E3);

const gstInfoIcon = '<circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5v.5"/>';
const gstWarnIcon = '<path d="M12 3l10 18H2z"/><path d="M12 10v5M12 18v.5"/>';

/// "Kerala, same state as your shop" / "Tamil Nadu, other state".
String gstinPlace(String gstin, String homeState, {bool short = false}) {
  final code = cleanGstin(gstin).substring(0, 2);
  final name = gstStateName(code);
  final same = homeState.isEmpty || homeState == code;
  if (short) return '$name, ${same ? 'same state' : 'other state'}';
  return '$name, ${same ? 'same state as your shop' : 'not your state'}';
}

String gstinRule(String gstin, String homeState, {bool short = false}) {
  final code = cleanGstin(gstin).substring(0, 2);
  final same = homeState.isEmpty || homeState == code;
  if (short) return same ? 'CGST + SGST' : 'IGST';
  return same ? 'CGST + SGST on this bill' : 'IGST on this bill';
}

/// The small blue "New" tag.
class GstNewTag extends StatelessWidget {
  const GstNewTag({super.key});
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(left: 6),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
        decoration: BoxDecoration(
            color: Bl.blueSoft, borderRadius: BorderRadius.circular(999)),
        child: Text('New',
            style: Bl.tight(10.5, w: FontWeight.w600, ls: 0, c: const Color(0xFF1D4ED8))),
      );
}

/// Green: the supplier's GSTIN on file, with its state and tax rule.
class GstinOkBox extends StatelessWidget {
  final String gstin;
  final String homeState;
  final bool short;
  const GstinOkBox(
      {super.key, required this.gstin, required this.homeState, this.short = false});

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
            color: kGstGreenSoft, borderRadius: BorderRadius.circular(12)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 22,
              height: 22,
              margin: const EdgeInsets.only(top: 1),
              alignment: Alignment.center,
              decoration:
                  const BoxDecoration(color: kGstGreen, shape: BoxShape.circle),
              child: const BlIcon(BlIcons.check, size: 12, color: Bl.white, stroke: 3),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('GSTIN ${cleanGstin(gstin)}',
                      style: Bl.tight(13.5, w: FontWeight.w600, ls: 0.02)),
                  const SizedBox(height: 1),
                  Text(
                      '${gstinPlace(gstin, homeState, short: short)} · ${gstinRule(gstin, homeState, short: short)}',
                      style: Bl.inter(12, c: const Color(0xFF3D6B50), h: 1.35)),
                ],
              ),
            ),
          ],
        ),
      );
}

/// The amber note with an optional link ("Add GSTIN ›", "Add GST ›").
class GstAmberNote extends StatelessWidget {
  final String title;
  final String text;
  final String? link;
  final VoidCallback? onLink;
  final EdgeInsets margin;
  const GstAmberNote(
      {super.key,
      required this.title,
      required this.text,
      this.link,
      this.onLink,
      this.margin = const EdgeInsets.only(top: 8)});

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
        decoration: BoxDecoration(
            color: kGstNoteBg, borderRadius: BorderRadius.circular(12)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: BlIcon(gstInfoIcon, size: 16, color: kGstNoteText),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: Bl.tight(13.5, w: FontWeight.w600, ls: 0, c: kGstNoteTitle)),
                  const SizedBox(height: 2),
                  Text(text, style: Bl.inter(12.5, c: kGstNoteText, h: 1.4)),
                  if (link != null)
                    BlTap(
                      label: link,
                      onTap: onLink,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 8, bottom: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(link!,
                                style: Bl.tight(13.5,
                                    w: FontWeight.w600, ls: 0, c: kGstAmberText)),
                            const SizedBox(width: 4),
                            const BlIcon(BlIcons.chevronRight,
                                size: 14, color: kGstAmberText),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      );
}

/// The grey note with an info mark.
class GstGreyNote extends StatelessWidget {
  final String text;
  final EdgeInsets margin;
  const GstGreyNote(this.text,
      {super.key, this.margin = const EdgeInsets.only(top: 14)});

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
        decoration:
            BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(12)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: BlIcon(gstInfoIcon, size: 16, color: Bl.body),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(text, style: Bl.inter(12.5, c: Bl.body, h: 1.4))),
          ],
        ),
      );
}

/// "Prices on the bill are  [Before GST | With GST]" with its hint.
class GstPricesModeSwitch extends StatelessWidget {
  final bool includeGst;
  final ValueChanged<bool> onChanged;
  final String hint;
  const GstPricesModeSwitch(
      {super.key,
      required this.includeGst,
      required this.onChanged,
      required this.hint});

  @override
  Widget build(BuildContext context) {
    Widget seg(String label, bool value) {
      final on = includeGst == value;
      return Expanded(
        child: Semantics(
          button: true,
          selected: on,
          label: 'Prices on the bill are $label',
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onChanged(value),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              padding: const EdgeInsets.symmetric(vertical: 9),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: on ? Bl.ink : const Color(0x00FFFFFF),
                  borderRadius: BorderRadius.circular(999)),
              child: Text(label,
                  style: Bl.tight(13.5,
                      w: FontWeight.w600, ls: 0, c: on ? Bl.white : Bl.body)),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text('Prices on the bill are',
                style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
            const GstNewTag(),
          ]),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
                color: Bl.well, borderRadius: BorderRadius.circular(999)),
            child: Row(children: [seg('Before GST', false), seg('With GST', true)]),
          ),
          const SizedBox(height: 6),
          Text(hint, style: Bl.inter(12, c: kGstMute, h: 1.35)),
        ],
      ),
    );
  }
}

String gstPricesHint(bool includeGst, {bool editing = false}) {
  if (editing) {
    return includeGst
        ? 'The amounts you saved are the bill total, so GST is taken out of them. The bill total does not change.'
        : 'The amounts you saved are before GST, so GST is added on top. The bill total goes up.';
  }
  return includeGst
      ? 'As printed by the supplier. With GST: the GST is already in each amount.'
      : 'As printed by the supplier. Before GST: the GST is added on top.';
}

enum GstChipState { ok, blank, warn }

/// The GST row under a line: rate chip, a note, and the tax on the right.
class GstLineRow extends StatelessWidget {
  final double? rate;
  final GstChipState state;
  final String? note;
  final String right;
  final VoidCallback? onTap;
  const GstLineRow(
      {super.key,
      required this.rate,
      required this.state,
      required this.right,
      this.note,
      this.onTap});

  @override
  Widget build(BuildContext context) {
    final blank = state == GstChipState.blank;
    final warn = state == GstChipState.warn;
    final chip = Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: blank ? kGstAmberSoft : warn ? kGstNoteBg : Bl.white,
        borderRadius: BorderRadius.circular(999),
        border: blank || warn
            ? Border.all(color: Bl.brand, width: 1.5)
            : Border.all(color: kGstLine),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(blank ? 'Add GST %' : 'GST ${_pct(rate!)}',
              style: Bl.tight(13,
                  w: FontWeight.w600, ls: 0, c: blank || warn ? kGstAmberText : Bl.ink)),
          const SizedBox(width: 4),
          BlIcon(BlIcons.chevronDown,
              size: 13, color: blank || warn ? kGstAmberText : kGstMute),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Semantics(
            button: true,
            label: blank ? 'Add GST rate' : 'GST ${_pct(rate!)}. Change',
            excludeSemantics: true,
            child: BlTap(onTap: onTap, child: chip),
          ),
          if (note != null) ...[
            const SizedBox(width: 8),
            Flexible(
              child: Text(note!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Bl.inter(11.5, c: warn ? kGstAmberText : kGstMute)),
            ),
          ],
          const Spacer(),
          Text(right,
              style: Bl.inter(12.5,
                  w: FontWeight.w500,
                  c: blank ? kGstMute : warn ? kGstAmberText : Bl.body)),
        ],
      ),
    );
  }
}

String _pct(double r) =>
    r == r.roundToDouble() ? '${r.toStringAsFixed(0)}%' : '${r.toString()}%';
String gstPct(double r) => _pct(r);

/// What the rate sheet returns: a rate, or "Not on the bill" (null rate).
class GstRateChoice {
  final double? rate;
  const GstRateChoice(this.rate);
}

/// Board 05: pick the rate printed on the bill.
Future<GstRateChoice?> showGstRateSheet(
  BuildContext context, {
  required String productName,
  required double? current,
  double? productRate,
}) {
  return showBlSheet<GstRateChoice>(
    context: context,
    builder: (ctx) => _GstRateSheet(
        productName: productName, current: current, productRate: productRate),
  );
}

class _GstRateSheet extends StatefulWidget {
  final String productName;
  final double? current;
  final double? productRate;
  const _GstRateSheet(
      {required this.productName, required this.current, this.productRate});
  @override
  State<_GstRateSheet> createState() => _GstRateSheetState();
}

class _GstRateSheetState extends State<_GstRateSheet> {
  static const _rates = [0.0, 5.0, 12.0, 18.0, 28.0];
  late double? _pick = widget.current;
  late bool _none = widget.current == null;

  Widget _opt(String label, bool on, VoidCallback tap,
      {String? note, String? sub, bool last = false}) {
    return Semantics(
      button: true,
      selected: on,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: tap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: on ? kGstAmberSoft : null,
            border: last ? null : const Border(bottom: BorderSide(color: Bl.sep)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: Bl.tight(15, w: FontWeight.w600, ls: 0)),
                    if (sub != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Text(sub, style: Bl.inter(12, c: kGstMute)),
                      ),
                  ],
                ),
              ),
              if (note != null) ...[
                Text(note, style: Bl.inter(12, c: kGstMute)),
                const SizedBox(width: 12),
              ],
              Container(
                width: 22,
                height: 22,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: on ? Bl.brand : null,
                  shape: BoxShape.circle,
                  border: on
                      ? null
                      : Border.all(width: 1.5, color: const Color(0xFFCFCFCF)),
                ),
                child: on
                    ? const BlIcon(BlIcons.check, size: 13, color: Bl.white, stroke: 3)
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BlSheetTitle('GST on ${widget.productName}'),
        const SizedBox(height: 4),
        Text("Pick the rate printed on the supplier's bill.",
            style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
        const SizedBox(height: 12),
        Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: kGstLine)),
          child: Column(
            children: [
              for (final r in _rates)
                _opt(_pct(r), !_none && _pick == r,
                    () => setState(() {
                          _pick = r;
                          _none = false;
                        }),
                    note: widget.productRate == r ? 'from product' : null),
              _opt('Not on the bill', _none,
                  () => setState(() {
                        _none = true;
                        _pick = null;
                      }),
                  sub: 'No GST saved, no credit counted', last: true),
            ],
          ),
        ),
        const SizedBox(height: 14),
        BlButton(
          _none ? 'Save with no GST' : (_pick == null ? 'Pick a rate' : 'Use ${_pct(_pick!)}'),
          onTap: (!_none && _pick == null)
              ? null
              : () => Navigator.pop(context, GstRateChoice(_none ? null : _pick)),
        ),
      ],
    );
  }
}

/// The dock summary above the button: taxable, GST, bill total with GST.
class GstTotalsDock extends StatelessWidget {
  final BillGstTotals totals;

  /// The bill's round-off, inside the total shown.
  final double roundOff;
  const GstTotalsDock(this.totals, {super.key, this.roundOff = 0});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                    child: Text('Taxable ${Money.inr(totals.taxable)}',
                        style: Bl.inter(12.5, w: FontWeight.w500, c: kGstMute))),
                Text('GST ${Money.inr(totals.tax)}',
                    style: Bl.inter(12.5, w: FontWeight.w500, c: kGstMute)),
                if (roundOff != 0)
                  Text('  ·  Round-off ${roundOff > 0 ? '+' : '−'}${Money.inr(roundOff.abs())}',
                      style: Bl.inter(12.5, w: FontWeight.w500, c: kGstMute)),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Expanded(
                    child: Text('Bill total, with GST',
                        style: Bl.inter(13.5, w: FontWeight.w500))),
                Text(Money.inr(r2(totals.billTotal + roundOff)),
                    style: Bl.tight(22, w: FontWeight.w700, ls: -0.03)),
              ],
            ),
          ],
        ),
      );
}

/// Board 06: "Check against the paper bill".
class GstBillCheckBox extends StatelessWidget {
  final BillGstTotals totals;
  final String? foot;
  const GstBillCheckBox({super.key, required this.totals, this.foot});

  @override
  Widget build(BuildContext context) {
    Widget row(String k, double v, {bool indent = false}) => Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: indent ? 10 : 0),
                  child: Text(k,
                      style: indent
                          ? Bl.inter(12.5, w: FontWeight.w500, c: kGstMute)
                          : Bl.inter(13, w: FontWeight.w500, c: Bl.body)),
                ),
              ),
              Text(Money.inr(v),
                  style: indent
                      ? Bl.inter(12.5, w: FontWeight.w500, c: kGstMute)
                      : Bl.inter(13, w: FontWeight.w600, c: Bl.ink)),
            ],
          ),
        );
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      decoration: BoxDecoration(
          color: Bl.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFECEBE9))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Check against the paper bill',
              style: Bl.tight(12, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
          const SizedBox(height: 2),
          row('Taxable value', totals.taxable),
          if (totals.igst > 0 || totals.interstate)
            row('IGST', totals.igst, indent: true)
          else ...[
            row('CGST', totals.cgst, indent: true),
            row('SGST', totals.sgst, indent: true),
          ],
          Container(
            margin: const EdgeInsets.only(top: 8),
            padding: const EdgeInsets.only(top: 9),
            decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: Bl.sep))),
            child: Row(
              children: [
                Expanded(
                    child: Text('Bill total, with GST',
                        style: Bl.tight(15, w: FontWeight.w700, ls: 0))),
                Text(Money.inr(totals.billTotal),
                    style: Bl.tight(15, w: FontWeight.w700, ls: 0)),
              ],
            ),
          ),
          if (foot != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(foot!, style: Bl.inter(12, c: kGstMute, h: 1.4)),
            ),
        ],
      ),
    );
  }
}

/// Green: "Credit you can claim".
class GstCreditBox extends StatelessWidget {
  final double itc;
  const GstCreditBox(this.itc, {super.key});
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
            color: kGstGreenSoft, borderRadius: BorderRadius.circular(14)),
        child: Row(
          children: [
            Expanded(
                child: Text('Credit you can claim',
                    style: Bl.inter(13, w: FontWeight.w500, c: const Color(0xFF3D6B50)))),
            Text(Money.inr(itc),
                style: Bl.tight(15, w: FontWeight.w700, ls: 0, c: kGstGreen)),
          ],
        ),
      );
}

/// Board 03: type the supplier's GSTIN. Returns the cleaned GSTIN or null.
Future<String?> showAddGstinSheet(BuildContext context,
    {required String supplierName, required String homeState}) {
  return showBlSheet<String>(
    context: context,
    builder: (ctx) =>
        _AddGstinSheet(supplierName: supplierName, homeState: homeState),
  );
}

class _AddGstinSheet extends StatefulWidget {
  final String supplierName;
  final String homeState;
  const _AddGstinSheet({required this.supplierName, required this.homeState});
  @override
  State<_AddGstinSheet> createState() => _AddGstinSheetState();
}

class _AddGstinSheetState extends State<_AddGstinSheet> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final g = cleanGstin(_ctrl.text);
    final problem = g.isEmpty ? null : gstinProblem(g);
    final good = g.isNotEmpty && problem == null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlSheetTitle('Add GSTIN'),
        const SizedBox(height: 4),
        Text('For ${widget.supplierName}. It is printed at the top of their bill.',
            style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
        const SizedBox(height: 14),
        Text('Supplier GSTIN',
            style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
        const SizedBox(height: 6),
        Container(
          height: 52,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
              color: Bl.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Bl.ink, width: 2)),
          child: TextField(
            controller: _ctrl,
            autofocus: true,
            textCapitalization: TextCapitalization.characters,
            maxLength: 15,
            onChanged: (_) => setState(() {}),
            cursorColor: Bl.brand,
            style: Bl.tight(16, w: FontWeight.w600, ls: 0.06),
            decoration: InputDecoration(
              isCollapsed: true,
              counterText: '',
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              hintText: '15 letters and numbers',
              hintStyle: Bl.tight(15, w: FontWeight.w500, ls: 0, c: Bl.faint),
            ),
          ),
        ),
        if (good)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(children: [
              const BlIcon(BlIcons.check, size: 14, color: kGstGreen, stroke: 2.6),
              const SizedBox(width: 8),
              Expanded(
                child: Text('Looks right · ${gstinPlace(g, widget.homeState)}',
                    style: Bl.inter(12.5, w: FontWeight.w500, c: kGstGreen)),
              ),
            ]),
          )
        else if (problem != null && g.length >= 15)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(problem, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        Container(
          margin: const EdgeInsets.only(top: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration:
              BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(12)),
          child: Text(
              'Saved on the supplier, so every bill from them can claim credit. '
              'Bills already saved from them stay not claimable until you open and save them again.',
              style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: BlButton('Not now',
                  kind: BlButtonKind.soft, onTap: () => Navigator.pop(context)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BlButton('Save GSTIN',
                  onTap: good ? () => Navigator.pop(context, g) : null),
            ),
          ],
        ),
      ],
    );
  }
}

/// The ink button of boards 10 (Add GST).
class GstInkButton extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  const GstInkButton(this.label, {super.key, this.onTap});
  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Container(
            height: 46,
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: Bl.ink, borderRadius: BorderRadius.circular(999)),
            child: Text(label,
                style: Bl.tight(15, w: FontWeight.w600, ls: 0, c: Bl.white)),
          ),
        ),
      );
}
