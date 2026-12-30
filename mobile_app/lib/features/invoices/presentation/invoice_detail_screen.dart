import 'package:flutter/material.dart';
import 'package:mobile_app/core/utils/amount_words.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/core/sync/bill_guard.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart' show waitingBillIdsProvider, minuteTickProvider, minutesUntil;
import 'package:mobile_app/core/utils/money.dart';
import 'package:flutter/services.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/sales/presentation/sales_view.dart' show methodLabel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/feature_gate.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart' show blKebabIcon;
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/features/sales/presentation/bill_actions.dart';
import 'package:mobile_app/core/theme/colors.dart';
import 'package:mobile_app/features/invoices/data/client_bill_payment.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:mobile_app/features/invoices/data/bill_payment_notes.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/returns/presentation/sales_return_form_screen.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart'
    show isPendingDispatch, kReturnBeforeDispatchText;
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/core/widgets/upi_qr_sheet.dart';
import 'package:mobile_app/core/supabase/client.dart' as sb;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:mobile_app/core/print/web_print_service.dart';
import 'package:mobile_app/core/print/pos_receipt_pdf.dart' as pos_pdf;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;

// ─── Line item ────────────────────────────────────────────────────────────────
// Shared with add_sale_screen.dart's checkout fallback — see core/print/pos_receipt_pdf.dart.
typedef _Item = pos_pdf.PdfLineItem;
List<_Item> _parseItems(Invoice invoice) => pos_pdf.parsePdfItems(invoice);
String _fmtAmount(double v) => pos_pdf.fmtReceiptAmount(v);

String _fmtDate(String? iso) {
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

// ignore: unused_element
String _computeDueDateStr(String? iso) {
  if (iso == null) return '—';
  try {
    final d = DateTime.parse(iso).add(const Duration(days: 15));
    const m = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
    ];
    return '${d.day} ${m[d.month - 1]} ${d.year}';
  } catch (_) {
    return '—';
  }
}

// ─── Screen ───────────────────────────────────────────────────────────────────

/// How "Record payment" on a bill is saved.
enum BillPaymentRoute {
  /// A client's credit bill: settle_client_payment for this bill, under an id
  /// kept until the server confirms (a resend cannot record it twice).
  clientReceipt,

  /// Any other bill with a sale: settle_sale_payment on the server.
  server,

  /// An old invoice with no sale behind it.
  legacyInvoice,
}

BillPaymentRoute billPaymentRoute(Map<String, dynamic>? saleRow) {
  if (saleRow == null) return BillPaymentRoute.legacyInvoice;
  final method = ((saleRow['paymentMethod'] as String?) ?? '').toUpperCase();
  final client = saleRow['shopId'] as String?;
  return method == 'CREDIT' && client != null
      ? BillPaymentRoute.clientReceipt
      : BillPaymentRoute.server;
}

/// What the A4 the phone draws needs from the bill; the invoices table keeps
/// neither the discount nor that it was a delivery.
typedef A4BillFacts = ({double discount, bool? gstAfter, bool delivery});

/// From what this screen already has: this row, the bill read when the
/// screen opened, else the sales list in memory. Never a read of its own.
/// Unknown: null, and the A4 prints as it did.
Future<A4BillFacts?> a4FactsOf(WidgetRef ref, Invoice invoice) async {
  if (invoice.discount > 0) {
    return (discount: invoice.discount, gstAfter: invoice.gstAfterDiscount, delivery: false);
  }
  final saleId = invoice.saleId;
  if (saleId == null) return null;
  final listed = !ref.exists(recentSalesProvider)
      ? null
      : ref.read(recentSalesProvider).valueOrNull?.where((s) => s.id == saleId && s.discount != null).firstOrNull;
  if (ref.exists(billFactsProvider(saleId))) {
    try {
      final f = await ref.read(billFactsProvider(saleId).future).timeout(const Duration(seconds: 8));
      if (f != null) return (discount: f.discount, gstAfter: f.gstAfterDiscount, delivery: f.delivery);
    } catch (e) {
      debugPrint('[print] the bill discount is not known: $e');
    }
  }
  return listed == null
      ? null
      : (discount: listed.discount!, gstAfter: listed.gstAfterDiscount, delivery: listed.isDelivery);
}

class InvoiceDetailScreen extends ConsumerWidget {
  final Invoice invoice;
  const InvoiceDetailScreen({super.key, required this.invoice});

  double _clientOutstanding(WidgetRef ref) {
    final cid = invoice.clientId;
    if (cid == null || cid.isEmpty) return 0.0;
    final cs = ref.read(clientsProvider).valueOrNull ?? const [];
    for (final c in cs) {
      if (c.id == cid) return c.outstandingBalance ?? 0.0;
    }
    return 0.0;
  }

  void _onRecordPayment(BuildContext context, WidgetRef ref) {
    final pm = (invoice.paymentMethod ?? '').toUpperCase();
    final ps = invoice.paymentStatus.toUpperCase();
    final isUpiFailed =
        pm == 'UPI' && (ps == 'VOIDED' || ps == 'FAILED' || ps == 'PENDING');
    if (isUpiFailed) {
      _retryUpiPayment(context, ref, invoice);
    } else {
      _showPaymentSheet(context, ref);
    }
  }

  static const _shareIcon = '<path d="M12 15V4M8 8l4-4 4 4M5 14v5h14v-5"/>';
  static const _printIcon =
      '<path d="M7 9V4h10v5M7 17H5v-6h14v6h-2M8 14h8v6H8z"/>';

  Widget _kv(String k, String v,
          {bool strong = false, Color? valueColor, bool divider = true}) =>
      Container(
        padding: const EdgeInsets.symmetric(vertical: 7),
        decoration: divider
            ? const BoxDecoration(
                border: Border(bottom: BorderSide(color: Bl.sep)))
            : null,
        child: Row(
          children: [
            Expanded(
              child: Text(k,
                  style: Bl.inter(13.5,
                      w: strong ? FontWeight.w600 : FontWeight.w500,
                      c: strong ? Bl.ink : Bl.body)),
            ),
            Text(v,
                style: Bl.tight(14,
                    w: strong ? FontWeight.w700 : FontWeight.w600,
                    c: valueColor ?? Bl.ink)),
          ],
        ),
      );

