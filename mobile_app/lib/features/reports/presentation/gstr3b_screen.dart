import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_reads.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_widgets.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_load_failed.dart';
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
  int _year = shopNow().year;
  int _month = shopNow().month;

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
      reads: (p) => [
        reportGstr3bOutwardProvider(p),
        reportGstr3bInwardProvider(p),
        reportGstr3bSetoffProvider(p),
      ],
      builder: (context, params, read) {
        final outwardAsync = read(reportGstr3bOutwardProvider(params));
        final inwardAsync = read(reportGstr3bInwardProvider(params));
        final setoffAsync = read(reportGstr3bSetoffProvider(params));
        final bar = ReportMonthBar(
            year: _year,
            month: _month,
            onChanged: (y, m) => setState(() {
                  _year = y;
                  _month = m;
                }));

        // One state for the whole screen (drawing boards D and E). Any read
        // failed: the error card, no figures. Not all back yet: one skeleton.
        final failedAsync = [outwardAsync, inwardAsync, setoffAsync]
            .where((a) => a.hasError)
            .firstOrNull;
        if (failedAsync != null) {
          return Column(children: [
            bar,
            Expanded(
              child: ReportLoadFailed(
                key: const Key('gstr3b-load-failed'),
                error: failedAsync.error!,
                stack: failedAsync.stackTrace,
                what: 'GSTR-3B',
                tenantId: params.tenantId,
                onRetry: ReportReads.retryOf(context)!,
              ),
            ),
          ]);
        }
        if (!outwardAsync.hasValue ||
            !inwardAsync.hasValue ||
            !setoffAsync.hasValue ||
            outwardAsync.isLoading ||
            inwardAsync.isLoading ||
            setoffAsync.isLoading) {
          return Column(
              children: [bar, const Expanded(child: _Gstr3bSkeleton())]);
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
        final ineligibleItc = inward.ineligible;

        // ── The sum, from the server set-off (get_gstr3b_setoff) ──────────────────
        // Credit is set off head by head (Sec 49 / Rule 88A): CGST credit never
        // pays SGST and the other way round. The card shows the credit USED;
        // what is left over sits apart, outside the sum. Tax − used = net,
        // all three from the one answer.
        final salesTax = setoff.liabilityTotal;
        final itcUsed = setoff.paidViaItcTotal;
        final netTaxDue = setoff.cashTotal;
        final claimable = setoff.creditTotal;
        final leftOver = setoff.leftoverTotal;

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
                  ReportLine('Tax on your sales', Money.inr(salesTax)),
                  ReportLine('GST on purchases used this month',
                      '− ${Money.inr(itcUsed)}',
                      color: reportGreen),
                  ReportLine('Net tax to pay', Money.inr(netTaxDue),
                      total: true),
                ],
              ),
            ),
            if (leftOver > 0)
              Container(
                key: const Key('gstr3b-left-over'),
                margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
                decoration: BoxDecoration(
                    color: Bl.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFE6E5E3))),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text('Purchase GST left over for next month',
                              style: Bl.inter(13.5, c: Bl.ink2, h: 1.3)),
                        ),
                        const SizedBox(width: 10),
                        Text(Money.inr(leftOver),
                            style: Bl.tight(13.5,
                                w: FontWeight.w600, ls: 0, c: reportGreen)),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                        '${Money.inr(claimable)} claimable − ${Money.inr(itcUsed)} used this month. '
                        "Not part of this month's sum.",
                        style: Bl.inter(12, c: reportGrey, h: 1.4)),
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
              ReportLine('Claimable, from GST-registered suppliers',
                  Money.inr(claimable),
                  color: reportGreen),
              ReportLine("Used against this month's tax",
                  '− ${Money.inr(itcUsed)}'),
              if (leftOver > 0)
                ReportLine('Left over for next month', Money.inr(leftOver),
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

/// Board E: one loading state for the whole screen until all three reads
/// are back. Grey bars only, no figures.
class _Gstr3bSkeleton extends StatelessWidget {
  const _Gstr3bSkeleton();

  static Widget _bar(double w, double h, {double r = 6}) => Container(
        width: w,
        height: h,
        decoration: BoxDecoration(
            color: const Color(0xFFF1F1F0),
            borderRadius: BorderRadius.circular(r)),
      );

  static Widget _rows(int n, {bool title = false}) => Container(
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
        decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFE6E5E3))),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (title) ...[_bar(110, 10), const SizedBox(height: 12)],
            for (var i = 0; i < n; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(children: [
                  _bar(120, 10),
                  const Spacer(),
                  _bar(64, 10),
                ]),
              ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) => Semantics(
        key: const Key('gstr3b-loading'),
        label: 'Loading GSTR-3B',
        child: ListView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            const SizedBox(height: 16),
            Center(child: _bar(140, 12)),
            const SizedBox(height: 12),
            Center(child: _bar(180, 34, r: 10)),
            Container(
              margin: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              decoration: BoxDecoration(
                  color: Bl.tile, borderRadius: BorderRadius.circular(16)),
              child: Column(children: [
                for (var i = 0; i < 3; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(children: [
                      _bar(120, 10),
                      const Spacer(),
                      _bar(64, 10),
                    ]),
                  ),
              ]),
            ),
            _rows(4, title: true),
            _rows(3, title: true),
          ],
        ),
      );
}
