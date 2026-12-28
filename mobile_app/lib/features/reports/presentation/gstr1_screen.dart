import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/reports/data/gstr1_outward.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_widgets.dart';

/// "GSTR-1" (canvas): a month's outward supplies, split B2B / B2CL / B2CS.
/// Every figure is the server's (get_gstr1_outward): one entry per bill with
/// the GST it charged, the same rule as GSTR-3B 3.1 and the same figures as
/// the web. The automatic `INV-<sale>` invoice copies are never read.
class Gstr1Screen extends ConsumerStatefulWidget {
  const Gstr1Screen({super.key});

  @override
  ConsumerState<Gstr1Screen> createState() => _Gstr1ScreenState();
}

class _Gstr1ScreenState extends ConsumerState<Gstr1Screen> {
  int _year = shopNow().year;
  int _month = shopNow().month;
  int _tab = 0;

  DateTime get _from => DateTime(_year, _month, 1);
  DateTime get _to   => DateTime(_year, _month + 1, 0);

  Widget _cell(String label, double value) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label,
                style: Bl.inter(11, w: FontWeight.w500, c: reportGrey)),
            const SizedBox(height: 1),
            Text(Money.inr(value),
                style: Bl.tight(13.5, w: FontWeight.w600)),
          ],
        ),
      );

  Widget _invoiceCard(Gstr1Bill r, {required bool b2b}) {
    final interstate = !b2b || r.inter;
    final igst = r.igst;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      decoration: BoxDecoration(
          color: Bl.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFE6E5E3))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(r.invoiceNo.isEmpty ? 'Invoice' : r.invoiceNo,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.tight(14.5, w: FontWeight.w600)),
              ),
              if (interstate) ...[
                const SizedBox(width: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                      color: const Color(0xFFE4EEFF),
                      borderRadius: BorderRadius.circular(999)),
                  child: Text('Interstate',
                      style: Bl.tight(11,
                          w: FontWeight.w600,
                          ls: 0,
                          c: const Color(0xFF1D4E9E))),
                ),
              ],
              const Spacer(),
              Text(Money.inr(r.value),
                  style: Bl.tight(15, w: FontWeight.w700)),
            ],
          ),
          const SizedBox(height: 2),
          Text(
              [
                r.partyName.isEmpty ? 'Unknown' : r.partyName,
                if (b2b) r.gstin ?? '',
              ].where((s) => s.isNotEmpty).join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Bl.inter(12, c: reportGrey)),
          Container(
            margin: const EdgeInsets.only(top: 10),
            padding: const EdgeInsets.only(top: 10),
            decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: Bl.sep))),
            child: Row(
              children: [
                _cell('Taxable', r.taxable),
                if (interstate || igst > 0)
                  _cell('IGST', igst)
                else ...[
                  _cell('CGST', r.cgst),
                  _cell('SGST', r.sgst),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ReportPage(
      title: 'GSTR-1',
      range: DateTimeRange(start: _from, end: _to),
      reads: (p) => [reportGstr1OutwardProvider(p)],
      builder: (context, params, read) {
        final gstr1Async = read(reportGstr1OutwardProvider(params));
        final body = gstr1Async.when(
          loading: () => const SizedBox(height: 240, child: ReportLoading()),
          error: (e, _) => SizedBox(height: 240, child: ReportError(e)),
          data: (d) {
            final b2b = d.b2b;
            final b2cl = d.b2cl;
            final tax = d.totalTax;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ReportHero(
                  label: 'Taxable turnover',
                  value: Money.inr(d.taxable),
                  stats: [
                    ReportStat(Money.inr(tax), 'Tax'),
                    ReportStat('${d.bills}', 'Invoices'),
                    ReportStat('${b2b.length}', 'B2B invoices'),
                  ],
                ),
                if (d.note.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
                    child: Text(d.note,
                        style: Bl.inter(12, c: reportGrey, h: 1.4)),
                  ),
                if (_tab == 0) ...[
                  BlGroupHeader('B2B invoices', trailing: '${b2b.length}'),
                  if (b2b.isEmpty)
                    const BlEmpty(
                      icon: BlIcons.doc,
                      title: 'No B2B invoices this month',
                      message:
                          'Invoices to clients with a GSTIN appear here.',
                    ),
                  for (final r in b2b) _invoiceCard(r, b2b: true),
                ] else if (_tab == 1) ...[
                  BlGroupHeader('B2C large invoices',
                      trailing: '${b2cl.length}'),
                  if (b2cl.isEmpty)
                    const BlEmpty(
                      icon: BlIcons.doc,
                      title: 'No B2C large invoices this month',
                      message:
                          'Interstate invoices over ₹2,50,000 to clients without a GSTIN appear here.',
                    ),
                  for (final r in b2cl) _invoiceCard(r, b2b: false),
                ] else ...[
                  const BlGroupHeader('B2C small · all together'),
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
                    decoration: BoxDecoration(
                        color: Bl.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFFE6E5E3))),
                    child: Column(
                      children: [
                        ReportLine('Taxable value', Money.inr(d.b2csTaxable)),
                        ReportLine('CGST', Money.inr(d.b2csCgst)),
                        ReportLine('SGST', Money.inr(d.b2csSgst)),
                        ReportLine('IGST', Money.inr(d.b2csIgst)),
                        ReportLine(
                            'Total tax',
                            Money.inr(d.b2csCgst + d.b2csSgst + d.b2csIgst),
                            total: true),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        );
        return Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 20),
                children: [
                  ReportMonthBar(
                      year: _year,
                      month: _month,
                      onChanged: (y, m) => setState(() {
                            _year = y;
                            _month = m;
                          })),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                    child: BlSegmented(
                      labels: const ['B2B', 'B2CL', 'B2CS'],
                      index: _tab,
                      onChanged: (i) => setState(() => _tab = i),
                    ),
                  ),
                  body,
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const BlButton('Export JSON', kind: BlButtonKind.soft),
                  const SizedBox(height: 8),
                  Text('Export is on the web app for now.',
                      textAlign: TextAlign.center,
                      style: Bl.inter(12, c: Bl.mute)),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