  Widget _linkRow(String title, String sub,
          {VoidCallback? onTap, String? action}) =>
      BlTap(
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
              color: Bl.tile, borderRadius: BorderRadius.circular(14)),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Bl.tight(13.5, w: FontWeight.w600)),
                    const SizedBox(height: 1),
                    Text(sub,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Bl.inter(12, c: const Color(0xFF7A8088))),
                  ],
                ),
              ),
              if (action != null)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(action,
                      style:
                          Bl.tight(13, w: FontWeight.w600, c: Bl.amberDeep)),
                ),
              if (onTap != null)
                const Padding(
                  padding: EdgeInsets.only(left: 6),
                  child: BlIcon(BlIcons.chevronRight,
                      size: 16, color: Color(0xFFB8BCC2)),
                ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(businessProfileProvider).asData?.value;
    final isInv = invoice.id.startsWith('INV-');
    final isSale = invoice.id.startsWith('SAL-');
    final isPaid = invoice.paymentStatus == 'PAID';
    final isPartial = invoice.paymentStatus == 'PARTIAL';
    final items = _parseItems(invoice);
    final total = invoice.grandTotal;
    final paid = invoice.paidAmount.clamp(0, total).toDouble();
    final clientOwes = _clientOutstanding(ref);
    final linked = invoice.linkedInvoiceIdFromSale;
    final hasLinked = linked != null && linked.isNotEmpty;

    final (String badge, Color badgeFg, Color badgeBg) = isPaid
        ? ('Paid', const Color(0xFF17663A), const Color(0xFFE3F5EA))
        : isPartial
            ? ('Partial', const Color(0xFF8A5A00), const Color(0xFFFFF1C9))
            // Not paid yet: grey "Pending" (boards 09, 12, 13).
            : ('Pending', const Color(0xFF6E737A), const Color(0xFFEFEEEC));

    final cgst = invoice.cgstAmount ?? 0.0;
    final sgst = invoice.sgstAmount ?? 0.0;
    final igst = invoice.igstAmount ?? 0.0;
    final hasTax = cgst + sgst + igst > 0;
    final taxable = invoice.taxableAmount ??
        items.fold<double>(0.0, (s, i) => s + i.lineTotal);
    final received = invoice.amountReceived ?? 0;
    final over = received - total;

    final irnStatus = invoice.irnStatus ?? 'NONE';
    final irnLine = switch (irnStatus) {
      'SUCCESS' =>
        'Generated · ${invoice.irn?.substring(0, invoice.irn!.length.clamp(0, 16)) ?? ''}…',
      'PENDING' => 'Queued for NIC',
      'PROCESSING' => 'Worker processing…',
      'FAILED' => 'Failed. Retry available',
      _ => 'Not generated',
    };
    final irnCanRun = irnStatus == 'NONE' ||
        irnStatus == 'FAILED' ||
        irnStatus == 'NOT_APPLICABLE';

    final canReturn = invoice.items != null && invoice.items!.isNotEmpty;

    // Waiting on this phone (send_bills_mode, sync-11): marked, Print and
    // Share closed until it is on the server, with Send now. When the send
    // lands the id leaves the set and this screen is back to normal.
    final saleKey = invoice.saleId ?? invoice.id;
    final waiting =
        (ref.watch(waitingBillIdsProvider).valueOrNull ?? const <String>{})
            .contains(saleKey);

    // A Delivery bill made on the web and not dispatched yet: the server
    // refuses a return on it (RETURN_BEFORE_DISPATCH, 20270193), so the
    // button is not offered and the reason is shown. A sale row carries the
    // status; an invoices-table row is looked up by its bill. Unknown = as
    // before (the server's refusal is the backstop).
    final lookupId = invoice.fulfillmentStatus == null && !waiting && canReturn
        ? (isSale ? invoice.id : invoice.saleId)
        : null;
    final fulfillment = invoice.fulfillmentStatus ??
        (lookupId == null
            ? null
            : ref.watch(billFulfillmentProvider(lookupId)).valueOrNull);
    final returnHeld = canReturn && isPendingDispatch(fulfillment);
    final sendAt = waiting ? ref.watch(billSenderProvider).nextSendAt : null;
    final now = waiting
        ? (ref.watch(minuteTickProvider).valueOrNull ?? DateTime.now())
        : DateTime.now();

    // The bill behind this screen, when it can be corrected from here.
    final ctxT = ref.watch(tenantContextProvider).valueOrNull;
    final billSaleId = isSale ? invoice.id : invoice.saleId;
    final mayEdit = ctxT != null &&
        canEdit('sales', roles: ctxT.roles, permissions: ctxT.permissions);
    final billTarget = !mayEdit || billSaleId == null
        ? null
        : BillTarget(
            saleId: billSaleId,
            name: invoice.displayNumber,
            clientId: (invoice.clientId ?? '').isEmpty ? null : invoice.clientId,
            clientName: invoice.isWalkIn ? null : invoice.clientName,
            isGstInvoice: isGstTaxInvoice(
                    saleId: billSaleId, invoiceId: isInv ? invoice.id : null) ||
                (isSale && isGstTaxInvoice(saleId: billSaleId, invoiceId: linked)),
            hasIrn: irnBlocks(invoice.irn, invoice.irnStatus),
            waiting: waiting,
          );

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            BlBackHeader(
              title: invoice.displayNumber,
              trailing: Opacity(
                opacity: waiting ? 0.35 : 1,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    BlRoundButton(_shareIcon,
                        label: isInv ? 'Share invoice' : 'Share receipt',
                        onTap: waiting
                            ? null
                            : () => isInv
                                ? _share(context, profile, a4FactsOf(ref, invoice))
                                : _sharePosReceipt(context, profile)),
                    BlRoundButton(_printIcon,
                        label: isInv ? 'Print invoice' : 'Print receipt',
                        onTap: waiting
                            ? null
                            : () => isInv
                                ? _print(context, profile, a4FactsOf(ref, invoice))
                                : _printPosReceipt(context, profile)),
                    // Edit bill / Delete bill, for staff who can edit sales.
                    if (billTarget != null)
                      Builder(
                        builder: (anchor) => BlRoundButton(blKebabIcon,
                            label: 'Bill actions',
                            onTap: () async {
                              final gone = await openBillMenu(context, ref,
                                  anchor: anchor, bill: billTarget);
                              if (gone && context.mounted) {
                                Navigator.of(context).maybePop();
                              }
                            }),
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: BlEntrance.all([
                    // ── Total, how much is paid, when it is due ──────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                    '${isInv ? 'Tax invoice' : invoice.docKind} · ${profile?.name ?? 'Your business'}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Bl.inter(13, w: FontWeight.w500)),
                              ),
                              const SizedBox(width: 8),
                              if (waiting) ...[
                                Container(
                                  key: const Key('bill-not-sent-yet'),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 2),
                                  decoration: BoxDecoration(
                                      color: const Color(0xFFFFF1C9),
                                      borderRadius: BorderRadius.circular(999)),
                                  child: Text(SyncStrings.notSentYet,
                                      style: Bl.tight(11,
                                          w: FontWeight.w600,
                                          ls: 0,
                                          c: const Color(0xFF8A5A00))),
                                ),
                                const SizedBox(width: 8),
                              ],
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 2),
                                decoration: BoxDecoration(
                                    color: badgeBg,
                                    borderRadius: BorderRadius.circular(999)),
                                child: Text(badge,
                                    style: Bl.tight(11,
                                        w: FontWeight.w600, ls: 0, c: badgeFg)),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Text('₹${_fmtAmount(total)}',
                              style: Bl.tight(36,
                                  w: FontWeight.w700, ls: -0.04, h: 1.05)),
                          const SizedBox(height: 12),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: LinearProgressIndicator(
                              value: total <= 0 ? 0 : paid / total,
                              minHeight: 6,
                              backgroundColor: const Color(0xFFEFEEEC),
                              color: const Color(0xFF1E9E5A),
                              semanticsLabel: 'Paid so far',
                            ),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                    'Paid ₹${_fmtAmount(paid)} · balance ₹${_fmtAmount(invoice.outstanding)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Bl.inter(12, w: FontWeight.w500)),
                              ),
                              Text(
                                  invoice.dueDate != null && !isPaid
                                      ? 'Due ${_fmtDate(invoice.dueDate)}'
                                      : _fmtDate(invoice.invoiceDate),
                                  style: Bl.inter(12, w: FontWeight.w500)),
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (waiting)
                      _WaitingBlock(
                        minutes: sendAt == null ? null : minutesUntil(sendAt, now),
                        onSend: () => ensureBillOnServer(context, saleKey),
                      ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                      child: Row(
                        children: [
                          for (final (label, value) in [
                            ('Bill to', invoice.displayClientName),
                            (
                              'Payment',
                              methodLabel(invoice.paymentMethod ?? 'CASH')
                            ),
                          ]) ...[
                            if (label == 'Payment') const SizedBox(width: 8),
                            Expanded(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 9),
                                decoration: BoxDecoration(
                                    color: Bl.tile,
                                    borderRadius: BorderRadius.circular(12)),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(label,
                                        style: Bl.inter(11.5,
                                            w: FontWeight.w500,
                                            c: const Color(0xFF7A8088))),
                                    const SizedBox(height: 2),
                                    Text(value,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Bl.tight(14,
                                            w: FontWeight.w600)),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),

                    // ── Items ────────────────────────────────────────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 16, 18, 4),
                      child: Row(
                        children: [
                          Expanded(child: Text('ITEMS', style: Bl.eyebrow)),
                          Text('${items.length}', style: Bl.eyebrow),
                        ],
                      ),
                    ),
                    if (items.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 8, 18, 8),
                        child: Text('No item details',
                            style: Bl.inter(13, c: Bl.mute)),
                      )
                    else
                      Column(
                        children: [
                          for (final item in items)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 18, vertical: 8),
                              decoration: const BoxDecoration(
                                  border: Border(
                                      bottom: BorderSide(color: Bl.sep))),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(item.name,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: Bl.tight(14,
                                                w: FontWeight.w600)),
                                        const SizedBox(height: 1),
                                        Text(
                                            '${_qtyText(item.qty)} × ₹${_fmtAmount(item.price)}',
                                            style: Bl.inter(12,
                                                c: const Color(0xFF7A8088))),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Text('₹${_fmtAmount(item.lineTotal)}',
                                      style: Bl.tight(14,
                                          w: FontWeight.w600)),
                                ],
                              ),
                            ),
                        ],
                      ),

                    // ── Tax and totals ───────────────────────────────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
                      child: Column(
                        children: [
                          if (hasTax) ...[
                            _kv('Taxable amount', '₹${_fmtAmount(taxable)}'),
                            if (igst == 0) ...[
                              _kv('CGST', '₹${_fmtAmount(cgst)}'),
                              _kv('SGST', '₹${_fmtAmount(sgst)}'),
                            ] else
                              _kv('IGST', '₹${_fmtAmount(igst)}'),
                          ],
                          _kv('Total', '₹${_fmtAmount(total)}', strong: true),
                          if (invoice.paidAmount > 0) ...[
                            _kv('Paid on this bill',
                                '₹${_fmtAmount(invoice.paidAmount)}'),
                            if (received > 0) ...[
                              _kv('Amount received',
                                  '₹${_fmtAmount(received)}'),
                              if (over > 0.5)
                                _kv(
                                    (invoice.paymentMethod ?? '')
                                                .toUpperCase() ==
                                            'CREDIT'
                                        ? 'Credited to account'
                                        : 'Paid over this bill',
                                    '₹${_fmtAmount(over)}'),
                            ],
                            if (invoice.outstanding > 0.5)
                              _kv('Balance due (this bill)',
                                  '₹${_fmtAmount(invoice.outstanding)}'),
                          ],
                          if (clientOwes > 0.5)
                            _kv(
                                '${invoice.displayClientName} owes in total',
                                '₹${_fmtAmount(clientOwes)}',
                                valueColor: Bl.redDeep,
                                divider: false),
                        ],
                      ),
                    ),

                    // ── Other things you can do with this bill ───────────
                    if (isInv)
                      _linkRow(
                        'E-invoice IRN',
                        invoice.ackNo != null
                            ? '$irnLine\nAck: ${invoice.ackNo} · ${invoice.ackDate ?? ''}'
                            : irnLine,
                        onTap:
                            irnCanRun ? () => _enqueueIrn(context, ref) : null,
                        action: irnCanRun
                            ? (irnStatus == 'FAILED' ? 'Retry' : 'Generate')
                            : null,
                      ),
                    if (isSale && !hasLinked && waiting)
                      _linkRow('GST invoice', SyncStrings.gstAfterSend),
                    if (isSale && !hasLinked && !waiting)
                      _linkRow('GST invoice',
                          'Issue a tax invoice for this sale',
                          onTap: () => _convertToInvoice(context, ref)),
                    if (isSale && hasLinked)
                      _linkRow('GST invoice', 'Issued · $linked'),
                    if (isInv)
                      _linkRow('Counter receipt', 'Print the small receipt',
                          onTap: () => _printPosReceipt(context, profile)),
                    if (isInv)
                      _linkRow('Share receipt', 'Send the small receipt',
                          onTap: () => _sharePosReceipt(context, profile)),
                  ]),
                ),
              ),
            ),
            if (waiting)
              Padding(
                key: const Key('bill-waiting-dock'),
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Opacity(
                      opacity: 0.45,
                      child: Row(children: [
                        Expanded(
                            child: BlButton(SyncStrings.print,
                                kind: BlButtonKind.soft)),
                        const SizedBox(width: 8),
                        Expanded(
                            child: BlButton(SyncStrings.share,
                                kind: BlButtonKind.soft)),
                      ]),
                    ),
                    const SizedBox(height: 8),
                    Text(SyncStrings.printShareLater,
                        textAlign: TextAlign.center,
                        style: Bl.inter(12, c: const Color(0xFF7A8088))),
                  ],
                ),
              )
            else if (canReturn || !isPaid)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        // Not dispatched yet: closed, like Print and Share on
                        // a bill still waiting on this phone (no tap).
                        if (returnHeld)
                          Expanded(
                            child: Opacity(
                              key: const Key('bill-return-held'),
                              opacity: 0.45,
                              child: BlButton('Process return',
                                  kind: BlButtonKind.soft),
                            ),
                          )
                        else if (canReturn)
                          Expanded(
                            child: BlButton('Process return',
                                kind: BlButtonKind.soft,
                                onTap: () => Navigator.push(
                                      context,
                                      MaterialPageRoute(
                                        builder: (_) => SalesReturnFormScreen(
                                            invoice: invoice),
                                      ),
                                    )),
                          ),
                        if (canReturn && !isPaid) const SizedBox(width: 8),
                        if (!isPaid)
                          Expanded(
                            child: BlButton('Record payment',
                                onTap: () => _onRecordPayment(context, ref)),
                          ),
                      ],
                    ),
                    if (returnHeld) ...[
                      const SizedBox(height: 8),
                      Text(kReturnBeforeDispatchText,
                          textAlign: TextAlign.center,
                          style: Bl.inter(12, c: const Color(0xFF7A8088))),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _share(BuildContext context, BusinessProfile? profile,
      Future<A4BillFacts?> facts) async {
    // The bill on the server first (a waiting bill, or a sale queued at
    // once). Still on this phone: print from this phone, not the web layout.
    final onServer = await ensureBillForPrint(context, invoice.saleId ?? invoice.id);
    if (onServer == false) return;
    try {
      // Prefer web-rendered template for pixel parity. Fall back to local
      // pw builder if offscreen WebView fails (no session, dev env, etc.).
      Uint8List? bytes;
      try {
        // Still on this phone: the local layout below, no web wait.
        bytes = onServer == true ? await WebPrintService.renderInvoicePdf(invoice.id) : null;
      } catch (e) {
        debugPrint('[print] web render failed, fallback to local: $e');
        // Surface the reason so silent layout mismatches between web
        // and mobile can be diagnosed by the user instead of being
        // hidden behind a "looks different" complaint.
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Printed using standard layout (offline-friendly).'),
            backgroundColor: AppColors.secondary,
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ));
        }
      }
      bytes ??= await buildA4Pdf(profile, await facts);
      await Printing.sharePdf(
          bytes: bytes,
          filename: 'invoice-${invoice.id.substring(0, 8)}.pdf');
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $e'), backgroundColor: AppColors.danger));
      }
    }
  }

  Future<void> _print(BuildContext context, BusinessProfile? profile,
      Future<A4BillFacts?> facts) async {
    // The bill on the server first (a waiting bill, or a sale queued at
    // once). Still on this phone: print from this phone, not the web layout.
    final onServer = await ensureBillForPrint(context, invoice.saleId ?? invoice.id);
    if (onServer == false) return;
    try {
      Uint8List? bytes;
      try {
        // Still on this phone: the local layout below, no web wait.
        bytes = onServer == true ? await WebPrintService.renderInvoicePdf(invoice.id) : null;
      } catch (e) {
        debugPrint('[print] web render failed, fallback to local: $e');
        // Surface the reason so silent layout mismatches between web
        // and mobile can be diagnosed by the user instead of being
        // hidden behind a "looks different" complaint.
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Printed using standard layout (offline-friendly).'),
            backgroundColor: AppColors.secondary,
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ));
        }
      }
      bytes ??= await buildA4Pdf(profile, await facts);
      // GST invoice = A4. Without an explicit format the system dialog
      // defaults to Letter, which crops the right edge of an A4 sheet.
      await Printing.layoutPdf(
        onLayout: (_) async => bytes!,
        format: PdfPageFormat.a4,
      );
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $e'), backgroundColor: AppColors.danger));
      }
    }
  }

  Future<void> _sharePosReceipt(BuildContext context, BusinessProfile? profile) async {
    // The bill on the server first (a waiting bill, or a sale queued at
    // once). Still on this phone: print from this phone, not the web layout.
    final onServer = await ensureBillForPrint(context, invoice.saleId ?? invoice.id);
    if (onServer == false) return;
    try {
      Uint8List? bytes;
      try {
        // POS receipt embed expects sale id. Use back-link saleId when
        // present (GST-invoice rows), else fall back to id (raw sale).
        // Still on this phone: the local layout below, no web wait.
        bytes = onServer == true
            ? await WebPrintService.renderReceiptPdf(invoice.saleId ?? invoice.id)
            : null;
      } catch (e) {
        debugPrint('[print] web render failed, fallback to local: $e');
        // Surface the reason so silent layout mismatches between web
        // and mobile can be diagnosed by the user instead of being
        // hidden behind a "looks different" complaint.
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Printed using standard layout (offline-friendly).'),
            backgroundColor: AppColors.secondary,
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ));
        }
      }
      bytes ??= await _buildPosReceiptPdf(profile);
      await Printing.sharePdf(
          bytes: bytes,
          filename: 'receipt-${invoice.id.substring(0, 8)}.pdf');
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $e'), backgroundColor: AppColors.danger));
      }
    }
  }

  Future<void> _enqueueIrn(BuildContext context, WidgetRef ref) async {
    // The bill on the server first (a waiting bill, or a sale queued at once).
    if (!await ensureBillOnServer(context, invoice.saleId ?? invoice.id)) return;
    try {
      final supabase = Supabase.instance.client;
      final userId = supabase.auth.currentUser?.id;
      if (userId == null) return;

      final result = await supabase.rpc('enqueue_irn_request', params: {
        'p_invoice_id': invoice.id,
        'p_user_id':    userId,
      });
      final data = (result is Map) ? Map<String, dynamic>.from(result) : {};
      final already = data['already_existed'] == true;

      try { ref.invalidate(invoicesProvider); } catch (_) {}

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(already ? 'IRN request already queued' : 'IRN request queued'),
          backgroundColor: AppColors.secondary,
          behavior: SnackBarBehavior.floating,
        ));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text((isUnclearFailure(e) ? writeFailureText(e, where: 'the IRN status') : 'IRN request failed: ${writeFailureText(e)}')),
          backgroundColor: AppColors.danger,
          duration: const Duration(seconds: 6),
        ));
      }
    }
  }

  Future<void> _convertToInvoice(BuildContext context, WidgetRef ref) async {
    // The bill on the server first (a waiting bill, or a sale queued at once).
    if (!await ensureBillOnServer(context, invoice.saleId ?? invoice.id)) return;
    if (!context.mounted) return;
    // Open form sheet to collect client info + GSTIN.
    // ANY sale (walk-in or named) can be converted — we collect everything
    // we need to issue a GST tax invoice at this moment.
    final result = await showBlSheet<Map<String, String?>?>(
      context: context,
      builder: (_) => _ConvertSheet(invoice: invoice),
    );
    if (result == null) return; // cancelled
    if (!context.mounted) return; // widget unmounted while sheet was open

    await _runConvertRpc(context, ref, result);
  }

  Future<void> _runConvertRpc(
      BuildContext context, WidgetRef ref, Map<String, String?> form) async {
    try {
      final supabase = Supabase.instance.client;
      final userId = supabase.auth.currentUser?.id;
      if (userId == null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Not signed in')));
        }
        return;
      }

      // Auto-create a clients row when the sale has no linked client (walk-in)
      // and we now have full GST customer info. Future sales to the same
      // customer can then link directly. Skip silently on any DB error —
      // invoice still goes through.
      String? clientId = invoice.clientId;
      if ((clientId == null || clientId.isEmpty) &&
          (form['gstin'] ?? '').isNotEmpty) {
        try {
          // tenant_id required — server default points at seed tenant which
          // RLS hides from this user. id is NOT NULL with no default.
          final tenantId = ref.read(tenantContextProvider).valueOrNull?.tenantId;
          if (tenantId != null) {
            final newClientId = newId('CLI');
            final inserted = await supabase.from('clients').insert({
              'id':                newClientId,
              'tenant_id':         tenantId,
              'name':              form['name'],
              'phone':             form['phone'],
              'address':           form['address'],
              'gst_no':            form['gstin'],
              'state':             form['placeOfSupply'],
              'outstanding_balance': 0,
            }).select('id').maybeSingle();
            if (inserted != null && inserted['id'] != null) {
              clientId = inserted['id'] as String;
            }
          }
        } catch (e) {
          debugPrint('[convert] client auto-create failed (non-fatal): $e');
        }
      }

      final result = await supabase.rpc('convert_sale_to_invoice', params: {
        'p_sale_id':         invoice.id,
        'p_user_id':         userId,
        'p_client_id':       clientId,
        'p_client_name':     form['name'] ?? invoice.clientName,
        'p_gstin':           form['gstin'],
        'p_address':         form['address'],
        'p_phone':           form['phone'],
        'p_place_of_supply': form['placeOfSupply'],
        'p_due_days':        int.tryParse(form['dueDays'] ?? '30') ?? 30,
      });

      final data = (result is Map) ? Map<String, dynamic>.from(result) : <String, dynamic>{};
      final number = data['invoice_number']?.toString() ?? 'created';
      final already = data['already_existed'] == true;

      // Refresh sales/invoices/clients so back-link + new client reflect.
      try { ref.invalidate(invoicesProvider); } catch (_) {}
      try { ref.invalidate(recentSalesProvider); } catch (_) {}
      try { ref.invalidate(clientsProvider); } catch (_) {}

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(already
              ? 'Already converted: $number'
              : 'GST Invoice $number created'),
          backgroundColor: AppColors.secondary,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 5),
        ));
        Navigator.of(context).pop(); // close detail; user can re-open via Invoices tab
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text((isUnclearFailure(e) ? writeFailureText(e, where: 'the invoice list') : 'Convert failed: ${writeFailureText(e)}')),
          backgroundColor: AppColors.danger,
          duration: const Duration(seconds: 6),
        ));
      }
    }
  }

  Future<void> _printPosReceipt(BuildContext context, BusinessProfile? profile) async {
    // The bill on the server first (a waiting bill, or a sale queued at
    // once). Still on this phone: print from this phone, not the web layout.
    final onServer = await ensureBillForPrint(context, invoice.saleId ?? invoice.id);
    if (onServer == false) return;
    try {
      Uint8List? bytes;
      try {
        // POS receipt embed expects sale id. Use back-link saleId when
        // present (GST-invoice rows), else fall back to id (raw sale).
        // Still on this phone: the local layout below, no web wait.
        bytes = onServer == true
            ? await WebPrintService.renderReceiptPdf(invoice.saleId ?? invoice.id)
            : null;
      } catch (e) {
        debugPrint('[print] web render failed, fallback to local: $e');
        // Surface the reason so silent layout mismatches between web
        // and mobile can be diagnosed by the user instead of being
        // hidden behind a "looks different" complaint.
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Printed using standard layout (offline-friendly).'),
            backgroundColor: AppColors.secondary,
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ));
        }
      }
      bytes ??= await _buildPosReceiptPdf(profile);
      // roll80 has an infinite height and the plugin passes dimensions
      // straight to Android's PrintManager, which needs finite values —
      // that produced a blank page. The PDF already carries its own page
      // size, so let the print dialog's paper picker choose the roll.
      await Printing.layoutPdf(onLayout: (_) async => bytes!);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $e'), backgroundColor: AppColors.danger));
      }
    }
  }

  /// Failed/voided UPI sale → re-open the QR sheet so the customer can
  /// retry. On confirmed receipt we call unvoid_sale which re-decrements
  /// stock and marks the row PAID. Cashier doesn't need to re-enter items.
  Future<void> _retryUpiPayment(BuildContext context, WidgetRef ref, Invoice inv) async {
    // The bill on the server first (a waiting bill, or a sale queued at once).
    if (!await ensureBillOnServer(context, invoice.saleId ?? invoice.id)) return;
    final supabase = sb.supabase;
    try {
      final profile = await ref.read(tenantProfileProvider.future);
      final upiId    = profile?['upi_id'] as String?;
      final merchant = (profile?['businessName'] as String?) ??
                       (profile?['name'] as String?) ?? 'Merchant';
      final symbol   = (profile?['currencySymbol'] as String?) ?? '₹';
      if (upiId == null || upiId.isEmpty) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Add a UPI ID in Settings to retry payment.')),
        );
        return;
      }

      if (!context.mounted) return;
      final confirmed = await UpiQrSheet.show(
        context,
        upiId: upiId,
        merchantName: merchant,
        amount: inv.grandTotal,
        invoiceNo: inv.invoiceNumber ?? inv.id,
        currencySymbol: symbol,
      );

      if (confirmed != true) return; // Cashier left it failed.

      final userId = supabase.auth.currentUser?.id;
      await supabase.rpc('unvoid_sale', params: {
        'p_id': inv.id,
        'p_paid_amount': inv.grandTotal,
        'p_user_id': userId,
      });

      ref.invalidate(recentSalesProvider);

      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Payment recorded. Sale marked PAID.'),
          backgroundColor: AppColors.success,
        ),
      );
      Navigator.pop(context); // Back to history
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text((isUnclearFailure(e) ? writeFailureText(e, where: 'the bill') : 'Could not record the payment: ${writeFailureText(e)}')),
            backgroundColor: AppColors.danger),
      );
    }
  }

  /// Writes one payment against this bill. Throws with the real reason when
  /// the server refuses it. [payId] lives as long as the payment sheet, so
  /// pressing Record again for the same amount resends the same id.
  /// Answers the server's word on the bill afterwards (null for a legacy
  /// invoice and for a client's credit bill, whose answer has no bill status).
  Future<Map<String, dynamic>?> _writePayment(
      WidgetRef ref, double amt, String method, SheetSession sheet) async {
    final supabase = Supabase.instance.client;
    // Resolve the underlying SALE — that's what the
    // outstanding + Cash & Bank triggers read. Updating only
    // the invoice row (old behaviour) never adjusted the
    // client's outstanding, and did nothing at all for raw
    // sales without an invoice.
    final saleId = invoice.saleId ??
        (invoice.id.startsWith('INV-') ? null : invoice.id);
    final saleRow = saleId == null
        ? null
        : await supabase
            .from('sales')
            .select('id, tenant_id, "shopId", "paymentMethod", "totalAmount", "paidAmount", "paymentStatus", voided_at, deleted_at')
            .eq('id', saleId)
            .maybeSingle();

    // The SALE's method decides the path; the payment row records the method
    // picked in the sheet ([method]). It used to be shadowed by the sale's
    // method, so every receipt here was saved as CREDIT.
    final clientId = saleRow?['shopId'] as String?;

    final closed = billClosedReason(saleRow);
    if (closed != null) throw closed;

    final route = billPaymentRoute(saleRow);
    if (route == BillPaymentRoute.clientReceipt) {
      // A client's credit bill: the server writes the receipt, puts it on this
      // bill, posts Cash & Bank and recomputes what the client owes
      // (client_bill_payment.dart). Internet only: nothing is queued.
      double? onBill;
      await recordOnClientBill(
        (name, params) => supabase.rpc(name, params: params),
        PendingBillPayments.instance,
        sheet: sheet,
        tenantId: saleRow!['tenant_id'] as String,
        clientId: clientId!,
        saleId: saleId!,
        amount: amt,
        date: todayIst(),
        method: method,
        recordedBy: supabase.auth.currentUser?.id,
        onAnswer: (a) => onBill = amountOnBill(a, saleId),
      );
      return onBill == null ? null : {'onBill': onBill};
    } else if (route == BillPaymentRoute.server) {
      // Cash/UPI bill (or a walk-in's credit bill): the server records it,
      // settle_sale_payment. For a client's bill that is a receipt pinned
      // to this bill (once collections-as-receipts is on the server);
      // otherwise it raises the bill's paid amount, capped at what it owes,
      // and updates its invoice. The phone used to read paidAmount and write
      // paid + amount to sales and invoices itself (live fault 18).
      //
      // The same attempt rule and store as the client's credit bill above: the
      // op id is kept until the server confirms, and the server records an op
      // id once. Internet only: nothing is queued.
      final api = ref.read(moneyActionsProvider);
      return onlineOnly(
          api,
          'Recording a payment on this bill needs the internet.',
          () => recordOnSaleBill(
                PendingBillPayments.instance,
                tenantId: saleRow!['tenant_id'] as String,
                saleId: saleId!,
                paidBefore: (saleRow['paidAmount'] as num?)?.toDouble() ?? 0,
                amount: amt,
                date: todayIst(),
                method: method,
                sheet: sheet,
                readPaid: () async {
                  final row = await supabase
                      .from('sales')
                      .select('"paidAmount"')
                      .eq('id', saleId)
                      .maybeSingle()
                      .timeout(const Duration(seconds: 10));
                  return (row?['paidAmount'] as num?)?.toDouble();
                },
                settle: (
                        {required amount,
                        required method,
                        required date,
                        required opId}) =>
                    api.settleSalePayment(
                        saleRow['tenant_id'] as String, saleId,
                        amount: amount,
                        method: method,
                        date: date,
                        opId: opId),
              ));
    } else {
      // Legacy invoice with no linked sale — old behaviour.
      final newPaid = invoice.paidAmount + amt;
      final newStatus = newPaid >= invoice.grandTotal ? 'PAID' : 'PARTIAL';
      await supabase.from('invoices').update({
        'paid_amount': newPaid.clamp(0, invoice.grandTotal),
        'payment_status': newStatus,
      }).eq('id', invoice.id);
      return null;
    }
  }

  Future<void> _showPaymentSheet(BuildContext context, WidgetRef ref) async {
    // A payment against a bill still waiting on this phone: send it first.
    if (!await ensureBillOnServer(context, invoice.saleId ?? invoice.id)) return;
    if (!context.mounted) return;
    final billSaleId = invoice.saleId ??
        (invoice.id.startsWith('INV-') ? null : invoice.id);
    // The bill's own shop, as the record path saves attempts under.
    String? billTenant;
    // A voided or deleted bill takes no payment. If this read fails (offline)
    // the sheet opens; recording reads the bill again and refuses there.
    if (billSaleId != null) {
      try {
        final row = await Supabase.instance.client
            .from('sales')
            .select('tenant_id, "paymentStatus", voided_at, deleted_at')
            .eq('id', billSaleId)
            .maybeSingle()
            .timeout(const Duration(seconds: 6));
        billTenant = row?['tenant_id'] as String?;
        final closed = billClosedReason(row);
        if (!context.mounted) return;
        if (closed != null) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(closed), behavior: SnackBarBehavior.floating));
          return;
        }
      } catch (e) {
        debugPrint('[invoice] could not check the bill before payment: $e');
        if (!context.mounted) return;
      }
    }
    // Only when the bill could not be read; check() reads it again.
    final shopId = billTenant ??
        ref.read(tenantContextProvider).valueOrNull?.tenantId ??
        '';
    showBlSheet(
      context: context,
      builder: (ctx) => PaymentSheet(
        invoice: invoice,
        pending: () async => billSaleId == null
            ? const []
            : await PendingBillPayments.instance.forBill(shopId, billSaleId),
        warning: PendingBillPayments.instance.warning,
        drop: (p, bill) =>
            takeAsNewPayment(PendingBillPayments.instance, p, bill),
        check: (session) => checkPendingPayments(
          PendingBillPayments.instance,
          billSaleId!,
          session: session,
          readBill: (id) => Supabase.instance.client
              .from('sales')
              .select('tenant_id, "shopId", "totalAmount", "paidAmount"')
              .eq('id', id)
              .maybeSingle(),
          hasReceipt: (p, bill) async {
            final sale = p.route == PendingBillPayment.saleRoute;
            // A walk-in bill's payment writes no receipt.
            if (sale && bill['shopId'] == null) return null;
            final row = await Supabase.instance.client
                .from('client_payments')
                .select('id')
                .eq(
                    'id',
                    sale
                        ? saleRouteReceiptId(
                            bill['tenant_id'] as String, p.saleId, p.id)
                        : p.id)
                .maybeSingle();
            return row != null;
          },
        ),
        onRecord: (amt, method, sheet) async {
          void refresh() {
            ref.invalidate(invoicesProvider);
            ref.invalidate(recentSalesProvider);
            try { ref.invalidate(clientsProvider); } catch (_) {}
          }

          final Map<String, dynamic>? answer;
          try {
            answer = await _writePayment(ref, amt, method, sheet);
          } on PaymentAlreadySaved {
            refresh(); // the sheet stays open and says so
            rethrow;
          } on PaymentNotFullyRecorded {
            refresh();
            rethrow;
          } on PaymentBillChanged {
            refresh();
            rethrow;
          } on PaymentNotReadBack {
            refresh();
            rethrow;
          }
          // The server's status when it gave one; the old sum otherwise.
          final status = (answer?['status'] as String?)?.toUpperCase();
          final paidInFull = status != null
              ? status == 'PAID'
              : (invoice.paidAmount + amt) >= invoice.grandTotal;
          if (!ctx.mounted) return;
          Navigator.pop(ctx);
          refresh();
          final onBill = answer?['onBill'] as double?;
          if (context.mounted) {
            Navigator.pop(context); // go back to list
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(onBill != null && onBill < amt - 0.005
                  ? '${Money.inr(amt)} recorded: ${Money.inr(onBill)} on this '
                      'bill, the rest on other bills or as an advance.'
                  : paidInFull
                      ? 'Invoice marked as paid'
                      : 'Part payment recorded'),
              behavior: SnackBarBehavior.floating,
            ));
          }
        },
      ),
    );
  }

  // ─── POS Receipt PDF (80mm thermal — standard receipt style) ────────────────
  // Delegates to the shared builder in core/print/pos_receipt_pdf.dart so
  // checkout (add_sale_screen.dart) produces an identical fallback slip.
  Future<Uint8List> _buildPosReceiptPdf(BusinessProfile? biz) async {
    // Pull the account context so the offline slip carries the same
    // "YOU OWE NOW" / advance summary as the web-rendered receipt.
    double? clientOutstanding;
    double? amountReceived;
    bool noGst = false;
    try {
      final supabase = Supabase.instance.client;
      final cid = invoice.clientId;
      if (cid != null && cid.isNotEmpty) {
        final cRow = await supabase
            .from('clients').select('outstanding_balance').eq('id', cid).maybeSingle();
        clientOutstanding = (cRow?['outstanding_balance'] as num?)?.toDouble() ?? 0;
      }
      final saleId = invoice.saleId ?? (invoice.id.startsWith('SAL-') ? invoice.id : null);
      if (saleId != null) {
        final sRow = await supabase
            .from('sales').select('amount_received').eq('id', saleId).maybeSingle();
        amountReceived = (sRow?['amount_received'] as num?)?.toDouble();
      }
      noGst = (biz?.taxMode ?? '').toUpperCase() == 'NONE';
    } catch (e) {
      debugPrint('[print] account context lookup failed: $e'); // slip still prints
    }
    return pos_pdf.buildPosReceiptPdf(
      invoice, biz,
      clientOutstanding: clientOutstanding,
      amountReceived: amountReceived,
      noGst: noGst,
      taxMode: biz?.taxMode,
    );
  }

  /// [theme] is for tests: the fonts are otherwise fetched.
  @visibleForTesting
  Future<Uint8List> buildA4Pdf(BusinessProfile? biz, A4BillFacts? facts, {pw.ThemeData? theme}) async {
    // NotoSans for ₹ rupee glyph + general Unicode coverage
    theme ??= pw.ThemeData.withFont(
        base: await PdfGoogleFonts.notoSansRegular(), bold: await PdfGoogleFonts.notoSansBold());

    final pdf = pw.Document(theme: theme);
    final items = _parseItems(invoice);
    final invoiceNo = invoice.displayNumber;
    final custName = invoice.displayClientName;
    final dateStr = _fmtDate(invoice.invoiceDate);
    final dueStr = invoice.dueDate != null ? _fmtDate(invoice.dueDate) : dateStr;

    // GST math
    final lineSubtotal = items.fold(0.0, (s, i) => s + i.lineTotal);
    final double subtotal = invoice.taxableAmount ?? lineSubtotal;
    final double cgst = invoice.cgstAmount ?? 0.0;
    final double sgst = invoice.sgstAmount ?? 0.0;
    final double igst = invoice.igstAmount ?? 0.0;
    final double grandTotal = invoice.grandTotal > 0 ? invoice.grandTotal : subtotal;
    final isIntraState = igst == 0;
    final billRows = facts == null
        ? const <List<String>>[]
        : pos_pdf.a4BillRows(items, biz?.taxMode,
            discount: facts.discount,
            gstAfterDiscount: facts.gstAfter,
            delivery: facts.delivery,
            recordedTotal: grandTotal);
    final terms = pos_pdf.a4Terms(
        biz?.invoiceTerms ?? 'Payment due within 30 days. Goods once sold will not be taken back. Subject to local jurisdiction.',
        theme.defaultTextStyle.font);

    // Monochrome palette (matches web)
    const ink = PdfColor.fromInt(0xFF0F172A);
    const subtle = PdfColor.fromInt(0xFF64748B);
    const muted = PdfColor.fromInt(0xFF94A3B8);
    const line = PdfColor.fromInt(0xFFCBD5E1);
    const lightBg = PdfColor.fromInt(0xFFF8FAFC);

    pdf.addPage(
      // The items run on to as many pages as they need, the column names on
      // each. The boxes under them never split: one that does not fit moves to
      // the next page whole.
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        maxPages: 20 + items.length,
        // The last line sits in the bottom margin, so it takes no room from
        // the bill.
        margin: const pw.EdgeInsets.fromLTRB(28, 28, 28, 14),
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        footer: (ctx) => pw.SizedBox(
          height: 14,
          child: pw.Align(
            alignment: pw.Alignment.bottomCenter,
            child: pw.Text(
                ctx.pagesCount > 1
                    ? 'Document generated by bookledger  |  Invoice $invoiceNo  |  Page ${ctx.pageNumber} of ${ctx.pagesCount}'
                    : 'Document generated by bookledger',
                style: const pw.TextStyle(fontSize: 7, color: muted)),
          ),
        ),
        build: (ctx) => [
            // ═══ TAX INVOICE header bar ═══════════════════════════
            pw.Container(
              width: double.infinity,
              decoration: pw.BoxDecoration(
                border: pw.Border.all(color: ink, width: 1),
              ),
              padding: const pw.EdgeInsets.symmetric(vertical: 10),
              child: pw.Column(
                children: [
                  pw.Text('TAX INVOICE',
                      style: pw.TextStyle(
                          fontSize: 16, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 1)),
                  pw.SizedBox(height: 2),
                  pw.Text('ORIGINAL FOR RECIPIENT',
                      style: pw.TextStyle(fontSize: 8, color: subtle, letterSpacing: 1)),
                ],
              ),
            ),

            // ═══ Business + Invoice meta row ══════════════════════
            pw.Container(
              decoration: pw.BoxDecoration(
                border: pw.Border(
                  left: pw.BorderSide(color: ink),
                  right: pw.BorderSide(color: ink),
                  bottom: pw.BorderSide(color: ink),
                ),
              ),
              child: pw.Row(
                children: [
                  // Business block
                  pw.Expanded(
                    flex: 3,
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.Text((biz?.name ?? 'Your Business').toUpperCase(),
                              style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold, color: ink)),
                          if (biz?.address?.isNotEmpty == true) ...[
                            pw.SizedBox(height: 4),
                            pw.Text(biz!.address!,
                                style: const pw.TextStyle(fontSize: 9, color: ink)),
                          ],
                          pw.SizedBox(height: 4),
                          pw.Row(children: [
                            if (biz?.phone?.isNotEmpty == true)
                              pw.Text('Ph: ${biz!.phone!}',
                                  style: const pw.TextStyle(fontSize: 9, color: ink)),
                            if (biz?.phone?.isNotEmpty == true && biz?.email?.isNotEmpty == true)
                              pw.SizedBox(width: 12),
                            if (biz?.email?.isNotEmpty == true)
                              pw.Text('Email: ${biz!.email!}',
                                  style: const pw.TextStyle(fontSize: 9, color: ink)),
                          ]),
                          if (biz?.gstNo?.isNotEmpty == true || biz?.panNo?.isNotEmpty == true) ...[
                            pw.SizedBox(height: 4),
                            pw.Row(children: [
                              if (biz?.gstNo?.isNotEmpty == true)
                                pw.RichText(
                                  text: pw.TextSpan(children: [
                                    pw.TextSpan(text: 'GSTIN: ', style: const pw.TextStyle(fontSize: 9, color: subtle)),
                                    pw.TextSpan(text: biz!.gstNo!,
                                        style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink)),
                                  ]),
                                ),
                              if (biz?.gstNo?.isNotEmpty == true && biz?.panNo?.isNotEmpty == true)
                                pw.SizedBox(width: 16),
                              if (biz?.panNo?.isNotEmpty == true)
                                pw.RichText(
                                  text: pw.TextSpan(children: [
                                    pw.TextSpan(text: 'PAN: ', style: const pw.TextStyle(fontSize: 9, color: subtle)),
                                    pw.TextSpan(text: biz!.panNo!,
                                        style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink)),
                                  ]),
                                ),
                            ]),
                          ],
                        ],
                      ),
                    ),
                  ),
                  // Vertical separator
                  // Invoice meta
                  pw.Expanded(
                    flex: 2,
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          _kvRow('Invoice No', invoiceNo.replaceAll('#', ''), subtle, ink),
                          pw.SizedBox(height: 4),
                          _kvRow('Invoice Date', dateStr, subtle, ink),
                          pw.SizedBox(height: 4),
                          _kvRow('Due Date', dueStr, subtle, ink),
                          pw.SizedBox(height: 4),
                          _kvRow('Supply Type', isIntraState ? 'Intra-State' : 'Inter-State', subtle, ink),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // ═══ Bill To / Ship To row ════════════════════════════
            pw.Container(
              decoration: pw.BoxDecoration(
                border: pw.Border(
                  left: pw.BorderSide(color: ink),
                  right: pw.BorderSide(color: ink),
                  bottom: pw.BorderSide(color: ink),
                ),
              ),
              child: pw.Row(
                children: [
                  pw.Expanded(
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.Text('BILL TO',
                              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: subtle, letterSpacing: 0.5)),
                          pw.SizedBox(height: 6),
                          pw.Text(custName,
                              style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: ink)),
                          pw.SizedBox(height: 3),
                          if (invoice.clientGstin != null && invoice.clientGstin!.isNotEmpty) ...[
                            pw.RichText(
                              text: pw.TextSpan(children: [
                                pw.TextSpan(text: 'GSTIN: ', style: const pw.TextStyle(fontSize: 9, color: subtle)),
                                pw.TextSpan(text: invoice.clientGstin!,
                                    style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink)),
                              ]),
                            ),
                          ] else ...[
                            pw.Text('Unregistered Dealer',
                                style: const pw.TextStyle(fontSize: 9, color: subtle)),
                          ],
                          if (invoice.clientAddress != null && invoice.clientAddress!.isNotEmpty) ...[
                            pw.SizedBox(height: 2),
                            pw.Text(invoice.clientAddress!,
                                style: const pw.TextStyle(fontSize: 9, color: subtle)),
                          ],
                          if (invoice.clientPhone != null && invoice.clientPhone!.isNotEmpty) ...[
                            pw.SizedBox(height: 2),
                            pw.Text('Ph: ${invoice.clientPhone!}',
                                style: const pw.TextStyle(fontSize: 9, color: subtle)),
                          ],
                        ],
                      ),
                    ),
                  ),
                  pw.Expanded(
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.Text('SHIP TO',
                              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: subtle, letterSpacing: 0.5)),
                          pw.SizedBox(height: 6),
                          pw.Text(custName,
                              style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: ink)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // ═══ Items table with GST columns ═════════════════════
            pw.Table(
              columnWidths: const {
                0: pw.FixedColumnWidth(24),    // #
                1: pw.FlexColumnWidth(2.4),    // Description
                2: pw.FixedColumnWidth(50),    // HSN/SAC
                3: pw.FixedColumnWidth(48),    // Qty
                4: pw.FixedColumnWidth(54),    // Rate
                5: pw.FixedColumnWidth(58),    // Taxable
                6: pw.FixedColumnWidth(38),    // GST%
                7: pw.FixedColumnWidth(50),    // CGST
                8: pw.FixedColumnWidth(50),    // SGST
                9: pw.FixedColumnWidth(60),    // Amount
              },
              border: pw.TableBorder.all(color: ink, width: 0.8),
              children: [
                // Header row
                pw.TableRow(
                  repeat: true,
                  decoration: const pw.BoxDecoration(color: lightBg),
                  children: [
                    _th('#', center: true),
                    _th('Description'),
                    _th('HSN/SAC', center: true),
                    _th('Qty', center: true),
                    _th('Rate', right: true),
                    _th('Taxable', right: true),
                    _th('GST%', center: true),
                    _th('CGST', right: true),
                    _th('SGST', right: true),
                    _th('Amount', right: true),
                  ],
                ),
                // Item rows
                ...[
                  for (final (i, it) in items.indexed) pos_pdf.a4ItemCells(i + 1, it, biz?.taxMode),
                  ...billRows,
                ].map((c) {
                  return pw.TableRow(
                    children: [
                      _td(c[0], center: true),
                      _td(c[1]),
                      _td(c[2], center: true),
                      _td(c[3], center: true),
                      _td(c[4], right: true),
                      _td(c[5], right: true),
                      _td(c[6], center: true),
                      _td(c[7], right: true),
                      _td(c[8], right: true),
                      _td(c[9], right: true, bold: true),
                    ],
                  );
                }),
                // TOTAL row
                pw.TableRow(
                  decoration: const pw.BoxDecoration(color: lightBg),
                  children: [
                    _td('', center: true),
                    _td(''),
                    _td(''),
                    _td(''),
                    _td('TOTAL', right: true, bold: true),
                    _td(subtotal.toStringAsFixed(2), right: true, bold: true),
                    _td(''),
                    _td(cgst.toStringAsFixed(2), right: true, bold: true),
                    _td(sgst.toStringAsFixed(2), right: true, bold: true),
                    _td(grandTotal.toStringAsFixed(2), right: true, bold: true),
                  ],
                ),
              ],
            ),

            // ═══ Amount in words + Totals box ═════════════════════
            pw.Container(
              decoration: pw.BoxDecoration(
                border: pw.Border(
                  left: pw.BorderSide(color: ink),
                  right: pw.BorderSide(color: ink),
                  bottom: pw.BorderSide(color: ink),
                ),
              ),
              child: pw.Row(
                children: [
                  // Left: Words + HSN summary
                  pw.Expanded(
                    flex: 3,
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.RichText(
                            text: pw.TextSpan(children: [
                              pw.TextSpan(text: 'AMOUNT IN WORDS: ',
                                  style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink)),
                              pw.TextSpan(text: amountInWords(grandTotal),
                                  style: const pw.TextStyle(fontSize: 9, color: ink)),
                            ]),
                          ),
                          if (cgst > 0 || sgst > 0 || igst > 0) ...[
                            pw.SizedBox(height: 12),
                            pw.Text('HSN / TAX SUMMARY',
                                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 0.5)),
                            pw.SizedBox(height: 4),
                            pw.Table(
                              border: pw.TableBorder.all(color: line, width: 0.5),
                              children: [
                                pw.TableRow(
                                  decoration: const pw.BoxDecoration(color: lightBg),
                                  children: [
                                    _th('HSN', center: true, small: true),
                                    _th('Taxable', center: true, small: true),
                                    _th('Rate', center: true, small: true),
                                    _th('CGST', center: true, small: true),
                                    _th('SGST', center: true, small: true),
                                  ],
                                ),
                                for (final r in pos_pdf.taxSummaryByRate(items,
                                    taxable: subtotal, cgst: cgst, sgst: sgst, taxMode: biz?.taxMode))
                                  pw.TableRow(children: [
                                    _td('---', center: true, small: true),
                                    _td(r.taxable.toStringAsFixed(2), center: true, small: true),
                                    _td('${pos_pdf.fmtRate(r.rate)}%', center: true, small: true),
                                    _td(r.cgst.toStringAsFixed(2), center: true, small: true),
                                    _td(r.sgst.toStringAsFixed(2), center: true, small: true),
                                  ]),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  // Right: Subtotal + Grand Total
                  pw.Expanded(
                    flex: 2,
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
                        children: [
                          pw.Row(
                            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                            children: [
                              pw.Text('Subtotal', style: const pw.TextStyle(fontSize: 10, color: ink)),
                              pw.Text('Rs.${subtotal.toStringAsFixed(2)}',
                                  style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: ink)),
                            ],
                          ),
                          if (cgst > 0) ...[
                            pw.SizedBox(height: 4),
                            pw.Row(
                              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                              children: [
                                pw.Text('CGST', style: const pw.TextStyle(fontSize: 10, color: subtle)),
                                pw.Text('Rs.${cgst.toStringAsFixed(2)}', style: const pw.TextStyle(fontSize: 10, color: ink)),
                              ],
                            ),
                          ],
                          if (sgst > 0) ...[
                            pw.SizedBox(height: 4),
                            pw.Row(
                              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                              children: [
                                pw.Text('SGST', style: const pw.TextStyle(fontSize: 10, color: subtle)),
                                pw.Text('Rs.${sgst.toStringAsFixed(2)}', style: const pw.TextStyle(fontSize: 10, color: ink)),
                              ],
                            ),
                          ],
                          if (igst > 0) ...[
                            pw.SizedBox(height: 4),
                            pw.Row(
                              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                              children: [
                                pw.Text('IGST', style: const pw.TextStyle(fontSize: 10, color: subtle)),
                                pw.Text('Rs.${igst.toStringAsFixed(2)}', style: const pw.TextStyle(fontSize: 10, color: ink)),
                              ],
                            ),
                          ],
                          pw.SizedBox(height: 8),
                          pw.Container(height: 0.6, color: ink),
                          pw.SizedBox(height: 8),
                          pw.Row(
                            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: pw.CrossAxisAlignment.end,
                            children: [
                              pw.Text('GRAND TOTAL',
                                  style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 0.5)),
                              pw.Text('Rs.${grandTotal.toStringAsFixed(2)}',
                                  style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold, color: ink)),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // ═══ Bottom: Bank/UPI + Declaration + Signatory ══════
            pw.Container(
              decoration: pw.BoxDecoration(
                border: pw.Border(
                  left: pw.BorderSide(color: ink),
                  right: pw.BorderSide(color: ink),
                  bottom: pw.BorderSide(color: ink),
                ),
              ),
              child: pw.Row(
                children: [
                  // Bank/UPI + Terms
                  pw.Expanded(
                    flex: 3,
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.Text('BANK / UPI',
                              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 0.5)),
                          pw.SizedBox(height: 6),
                          if (biz?.upiId?.isNotEmpty == true)
                            _bankRow('UPI', biz!.upiId!, subtle, ink),
                          _bankRow('Bank', 'N/A', subtle, ink),
                          _bankRow('A/C', 'N/A', subtle, ink),
                          _bankRow('IFSC', 'N/A', subtle, ink),
                          if (terms != null) ...[
                            pw.SizedBox(height: 14),
                            pw.Text('TERMS & CONDITIONS',
                                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 0.5)),
                            pw.SizedBox(height: 4),
                            // This box cannot split, so it must fit one page.
                            pw.Text('1. $terms',
                                maxLines: 45,
                                style: const pw.TextStyle(fontSize: 8.5, color: ink, lineSpacing: 1.5)),
                          ],
                        ],
                      ),
                    ),
                  ),
                  // Declaration + Signature
                  pw.Expanded(
                    flex: 2,
                    child: pw.Padding(
                      padding: const pw.EdgeInsets.all(12),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
                        children: [
                          pw.Text('DECLARATION',
                              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink, letterSpacing: 0.5)),
                          pw.SizedBox(height: 4),
                          pw.Text(
                              'We declare that this invoice shows the actual price of the goods described and that all particulars are true and correct.',
                              style: const pw.TextStyle(fontSize: 8.5, color: ink, lineSpacing: 1.4)),
                          pw.SizedBox(height: 16),
                          pw.Align(
                            alignment: pw.Alignment.centerRight,
                            child: pw.Text('For ${(biz?.name ?? 'Your Business').toUpperCase()}',
                                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink)),
                          ),
                          pw.SizedBox(height: 28),
                          pw.Align(
                            alignment: pw.Alignment.centerRight,
                            child: pw.Container(width: 140, height: 0.6, color: ink),
                          ),
                          pw.SizedBox(height: 3),
                          pw.Align(
                            alignment: pw.Alignment.centerRight,
                            child: pw.Text('Authorised Signatory',
                                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: ink)),
                          ),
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

    return pdf.save();
  }

  // ─── PDF helpers ────────────────────────────────────────────────────────────
  static pw.Widget _kvRow(String k, String v, PdfColor kc, PdfColor vc) =>
      pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
        children: [
          pw.Text(k, style: pw.TextStyle(fontSize: 9, color: kc)),
          pw.Text(v, style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: vc)),
        ],
      );

  static pw.Widget _th(String text, {bool center = false, bool right = false, bool small = false}) {
    pw.TextAlign align = pw.TextAlign.left;
    if (center) align = pw.TextAlign.center;
    if (right) align = pw.TextAlign.right;
    return pw.Padding(
      padding: pw.EdgeInsets.symmetric(horizontal: 4, vertical: small ? 4 : 6),
      child: pw.Text(text,
          textAlign: align,
          style: pw.TextStyle(
              fontSize: small ? 8 : 9,
              fontWeight: pw.FontWeight.bold,
              color: const PdfColor.fromInt(0xFF0F172A))),
    );
  }

  static pw.Widget _td(String text,
      {bool center = false, bool right = false, bool bold = false, bool small = false}) {
    pw.TextAlign align = pw.TextAlign.left;
    if (center) align = pw.TextAlign.center;
    if (right) align = pw.TextAlign.right;
    return pw.Padding(
      padding: pw.EdgeInsets.symmetric(horizontal: 4, vertical: small ? 4 : 6),
      child: pw.Text(text,
          textAlign: align,
          style: pw.TextStyle(
              fontSize: small ? 8 : 9,
              fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
              color: const PdfColor.fromInt(0xFF0F172A))),
    );
  }

  static pw.Widget _bankRow(String k, String v, PdfColor kc, PdfColor vc) => pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 3),
        child: pw.RichText(
          text: pw.TextSpan(children: [
            pw.TextSpan(text: '$k: ', style: pw.TextStyle(fontSize: 9, color: kc)),
            pw.TextSpan(text: v,
                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: vc)),
          ]),
        ),
      );
}

