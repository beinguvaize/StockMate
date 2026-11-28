import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/widgets/aging_report_view.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_widgets.dart';
import 'package:mobile_app/features/reports/utils/financial_calcs.dart';
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';

const _apCreditMethods = {'CREDIT', 'ON_CREDIT', 'UNPAID', 'DUE'};

/// Days a credit bill is given before it counts as overdue.
const kApTermsDays = 30;

/// The report's bills: credit purchases with something still unpaid, each at
/// what is still unpaid on it (supplierBillUnpaid, the Suppliers screens'
/// rule), aged from bill date + [kApTermsDays]. A settled bill is left out.
List<AgedDoc> apAgedDocs(List<Map<String, dynamic>> purchases) {
  final aged = <AgedDoc>[];
  for (final p in purchases) {
    final method =
        (p['payment_type'] as String?)?.toUpperCase() ?? '';
    if (!_apCreditMethods.contains(method)) continue;
    // What is still unpaid on the bill (the Suppliers screens' rule,
    // party_aging.dart); a settled bill is not money to pay.
    final amt = supplierBillUnpaid(p);
    if (amt <= kSettled) continue;
    final dateStr = p['date'] as String?;
    final billDate =
        dateStr != null ? DateTime.tryParse(dateStr) : DateTime.now();
    final impliedDue = (billDate ?? DateTime.now())
        .add(const Duration(days: kApTermsDays));
    final daysOverdue = daysBetween(impliedDue);
    final bucket = getAgingBucket(daysOverdue);
    aged.add(AgedDoc(
      partyId: p['supplier_id'] as String? ?? '',
      partyName: p['supplier_name'] as String? ?? 'Unknown',
      docNo: '',
      amount: amt,
      bucket: bucket,
      daysOverdue: daysOverdue,
      date: billDate,
    ));
  }
  return aged;
}

/// "Money to Pay" (canvas): credit purchases made in the period, by how
/// overdue they are.
class ApAgingScreen extends ConsumerStatefulWidget {
  const ApAgingScreen({super.key});

  @override
  ConsumerState<ApAgingScreen> createState() => _ApAgingScreenState();
}

class _ApAgingScreenState extends ConsumerState<ApAgingScreen> {
  // 90 days, not 30: a bill older than the range drops out of the report,
  // and a short default would hide the oldest dues.
  DateTimeRange _range = reportLastDays(90);

  @override
  Widget build(BuildContext context) {
    return ReportPage(
      title: 'Money to Pay',
      range: _range,
      builder: (context, params) {
        final purchasesAsync = ref.watch(reportPurchasesProvider(params));
        if (purchasesAsync.hasError && !purchasesAsync.hasValue) {
          return ReportError(purchasesAsync.error!);
        }
        if (!purchasesAsync.hasValue) return const ReportLoading();
        final purchases = purchasesAsync.value ?? [];

        final aged = apAgedDocs(purchases);

        return AgingReportView(
          docs: aged,
          range: _range,
          onRangeChanged: (r) => setState(() => _range = r),
          heroLabel: 'To pay',
          partyTab: 'By supplier',
          docTab: 'By bill',
          docNoun: 'bill',
          dateWord: 'Billed',
          note: 'Counted from bill date + $kApTermsDays days to pay.',
          emptyTitle: 'Nothing to pay',
        );
      },
    );
  }
}
