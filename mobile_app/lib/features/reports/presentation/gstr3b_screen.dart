import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_widgets.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/crm_screen.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';

/// "GSTR-3B" (canvas): a month's tax on sales, less tax already paid on
/// purchases. Both sides and the net are the server's (get_gstr3b_outward,
/// get_gstr3b_inward and get_gstr3b_setoff), the same figures as the web;
/// none is worked out on the phone.
class Gstr3bScreen extends ConsumerStatefulWidget {
  const Gstr3bScreen({super.key});

  @override
  ConsumerState<Gstr3bScreen> createState() => _Gstr3bScreenState();
}

class _Gstr3bScreenState extends ConsumerState<Gstr3bScreen> {
  int _year = DateTime.now().year;
  int _month = DateTime.now().month;

  Widget _card(String title, List<Widget> lines) => Container(
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
        decoration: BoxDecoration(
            color: Bl.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFE6E5E3))),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(title,
                  style: Bl.tight(12, w: FontWeight.w600, c: Bl.ink3)),
            ),
            ...lines,
          ],
        ),
      );

  /// Board pgst-13: a reminder under section 4 with a link to act on it.
  Widget _reminder(String text, String? link, VoidCallback? onTap,
      {bool amber = true}) {
    final fg = amber ? const Color(0xFF8A5A00) : Bl.body;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
          color: amber ? const Color(0xFFFFF6DD) : Bl.tile,
          borderRadius: BorderRadius.circular(12)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: BlIcon(
                '<circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5v.5"/>',
                size: 16,
                color: fg),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Semantics(
              button: link != null,
              label: link == null ? text : '$text $link',
              excludeSemantics: true,
              child: BlTap(
                onTap: onTap,
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: link == null ? text : '$text '),
                    if (link != null)
                    TextSpan(
                        text: '$link ›',
                        style: Bl.tight(12.5,
                            w: FontWeight.w600,
                            ls: 0,
                            c: amber ? const Color(0xFFB86A0A) : Bl.ink)),
                  ]),
                  style: Bl.inter(12.5, c: fg, h: 1.4),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final month = reportMonthsFull[_month - 1];
    return ReportPage(
      title: 'GSTR-3B',
      range: DateTimeRange(
          start: DateTime(_year, _month, 1), end: DateTime(_year, _month + 1, 0)),
      builder: (context, params) {
        final outwardAsync = ref.watch(reportGstr3bOutwardProvider(params));
        final inwardAsync = ref.watch(reportGstr3bInwardProvider(params));
        final setoffAsync = ref.watch(reportGstr3bSetoffProvider(params));
        final bar = ReportMonthBar(
            year: _year,
            month: _month,
            onChanged: (y, m) => setState(() {
                  _year = y;
                  _month = m;
                }));

        // Offline or refused: the reason, never a zero return.
        final failed =
            outwardAsync.error ?? inwardAsync.error ?? setoffAsync.error;
        if (failed != null) {
          return Column(children: [bar, Expanded(child: ReportError(failed))]);
        }
        if (!outwardAsync.hasValue ||
            !inwardAsync.hasValue ||
            !setoffAsync.hasValue) {
          return Column(
              children: [bar, const Expanded(child: ReportLoading())]);
        }

        final outward = outwardAsync.requireValue;
        final inward = inwardAsync.requireValue;
        final setoff = setoffAsync.requireValue;

        // ── Section 3.1 / 3.2 — Outward supplies, from the server ─────────────────
        final outwardTaxable = outward.taxable;
        final outwardCgst = outward.cgst;
        final outwardSgst = outward.sgst;
        final outwardIgst = outward.igst;
        final grossTax = outward.totalTax;
        final interStateTaxable = outward.interStateTaxable;
        final interStateIgst = outward.interStateIgst;

        // ── Section 4 — ITC, from the server ─────────────────────────────────────
        // The GST each purchase bill saved, from suppliers that give credit,
        // less purchase returns. A bill that saved no GST claims nothing; no
        // rate is ever assumed.
        final totalITC = inward.totalItc;
        final ineligibleItc = inward.ineligible;

        // ── Section 6.1 — Net, from the server ─────────────────────────────────────
        // Credit set off head by head (Sec 49 / Rule 88A): CGST credit never
        // pays SGST and the other way round, so spare credit is carried
        // forward rather than taken off the total.
        final netTaxDue = setoff.cashTotal;
        final itcUsed = setoff.itcUsedTotal;
        final carried = setoff.leftoverTotal;

        final n = outward.interStateBills;
        return ListView(
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            bar,
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 0),
              child: Column(
                children: [
                  Text('Net tax to pay for $month',
                      style:
                          Bl.inter(13, w: FontWeight.w500, c: Bl.body)),
                  const SizedBox(height: 6),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(Money.inr(netTaxDue),
                        style: Bl.tight(36,
                            w: FontWeight.w700, ls: -0.04, h: 1.05)),
                  ),
                ],
              ),
            ),
            Container(
              margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              decoration: BoxDecoration(
                  color: Bl.tile, borderRadius: BorderRadius.circular(16)),
              child: Column(
                children: [
                  ReportLine('Tax on your sales', Money.inr(grossTax)),
                  ReportLine('Tax already paid on purchases (ITC)',
                      '− ${Money.inr(itcUsed)}',
                      color: reportGreen),
                  ReportLine('Net tax to pay', Money.inr(netTaxDue),
                      total: true),
                  if (carried > 0)
                    ReportLine('ITC carried to next month',
                        Money.inr(carried)),
                ],
              ),
            ),
            _card('3.1 Outward supplies', [
              ReportLine('Taxable value', Money.inr(outwardTaxable)),
              ReportLine('CGST', Money.inr(outwardCgst)),
              ReportLine('SGST', Money.inr(outwardSgst)),
              ReportLine('IGST', Money.inr(outwardIgst)),
              ReportLine('Total tax', Money.inr(grossTax), total: true),
            ]),
            if (outward.note.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
                child: Text(outward.note,
                    style: Bl.inter(12, c: reportGrey, h: 1.4)),
              ),
            _card('3.2 Inter-state supplies', [
              ReportLine('$n inter-state invoice${n == 1 ? '' : 's'}',
                  'Taxable ${Money.inr(interStateTaxable)}'),
              ReportLine('IGST', Money.inr(interStateIgst), last: true),
            ]),
            _card('4. Input tax credit (ITC)', [
              ReportLine('From GST-registered suppliers', Money.inr(totalITC),
                  color: reportGreen),
              ReportLine('Not claimable', Money.inr(ineligibleItc),
                  color: reportGrey, last: inward.notRecordedBills == 0),
              if (inward.notRecordedBills > 0)
                ReportLine('Purchases with no GST recorded',
                    '${inward.notRecordedBills} bill${inward.notRecordedBills == 1 ? '' : 's'}',
                    color: const Color(0xFFB86A0A), last: true),
            ]),
            if (inward.notRecordedBills > 0)
              _reminder(
                  '${inward.notRecordedBills} purchase${inward.notRecordedBills == 1 ? '' : 's'} in $month '
                  '${inward.notRecordedBills == 1 ? 'has' : 'have'} no GST recorded, so no credit is counted for them.',
                  'See them',
                  () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => PurchasesScreen(
                              noGstMonth: DateTime(_year, _month))))),
            if (inward.noGstinBills > 0 && inward.noGstinTax > 0)
              _reminder(
                  '${Money.inr(inward.noGstinTax)} is not claimable: ${inward.noGstinBills} '
                  'bill${inward.noGstinBills == 1 ? '' : 's'} from a supplier with no GSTIN saved.',
                  'Add GSTIN',
                  () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const CRMScreen(initialTab: 1))),
                  amber: false),
            if (inward.noBillNoBills > 0)
              _reminder(
                  '${inward.noBillNoBills} bill${inward.noBillNoBills == 1 ? ' has' : 's have'} no supplier bill number, '
                  'so GSTR-2B cannot match ${inward.noBillNoBills == 1 ? 'it' : 'them'} '
                  '(${Money.inr(inward.noBillNoTax)} of credit). Add the number from the paper bill.',
                  null,
                  null,
                  amber: false),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
              child: Text(
                  [
                    'ITC is the GST each purchase bill saved, from GST-registered suppliers.',
                    if (inward.otherNote.isNotEmpty) inward.otherNote,
                  ].join(' '),
                  style: Bl.inter(12, c: reportGrey, h: 1.4)),
            ),
            Container(
              margin: const EdgeInsets.fromLTRB(18, 14, 18, 0),
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                  color: const Color(0xFFFFF6DD),
                  borderRadius: BorderRadius.circular(12)),
              child: Row(
                children: [
                  const BlIcon(
                      '<circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5v.5"/>',
                      size: 18,
                      color: Color(0xFF8A5A00)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                        'Figures are estimates. File the official GSTR-3B on the GST portal.',
                        style: Bl.inter(12.5,
                            c: const Color(0xFF8A5A00), h: 1.4)),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