// ─── Flutter Invoice Card (simple on-screen view) ────────────────────────────

// ─── Convert Sale → GST Invoice form sheet ────────────────────────────────────
class _ConvertSheet extends ConsumerStatefulWidget {
  final Invoice invoice;
  const _ConvertSheet({required this.invoice});

  @override
  ConsumerState<_ConvertSheet> createState() => _ConvertSheetState();
}

class _ConvertSheetState extends ConsumerState<_ConvertSheet> {
  late final TextEditingController _name;
  late final TextEditingController _gstin;
  late final TextEditingController _address;
  late final TextEditingController _phone;
  late final TextEditingController _placeOfSupply;
  late final TextEditingController _dueDays;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Pre-fill from the linked client when available — sales with shopId
    // shouldn't re-ask for GSTIN if the client already has one on file.
    final inv = widget.invoice;
    final clientId = inv.clientId;
    final clients = ref.read(clientsProvider).valueOrNull ?? const [];
    final linked = (clientId == null || clientId.isEmpty)
        ? null
        : clients.where((c) => c.id == clientId).cast<dynamic>().firstOrNull;

    String pick(String? a, String? b) => (a != null && a.isNotEmpty) ? a : (b ?? '');

    _name = TextEditingController(text: pick(inv.clientName, linked?.name));
    _gstin = TextEditingController(text: pick(inv.clientGstin, linked?.gstin ?? linked?.gstNo));
    _address = TextEditingController(text: pick(inv.clientAddress, linked?.address));
    _phone = TextEditingController(text: pick(inv.clientPhone, linked?.phone));
    _placeOfSupply = TextEditingController(text: pick(inv.placeOfSupply, linked?.state));
    _dueDays = TextEditingController(
        text: linked?.creditDays?.toString() ?? '30');
  }

  @override
  void dispose() {
    _name.dispose();
    _gstin.dispose();
    _address.dispose();
    _phone.dispose();
    _placeOfSupply.dispose();
    _dueDays.dispose();
    super.dispose();
  }

  // GSTIN basic shape: 15 chars, [2-digit state] + 10-char PAN + 1 + Z + 1 alnum.
  static final _gstinRe = RegExp(r'^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[0-9A-Z]{1}Z[0-9A-Z]{1}$');

  void _submit() {
    final name  = _name.text.trim();
    final gstin = _gstin.text.trim().toUpperCase();
    if (name.isEmpty) {
      setState(() => _error = 'Client name required');
      return;
    }
    if (gstin.isEmpty) {
      setState(() => _error = 'GSTIN required for tax invoice');
      return;
    }
    if (!_gstinRe.hasMatch(gstin)) {
      setState(() => _error = 'GSTIN format invalid (15 chars, e.g. 29AAACR5055K1Z5)');
      return;
    }
    Navigator.pop(context, {
      'name':          name,
      'gstin':         gstin,
      'address':       _address.text.trim(),
      'phone':         _phone.text.trim(),
      'placeOfSupply': _placeOfSupply.text.trim(),
      'dueDays':       _dueDays.text.trim(),
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Issue GST invoice',
            style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)),
        Container(
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
              color: const Color(0xFFFFF6DD),
              borderRadius: BorderRadius.circular(12)),
          child: Text("A tax invoice needs the client's GSTIN.",
              style: Bl.inter(12.5,
                  w: FontWeight.w500, c: const Color(0xFF8A5A00))),
        ),
        _Field(label: 'Client name *', ctrl: _name),
        _Field(
            label: 'GSTIN *',
            ctrl: _gstin,
            hint: '29AAACR5055K1Z5',
            caps: true),
        _Field(label: 'Billing address', ctrl: _address),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
                child: _Field(
                    label: 'Phone',
                    ctrl: _phone,
                    keyboardType: TextInputType.phone)),
            const SizedBox(width: 8),
            SizedBox(
                width: 112,
                child: _Field(
                    label: 'Due in (days)',
                    ctrl: _dueDays,
                    keyboardType: TextInputType.number)),
          ],
        ),
        _Field(
            label: 'Place of supply',
            ctrl: _placeOfSupply,
            hint: 'KL / TN / GST state code'),
        if (_error != null)
          Container(
            margin: const EdgeInsets.only(top: 10),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
                color: Bl.redSoft, borderRadius: BorderRadius.circular(12)),
            child: Text(_error!,
                style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(
            child: BlButton('Cancel',
                kind: BlButtonKind.soft,
                onTap: () => Navigator.pop(context)),
          ),
          const SizedBox(width: 8),
          Expanded(child: BlButton('Issue invoice', onTap: _submit)),
        ]),
      ],
    );
  }
}

class _Field extends StatelessWidget {
  final String label;
  final TextEditingController ctrl;
  final String? hint;
  final bool caps;
  final TextInputType? keyboardType;

  const _Field({
    required this.label,
    required this.ctrl,
    this.hint,
    this.caps = false,
    this.keyboardType,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: Bl.tight(12.5, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
          const SizedBox(height: 5),
          Container(
            height: 46,
            padding: const EdgeInsets.symmetric(horizontal: 13),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
                color: Bl.wellSoft, borderRadius: BorderRadius.circular(13)),
            child: TextField(
              controller: ctrl,
              keyboardType: keyboardType,
              textCapitalization: caps
                  ? TextCapitalization.characters
                  : TextCapitalization.none,
              cursorColor: Bl.brand,
              style: Bl.tight(14.5, w: FontWeight.w600, ls: 0),
              decoration: InputDecoration(
                isCollapsed: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                hintText: hint,
                hintStyle: Bl.tight(14.5,
                    w: FontWeight.w500, ls: 0, c: const Color(0xFFA8ADB4)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// "Record payment" (canvas): amount, quick amounts, how it was paid, what is
/// left after, and slide to record.
@visibleForTesting
class PaymentSheet extends StatefulWidget {
  final Invoice invoice;
  final Future<void> Function(
      double amount, String method, SheetSession sheet) onRecord;

  /// Unconfirmed earlier attempts on this bill, and the server read for them.
  final Future<List<PendingBillPayment>> Function() pending;
  final Future<BillPaymentCheck> Function(Set<String> session) check;

  /// Forgets an old attempt the person says was not this payment, and
  /// answers the words to show for it.
  final String Function(PendingBillPayment p, BillPaymentCheck? bill) drop;
  /// A line about the phone's own saved notes, or null.
  final Future<String?> Function()? warning;
  const PaymentSheet(
      {super.key,
      this.warning,
      required this.invoice,
      required this.onRecord,
      required this.pending,
      required this.check,
      required this.drop});

  @override
  State<PaymentSheet> createState() => PaymentSheetState();
}

class PaymentSheetState extends State<PaymentSheet> {
  late double _due = widget.invoice.outstanding;
  late final _ctrl = TextEditingController(text: _plain(_due));
  final _focus = FocusNode();
  String _method = 'CASH';
  int _quick = 0; // 0 full, 1 half, 2 other
  String? _error;
  String? _note;
  String? _warning; // stays, whatever the note says
  bool _checking = false;
  final _session = SheetSession();
  List<PendingBillPayment> _choose = const [];
  BillPaymentCheck? _bill; // as last read

  @override
  void initState() {
    super.initState();
    widget.warning?.call().then((w) {
      if (mounted && w != null) setState(() => _warning = w);
    });
    _checkEarlier();
  }

  /// If an earlier payment on this bill is unconfirmed, say so and read the
  /// bill. [held] is what a held send reported; the box is then left exactly
  /// as typed. Answers false when the bill could not be read.
  Future<bool> _checkEarlier({List<PendingBillPayment>? held}) async {
    final earlier = held ?? await widget.pending();
    if (earlier.isEmpty || !mounted) return true;
    setState(() {
      _checking = true;
      _error = null;
      _note = earlierPaymentNote(earlier);
    });
    try {
      final c = await widget.check(_session.sent);
      if (!mounted) return false;
      setState(() {
        _bill = c;
        _checking = false;
        // Every attempt the person has now been told about, whether or not
        // it has a receipt that can be looked for.
        _session.checked.addAll(
            [...c.unconfirmed, ...c.cannotTell].map((p) => p.id));
        _due = (c.total - c.paid).clamp(0, double.infinity).toDouble();
        if (held == null && c.landed.isNotEmpty) {
          _setBox(c.landed.last.amount);
        }
        _choose = c.choose;
        _note = _join(takeCleared(c), billCheckNote(c));
      });
      return true;
    } catch (e) {
      debugPrint('[invoice] could not check the earlier payment: $e');
      if (mounted) {
        setState(() {
          _checking = false;
          _note = '${earlierPaymentNote(earlier).replaceAll(' Checking…', '')} '
              'It could not be checked: ${readFailureReason(e)}';
        });
      }
      return false;
    }
  }

  static String _join(String a, String b) => a.isEmpty ? b : '$a $b';

  /// The box holds the smaller of [amount] and what is left.
  void _setBox(double amount) {
    final v = amount < _due ? amount : _due;
    _quick = (v - _due).abs() < 0.005 ? 0 : 2;
    _ctrl.text = _plain(v);
  }

  /// The sheet stays open: read the bill again, set the box and say what
  /// happened. [box] is the amount the note names, or null to empty the box.
  Future<void> _showBillAgain(
      String Function(BillPaymentCheck?) note, double? box) async {
    if (!mounted) return;
    setState(() {
      _checking = true;
      _error = null;
    });
    BillPaymentCheck? c;
    String? failed;
    try {
      c = await widget.check(_session.sent);
    } catch (e) {
      debugPrint('[invoice] could not re-read the bill: $e');
      failed = readFailureReason(e);
    }
    if (!mounted) return;
    setState(() {
      _checking = false;
      if (c != null) _bill = c;
      if (c != null) _due = (c.total - c.paid).clamp(0, double.infinity).toDouble();
      if (box == null) {
        _quick = 2;
        _ctrl.text = '';
      } else {
        _setBox(box);
      }
      _choose = c?.choose ?? const [];
      // Anything this read cleared is said first.
      _note = failed == null
          ? _join(c == null ? '' : takeCleared(c), note(c))
          : '${note(null)} The bill could not be read: $failed';
    });
  }

  static String _plain(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  double get _amount => double.tryParse(_ctrl.text.trim()) ?? 0;

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _setQuick(int i) {
    setState(() {
      _quick = i;
      if (i == 0) _ctrl.text = _plain(_due);
      if (i == 1) _ctrl.text = _plain((_due * 50).roundToDouble() / 100);
    });
    if (i == 2) {
      _focus.requestFocus();
      _ctrl.selection =
          TextSelection(baseOffset: 0, extentOffset: _ctrl.text.length);
    }
  }

  Future<void> _record() async {
    final amt = _amount;
    if (amt <= 0) {
      setState(() => _error = 'Enter the amount received.');
      return;
    }
    await _send(amt, _method);
  }

  Future<void> _resend(PendingBillPayment p) async {
    if (_checking) return;
    _session.resend = p.id;
    setState(() => _checking = true);
    try {
      await _send(p.amount, p.method);
    } finally {
      // However it ended, the choice was for that one send: the next slide is
      // its own payment.
      _session.resend = null;
      if (mounted) setState(() => _checking = false);
    }
  }

  void _newPayment(PendingBillPayment p) {
    setState(() {
      _choose = [for (final o in _choose) if (o.id != p.id) o];
      _method = p.method;
      _quick = 2;
      _ctrl.text = _plain(p.amount);
      _error = null;
      _note = widget.drop(p, _bill);
    });
  }

  Future<bool> _askAnother(RepeatOfSaved e) async {
    if (!mounted) return false;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(repeatQuestion(e.amount, e.method, e.at,
            now: PendingBillPayments.instance.clock())),
        actionsOverflowDirection: VerticalDirection.down,
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('Record another ${Money.inr(e.amount)}')),
          FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('No, it is the same payment')),
        ],
      ),
    );
    return yes ?? false;
  }

  Future<void> _send(double amt, String method) async {
    setState(() => _error = null);
    try {
      await widget.onRecord(amt, method, _session);
    } on RepeatOfSaved catch (e) {
      // Nothing was sent. "No" (the default, and tapping outside) leaves the
      // sheet as it is.
      if (!await _askAnother(e) || !mounted) return;
      _session.another = true;
      try {
        await _send(amt, method);
      } finally {
        _session.another = false;
      }
    } on UnconfirmedPaymentExists catch (e) {
      // Nothing was sent. Show the bill; the next slide can go through. Said
      // on screen whatever happens: never a slide that does nothing.
      var read = false;
      try {
        read = await _checkEarlier(held: e.pending);
      } catch (err) {
        debugPrint('[invoice] could not check the earlier payment: $err');
      }
      if (mounted) {
        setState(() => _error = !read
            ? '${Money.inr(amt)} was not sent: the earlier payment has to be '
                'checked first.'
            : _choose.isNotEmpty
                ? '${Money.inr(amt)} has not been sent yet. Read the note '
                    'above and choose.'
                : '${Money.inr(amt)} has not been sent yet. Read the note '
                    'above, then slide again to record it.');
      }
    } on PaymentAlreadySaved catch (e) {
      await _showBillAgain(
          (c) => alreadySavedNote(e.attempt, c), e.attempt.amount);
    } on PaymentNotFullyRecorded catch (e) {
      await _showBillAgain(
          (c) => notFullyRecordedNote(e.attempt, e.recorded, c),
          e.attempt.amount - e.recorded);
    } on PaymentNotReadBack {
      if (mounted) {
        setState(() {
          _quick = 2;
          _ctrl.text = '';
          _choose = const [];
          _note = kNotReadBackNote;
        });
      }
    } on PaymentBillChanged catch (e) {
      await _showBillAgain((c) => billChangedNote(e.attempt, c), null);
    } catch (e) {
      debugPrint('[invoice] record payment failed: $e');
      if (mounted) {
        // Refused: the server's reason. Unclear: it may have gone through,
        // and pressing again could record it twice, so it says to check.
        setState(() => _error = writeFailureText(e, where: 'this bill'));
      }
    }
  }

  static const _methods = [
    ('CASH', 'Cash', BlIcons.cash),
    (
      'UPI',
      'UPI',
      '<rect x="6" y="3" width="12" height="18" rx="2.5"/><path d="M10 17h4"/>'
    ),
    ('BANK', 'Bank', BlIcons.bank),
  ];

  @override
  Widget build(BuildContext context) {
    final inv = widget.invoice;
    final name = inv.displayClientName;
    final after = (_due - _amount).clamp(0, double.infinity).toDouble();
    final initials = BlPartyAvatar.initials(name);

    Widget quick(int i, String label) {
      final on = _quick == i;
      return Semantics(
        button: true,
        selected: on,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: () => _setQuick(i),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 7),
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: on ? Bl.ink : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
                border:
                    Border.all(color: on ? Bl.ink : const Color(0xFFE1E0DE)),
              ),
              child: Text(label,
                  style: Bl.tight(12.5,
                      w: FontWeight.w600, ls: 0, c: on ? Bl.white : Bl.ink3)),
            ),
          ),
        ),
      );
    }

    Widget line(String k, String v, {Color? c}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            children: [
              Expanded(
                  child: Text(k,
                      style: Bl.inter(13.5, w: FontWeight.w500))),
              Text(v, style: Bl.tight(14, w: FontWeight.w600, c: c ?? Bl.ink)),
            ],
          ),
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 44,
              height: 44,
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                  color: Color(0xFFFFF3D6), shape: BoxShape.circle),
              child: initials.isEmpty
                  ? const BlIcon(BlIcons.person, size: 18, color: Bl.ink3)
                  : Text(initials,
                      style:
                          Bl.tight(13, w: FontWeight.w700, ls: 0, c: Bl.ink3)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Record payment',
                      style: Bl.tight(18, w: FontWeight.w700, ls: -0.02)),
                  const SizedBox(height: 1),
                  Text('$name · ${inv.displayNumber}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.inter(12.5, c: const Color(0xFF7A8088))),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Text('Amount received',
            textAlign: TextAlign.center,
            style: Bl.inter(12.5,
                w: FontWeight.w500, c: const Color(0xFF7A8088))),
        const SizedBox(height: 4),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text('₹',
                style: Bl.tight(40,
                    w: FontWeight.w600,
                    ls: -0.04,
                    h: 1.1,
                    c: const Color(0xFFB8BCC2))),
            IntrinsicWidth(
              child: TextField(
                controller: _ctrl,
                focusNode: _focus,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
                ],
                cursorColor: Bl.brand,
                onChanged: (_) => setState(() => _quick = 2),
                style: Bl.tight(40, w: FontWeight.w700, ls: -0.04, h: 1.1),
                decoration: const InputDecoration(
                  isDense: true,
                  filled: false,
                  contentPadding: EdgeInsets.zero,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  constraints: BoxConstraints(minWidth: 30),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            quick(0, 'Full ${Money.inr(_due)}'),
            const SizedBox(width: 6),
            quick(1, 'Half ${Money.inr(_due / 2)}'),
            const SizedBox(width: 6),
            quick(2, 'Other'),
          ],
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            for (final (key, label, icon) in _methods) ...[
              if (key != 'CASH') const SizedBox(width: 8),
              Expanded(
                child: Semantics(
                  button: true,
                  selected: _method == key,
                  label: label,
                  excludeSemantics: true,
                  child: BlTap(
                    onTap: () => setState(() => _method = key),
                    child: Column(
                      children: [
                        Container(
                          height: 52,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                              color:
                                  _method == key ? Bl.brand : Bl.wellSoft,
                              borderRadius: BorderRadius.circular(16)),
                          child: BlIcon(icon,
                              size: 20,
                              color: _method == key ? Bl.white : Bl.ink3),
                        ),
                        const SizedBox(height: 6),
                        Text(label,
                            style: Bl.tight(12,
                                w: FontWeight.w600,
                                ls: 0,
                                c: _method == key ? Bl.ink : Bl.body)),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
        Container(
          margin: const EdgeInsets.only(top: 14),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
              color: Bl.tile, borderRadius: BorderRadius.circular(12)),
          child: Column(
            children: [
              line('Balance due now', Money.inr(_due)),
              line('Still due after this', Money.inr(after),
                  c: after <= 0 ? const Color(0xFF17663A) : Bl.ink),
            ],
          ),
        ),
        if (_warning != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(_warning!,
                style: Bl.inter(11.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        if (_note != null)
          Container(
            margin: const EdgeInsets.only(top: 10),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
                color: Bl.tile, borderRadius: BorderRadius.circular(12)),
            child: Text(_note!,
                style: Bl.inter(11.5, w: FontWeight.w500)),
          ),
        for (final p in _choose) ...[
          TextButton(
              onPressed: _checking ? null : () => _resend(p),
              child: Text(resendLabel(p), textAlign: TextAlign.center)),
          TextButton(
              onPressed: _checking ? null : () => _newPayment(p),
              child: const Text(kNewPaymentLabel)),
        ],
        if (_error != null)
          Container(
            margin: const EdgeInsets.only(top: 10),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
                color: Bl.redSoft, borderRadius: BorderRadius.circular(12)),
            child: Text(_error!,
                style: Bl.inter(11.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        const SizedBox(height: 16),
        BlSlide('Slide to record ${Money.inr(_amount)}',
            enabled: !_checking, onConfirmed: _record),
      ],
    );
  }
}

/// "4", not "4.0"; fractions keep their decimals.
String _qtyText(Object? q) {
  final v = q is num ? q.toDouble() : double.tryParse('$q');
  if (v == null) return '$q';
  return v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString();
}


/// "Saved on this phone · Sends in M min" with Send now (sync-11).
class _WaitingBlock extends StatefulWidget {
  const _WaitingBlock({required this.minutes, required this.onSend});
  final int? minutes;
  final Future<bool> Function() onSend;

  @override
  State<_WaitingBlock> createState() => _WaitingBlockState();
}

class _WaitingBlockState extends State<_WaitingBlock> {
  bool _sending = false;

  static const _clock = '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>';

  Future<void> _send() async {
    setState(() => _sending = true);
    try {
      await widget.onSend();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('bill-waiting-block'),
        margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
            color: const Color(0xFFFFF1C9), borderRadius: BorderRadius.circular(14)),
        child: Row(children: [
          const BlIcon(_clock, size: 16, color: Color(0xFF6B4E00)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(SyncStrings.savedOnPhone,
                  style: Bl.tight(13.5, w: FontWeight.w600, c: const Color(0xFF111418))),
              Text(SyncStrings.sendsInSentence(widget.minutes),
                  style: Bl.inter(12.5, c: const Color(0xFF6B4E00), h: 1.4)),
            ]),
          ),
          const SizedBox(width: 10),
          BlTap(
            label: SyncStrings.sendNow,
            onTap: _sending ? null : _send,
            child: Container(
              key: const Key('bill-send-now'),
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: const Color(0xFFE8890C), borderRadius: BorderRadius.circular(999)),
              child: _sending
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : Text(SyncStrings.sendNow,
                      style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Colors.white)),
            ),
          ),
        ]),
      );
}
