// A bill's actions on the phone: Open bill, Edit bill (on the computer for
// now), Delete bill. One menu and one confirmation, used by the client's
// Account Statement, the bill screen and the Sales list.
//
// Delete is delete_sale, unchanged: it voids the bill (its products go back
// into stock, its own money entries leave the books, receipts on it are
// spread again over the client's other bills) and then hides it and its
// invoice. It needs the internet and is never queued: a delete replayed
// later would remove a bill the person may have changed in between.
//
// Held, with the reason said in the menu or the sheet:
//   * a GST invoice: its number must stay in the series (needs a credit note)
//   * a bill with a return: delete_sale does not undo the return, so the
//     stock would come back twice (server work, listed in the report)
//   * a bill still waiting on this phone: it is not on the server yet
//   * a bill queued at once (made offline): sent first; offline or not sent
//     yet, "This bill is still being saved. Try again in a moment."
//   * offline: "Deleting a bill needs the internet."

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_service.dart' show BillNotSentException;
import 'package:mobile_app/core/design/bl_refused.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/sync/money_refresh.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/invoices/data/e_invoice.dart';
import 'package:mobile_app/features/returns/presentation/sales_returns_tab.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _short(String? iso) {
  final d = DateTime.tryParse(iso ?? '');
  return d == null ? (iso ?? '') : '${d.day} ${_mon[d.month - 1]}';
}

String _methodLabel(String m) => switch (m.toUpperCase()) {
      'CASH' => 'Cash',
      'CARD' => 'Card',
      'UPI' => 'UPI',
      'BANK' => 'Bank',
      'CHEQUE' => 'Cheque',
      'CREDIT' => 'Credit',
      '' => 'Cash',
      _ => m,
    };

String _owed(double v) =>
    v < -0.5 ? '${Money.inr(-v)} advance' : Money.inr(v < 0 ? 0 : v);

const kGstHeld =
    'A GST invoice keeps its number, so it cannot be changed or deleted here. '
    'Fixing it needs a credit note, which bookledger cannot make yet.';
// Until e-invoicing is live the mark in the books came from no portal. The
// server still refuses these bills (BILL_HAS_IRN), so they stay held.
const _noEInvoice =
    '$kEInvoicingNotYet: no e-invoice was made on the GST portal.';
const kIrnHeldExtra = kEInvoicingLive
    ? ' It has an e-invoice number (IRN), which is cancelled on the GST portal '
        'within 24 hours.'
    : ' It is also marked for an e-invoice (IRN). $_noEInvoice';
const kIrnHeld = kEInvoicingLive
    ? 'This bill has an e-invoice number (IRN), or one is being generated, so it '
        'cannot be deleted here. An IRN is cancelled on the GST portal within 24 hours.'
    : 'This bill is marked for an e-invoice (IRN), so it cannot be deleted here. '
        '$_noEInvoice';
const kEditOnComputer = 'Edit this bill on the computer.';
const kWaitingHeld =
    'This bill is still on this phone. Send it first, then it can be deleted.';
const kReturnHeld =
    'This bill has a return. Undo the return first (Sales, Returns), then the '
    'bill can be deleted.';

/// The server's rule (20270105_b): a GST tax invoice is an invoice of the
/// bill OTHER than its automatic `INV-<sale id>` one (convert_sale_to_invoice
/// gives it its own id). The automatic invoice every credit bill of a named
/// client gets is not one, so an ordinary credit bill is never held for it.
bool isGstTaxInvoice({required String saleId, String? invoiceId}) =>
    invoiceId != null && invoiceId.isNotEmpty && invoiceId != 'INV-$saleId';

/// An e-invoice number, or one being generated, blocks a delete.
bool irnBlocks(String? irn, String? irnStatus) =>
    (irn ?? '').trim().isNotEmpty ||
    const ['SUCCESS', 'PENDING', 'PROCESSING']
        .contains((irnStatus ?? '').toUpperCase());

/// The heading over the reason in the refused sheet (board 13).
String? billRefusalHeading(String? code) => switch (code) {
      'BILL_HAS_RETURN' => 'It has a return',
      // Phone 10: a return with money paid back. The phone has no undo of a
      // return; this is the safety net for void_sale refusing it.
      'RETURN_HAS_REFUND' => 'It has a refund',
      'BILL_IS_GST_INVOICE' => 'It is a GST invoice',
      'BILL_HAS_IRN' => kEInvoicingLive
          ? 'It has an e-invoice number'
          : 'It is marked for an e-invoice',
      'BILL_WAITING' => 'It is still on this phone',
      _ => null,
    };

/// Refusals the server gives for a bill that cannot be deleted at all.
const billHeldCodes = {
  'BILL_HAS_RETURN',
  'RETURN_HAS_REFUND',
  'BILL_IS_GST_INVOICE',
  'BILL_HAS_IRN',
  'BILL_DELETE_NOT_ALLOWED',
};

/// The bill a menu is about, as the screen that opened it knows it.
class BillTarget {
  final String saleId;

  /// What the screen calls it: "SAL-X2NQ4T", "Bill #X2NQ4T", "INV-2026-0142".
  final String name;
  final String? clientId;
  final String? clientName;

  /// A GST tax invoice (see [isGstTaxInvoice]). Its Edit and Delete are held.
  final bool isGstInvoice;

  /// An IRN on the bill's invoice, or one being generated ([irnBlocks]).
  final bool hasIrn;

  /// Still waiting on this phone (not on the server yet).
  final bool waiting;
  const BillTarget({
    required this.saleId,
    required this.name,
    this.clientId,
    this.clientName,
    this.isGstInvoice = false,
    this.hasIrn = false,
    this.waiting = false,
  });
}

/// The menu lines for [b]. [online] null: not known.
List<BlMenuAction> billMenuActions(BillTarget b, {bool? online, bool showOpen = true}) {
  if (b.isGstInvoice || b.hasIrn) {
    final why = b.isGstInvoice
        ? kGstHeld + (b.hasIrn ? kIrnHeldExtra : '')
        : kIrnHeld;
    final noun = b.isGstInvoice ? 'invoice' : 'bill';
    return [
      if (showOpen) BlMenuAction('open', blOpenIcon, 'Open $noun'),
      BlMenuAction('edit', blEditIcon, 'Edit $noun', held: why),
      BlMenuAction('delete', blTrashIcon, 'Delete $noun', danger: true, held: why),
    ];
  }
  return [
    if (showOpen) const BlMenuAction('open', blOpenIcon, 'Open bill'),
    const BlMenuAction('edit', blEditIcon, 'Edit bill', held: kEditOnComputer),
    BlMenuAction('delete', blTrashIcon, 'Delete bill',
        danger: true,
        held: b.waiting
            ? kWaitingHeld
            : online == false
                ? kNeedsInternetDelete
                : null),
  ];
}

/// Opens the bill menu at [anchor]. [onOpen] opens the bill. Returns true
/// once the bill is deleted (the local copies are already refreshed).
Future<bool> openBillMenu(
  BuildContext context,
  WidgetRef ref, {
  required BuildContext anchor,
  required BillTarget bill,
  VoidCallback? onOpen,
}) async {
  final api = ref.read(moneyActionsProvider);
  bool? online;
  try {
    online = await api.isOnline();
  } catch (_) {}
  if (!context.mounted || !anchor.mounted) return false;
  final picked = await showBlRowMenu(context,
      anchor: anchor,
      actions: billMenuActions(bill, online: online, showOpen: onOpen != null),
      semanticLabel: '${bill.name} actions');
  if (!context.mounted) return false;
  if (picked == 'open') {
    onOpen?.call();
    return false;
  }
  if (picked == 'delete') return confirmDeleteBill(context, ref, bill);
  return false;
}

/// The delete confirmation. True once deleted.
Future<bool> confirmDeleteBill(
    BuildContext context, WidgetRef ref, BillTarget bill) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final done = await showBlSheet<String>(
    context: context,
    builder: (_) => DeleteBillSheet(bill: bill),
  );
  if (done == null) return false;
  messenger?.showSnackBar(
      SnackBar(content: Text(done), behavior: SnackBarBehavior.floating));
  await refreshMoneyCopies(ref, clientId: bill.clientId);
  return true;
}

/// What deleting the bill does, from the server's own figures.
class BillDeletePreview {
  final double total;
  final String method;
  final String? date;
  final int products;
  final double pieces;

  /// Money taken with the bill (not a receipt's) that leaves the books.
  final double ownMoney;

  /// Money receipts put on it; it goes back to the client's other bills.
  final double receiptMoney;
  final bool voided;

  /// The client's balance now (owed +, advance -); null: walk-in or unknown.
  final double? owedNow;

  /// Why it cannot be deleted. Null: it can.
  final String? held;

  /// The refusal code behind [held] (BILL_HAS_RETURN ...): the server's, or
  /// the same code for the phone's own pre-check.
  final String? heldCode;

  const BillDeletePreview({
    required this.total,
    required this.method,
    this.date,
    this.products = 0,
    this.pieces = 0,
    this.ownMoney = 0,
    this.receiptMoney = 0,
    this.voided = false,
    this.owedNow,
    this.held,
    this.heldCode,
  });

  bool get isCredit => method.toUpperCase() == 'CREDIT';

  /// The balance once the bill is gone: the bill leaves what is owed, its
  /// own money leaves with it, and receipt money on it stays the client's
  /// (it goes to their other bills or becomes an advance). The server works
  /// it out again itself; this is what it comes to, shown before asking.
  double? get owedAfter {
    final now = owedNow;
    if (now == null) return null;
    if (voided) return now;
    return now - (total - ownMoney);
  }

  /// Built from the rows the server answered with.
  factory BillDeletePreview.fromServer({
    required Map<String, dynamic>? sale,
    required int returns,
    List<Map<String, dynamic>> invoices = const [],
    double? balance,
  }) {
    double n(dynamic v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
    if (sale == null || sale['deleted_at'] != null) {
      return const BillDeletePreview(
          total: 0, method: '', held: 'This bill is already deleted.');
    }
    final total = n(sale['totalAmount']);
    final method = (sale['paymentMethod'] ?? 'CASH').toString().toUpperCase();
    final status = (sale['paymentStatus'] ?? '').toString().toUpperCase();
    final voided = sale['voided_at'] != null || status == 'VOIDED';
    final receipt = n(sale['receipt_paid']);
    final rawPaid = sale['paidAmount'];
    double own;
    if (method == 'CREDIT' || voided) {
      own = 0; // a credit bill's paid figure is all receipts
    } else if (rawPaid == null && (status == 'PAID' || status == 'COMPLETED')) {
      own = total; // an old cash bill with no paid figure: the cash was taken
    } else {
      own = (n(rawPaid) - receipt).clamp(0, total).toDouble();
    }
    final items = (sale['items'] as List?) ?? const [];
    var pieces = 0.0;
    for (final i in items) {
      if (i is Map) pieces += n(i['quantity'] ?? i['qty']);
    }
    // The server's order: a return, a GST tax invoice, an IRN.
    final saleId = (sale['id'] ?? '').toString();
    final gst = isGstTaxInvoice(
            saleId: saleId, invoiceId: sale['invoice_id']?.toString()) ||
        invoices.any((i) => isGstTaxInvoice(saleId: saleId, invoiceId: '${i['id']}'));
    final irn = invoices.any((i) => irnBlocks(i['irn']?.toString(), i['irn_status']?.toString()));
    String? held, code;
    if (returns > 0) {
      held = kReturnHeld;
      code = 'BILL_HAS_RETURN';
    } else if (gst) {
      held = kGstHeld + (irn ? kIrnHeldExtra : '');
      code = 'BILL_IS_GST_INVOICE';
    } else if (irn) {
      held = kIrnHeld;
      code = 'BILL_HAS_IRN';
    }
    return BillDeletePreview(
      total: total,
      method: method,
      date: sale['date']?.toString(),
      products: items.length,
      pieces: pieces,
      ownMoney: own,
      receiptMoney: method == 'CREDIT' ? 0 : receipt,
      voided: voided,
      owedNow: balance,
      held: held,
      heldCode: code,
    );
  }
}

String _pieces(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

/// "The ₹6,000 credit bill is removed from ...": what the sheet says happens.
String billDeleteBody(BillDeletePreview p, {String? clientName}) {
  final name = (clientName ?? '').trim();
  final from = name.isEmpty
      ? 'from Sales'
      : "from $name's account and from Sales";
  final amount = Money.inr(p.total);
  if (p.voided) {
    return 'The voided $amount bill is removed $from. Its stock and money '
        'were already put back when it was voided.';
  }
  final stock = p.products == 0
      ? ''
      : ' Its ${p.products} product${p.products == 1 ? '' : 's'} go back into stock';
  if (p.isCredit) {
    return 'The $amount credit bill is removed $from.'
        '${stock.isEmpty ? '' : '$stock.'}'
        '${name.isEmpty ? '' : ' Their payments stay and go to their other bills, oldest first.'}';
  }
  final m = _methodLabel(p.method);
  final word = m == 'UPI' ? m : m.toLowerCase();
  final money = p.ownMoney > 0.004
      ? '${stock.isEmpty ? ' The' : ', and the'} ${Money.inr(p.ownMoney)} $word '
          'received with it is taken out of your accounts.'
      : (stock.isEmpty ? '' : '.');
  final receipts = p.receiptMoney > 0.004
      ? ' Payments recorded against it stay and go to their other bills, oldest first.'
      : '';
  return 'The $amount bill is removed $from.$stock$money$receipts';
}

class DeleteBillSheet extends ConsumerStatefulWidget {
  final BillTarget bill;
  const DeleteBillSheet({super.key, required this.bill});

  @override
  ConsumerState<DeleteBillSheet> createState() => _DeleteBillSheetState();
}

class _DeleteBillSheetState extends ConsumerState<DeleteBillSheet> {
  BillDeletePreview? _p;
  String? _loadError;
  bool _busy = false;
  String? _error;

  BillTarget get b => widget.bill;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loadError = null;
      _p = null;
    });
    if (b.waiting) {
      setState(() => _p = const BillDeletePreview(
          total: 0, method: '', held: kWaitingHeld, heldCode: 'BILL_WAITING'));
      return;
    }
    // A bill made offline in the default at-once mode is queued, not on the
    // server: send it first, or say it is still being saved. Without this the
    // server finds no row and the sheet said "already deleted".
    try {
      await ref.read(syncServiceProvider).ensureSaleOnServer(b.saleId);
    } on BillNotSentException catch (e) {
      if (mounted) setState(() => _loadError = e.reason);
      return;
    }
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final p = await onlineOnly(api, kNeedsInternetDelete, () async {
        final r = await Future.wait<dynamic>([
          api.saleRow(ctx.tenantId, b.saleId),
          api.saleReturnCount(ctx.tenantId, b.saleId),
          api.saleInvoices(ctx.tenantId, b.saleId),
          if (b.clientId != null && b.clientId!.isNotEmpty)
            api.clientBalance(ctx.tenantId, b.clientId!),
        ]);
        return BillDeletePreview.fromServer(
          sale: r[0] as Map<String, dynamic>?,
          returns: r[1] as int,
          invoices: r[2] as List<Map<String, dynamic>>,
          balance: r.length > 3 ? r[3] as double? : null,
        );
      });
      if (mounted) setState(() => _p = p);
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = e is String
          ? e
          : 'Could not check this bill with the server. Check your internet '
              'and try again. (${serverReason(e)})');
    }
  }

  Future<void> _delete() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      await onlineOnly(api, kNeedsInternetDelete,
          () => api.deleteSale(ctx.tenantId, b.saleId));
      if (!mounted) return;
      final p = _p!;
      final stock = p.voided || p.products == 0
          ? ''
          : ' ${p.products} product${p.products == 1 ? ' is' : 's are'} back in stock'
              '${b.clientId == null ? '.' : ' and the balance was worked out again.'}';
      Navigator.of(context).pop('Bill ${b.name} deleted.$stock');
    } catch (e) {
      debugPrint('[bill-delete] ${b.saleId} failed: $e');
      if (!mounted) return;
      final unclear = isUnclearFailure(e);
      // The server's own refusal for a bill that cannot go at all: shown as
      // the held state, in its words.
      final code = refusalCode(e);
      if (billHeldCodes.contains(code) && _p != null) {
        setState(() {
          _busy = false;
          _p = BillDeletePreview(
              total: _p!.total,
              method: _p!.method,
              held: serverReason(e),
              heldCode: code);
        });
        return;
      }
      setState(() {
        _busy = false;
        _error = writeFailureText(e,
            where: b.clientId == null ? 'the Sales list' : 'the statement');
      });
      // It may have gone through: re-read, so what is on screen is the truth.
      if (unclear) unawaited(refreshMoneyCopies(ref, clientId: b.clientId));
    }
  }

  /// Board 13's next step: the Sales returns list, where the return is.
  void _openReturns() {
    final tenantId = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    final nav = Navigator.of(context);
    nav.pop();
    nav.push(MaterialPageRoute(
        builder: (_) => Scaffold(
              backgroundColor: Bl.white,
              body: SafeArea(
                child: Column(
                  children: [
                    const BlBackHeader(title: 'Returns'),
                    Expanded(child: SalesReturnsTab(tenantId: tenantId)),
                  ],
                ),
              ),
            )));
  }

  Widget _detail(String label, Widget value, {bool last = false}) => Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: last
            ? null
            : const BoxDecoration(
                border: Border(bottom: BorderSide(color: Color(0xFFECEBE9)))),
        child: Row(
          children: [
            Text(label, style: Bl.inter(13.5, w: FontWeight.w500, c: Bl.body)),
            const SizedBox(width: 10),
            Expanded(child: Align(alignment: Alignment.centerRight, child: value)),
          ],
        ),
      );

  Widget _bin() => Center(
        child: Container(
          width: 48,
          height: 48,
          alignment: Alignment.center,
          decoration:
              const BoxDecoration(color: Bl.redSoft, shape: BoxShape.circle),
          child: const BlIcon(blTrashIcon, size: 20, color: Bl.redDeep),
        ),
      );

  Widget _title(String t) => Semantics(
        header: true,
        child: Text(t,
            textAlign: TextAlign.center,
            style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
      );

  Widget _errorBox(String text) => Container(
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
            color: Bl.redSoft, borderRadius: BorderRadius.circular(12)),
        child: Text(text,
            style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
      );

  @override
  Widget build(BuildContext context) {
    final p = _p;
    final body = <Widget>[
      const SizedBox(height: 6),
      _bin(),
      const SizedBox(height: 10),
    ];
    if (_loadError != null) {
      body.addAll([
        _title('Delete bill ${b.name}?'),
        _errorBox(_loadError!),
        const SizedBox(height: 14),
        BlButton('Try again', onTap: _load),
        const SizedBox(height: 8),
        BlButton('Close',
            kind: BlButtonKind.soft,
            onTap: () => Navigator.of(context).pop()),
      ]);
    } else if (p == null) {
      body.addAll([
        _title('Delete bill ${b.name}?'),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 24),
          child: Center(
              child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
        ),
      ]);
    } else if (p.held != null) {
      body
        ..clear()
        ..addAll(blRefusedBody(
          title: 'Bill ${b.name} cannot be deleted here',
          heading: billRefusalHeading(p.heldCode),
          reason: p.held!,
          next: p.heldCode == 'BILL_HAS_RETURN'
              ? BlNextStep('Open Returns', _openReturns)
              : null,
          onClose: () => Navigator.of(context).pop(),
        ));
    } else {
      final valueStyle = Bl.tight(14, w: FontWeight.w600);
      final first = (b.clientName ?? '').trim().split(RegExp(r'\s+')).first;
      final after = b.clientId == null ? null : p.owedAfter;
      final cashLabel = p.method == 'CASH' ? 'Cash book' : 'Bank / UPI entry';
      body.addAll([
        _title('Delete bill ${b.name}?'),
        const SizedBox(height: 6),
        Text(billDeleteBody(p, clientName: b.clientName),
            textAlign: TextAlign.center,
            style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
        Container(
          margin: const EdgeInsets.only(top: 14),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
              color: Bl.tile, borderRadius: BorderRadius.circular(12)),
          child: Column(
            children: [
              _detail(
                  'Bill',
                  Text(
                      [
                        Money.inr(p.total),
                        _methodLabel(p.method),
                        if (p.date != null) _short(p.date),
                      ].join(' · '),
                      textAlign: TextAlign.right,
                      style: valueStyle)),
              _detail(
                  'Stock back',
                  Text(
                      p.voided
                          ? 'Already back'
                          : p.products == 0
                              ? 'Nothing listed'
                              : '${p.products} product${p.products == 1 ? '' : 's'}, '
                                  '${_pieces(p.pieces)} piece${p.pieces == 1 ? '' : 's'}',
                      textAlign: TextAlign.right,
                      style: valueStyle)),
              if (after != null)
                _detail(
                    '${first.isEmpty ? 'Client' : first} owes after',
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(
                            text: _owed(after),
                            style: Bl.tight(14,
                                w: FontWeight.w600,
                                c: after > 0.5 ? Bl.redDeep : Bl.ink)),
                        TextSpan(
                            text: ' now ${_owed(p.owedNow!)}',
                            style: Bl.inter(12, w: FontWeight.w500, c: const Color(0xFF7A8088))),
                      ]),
                      textAlign: TextAlign.right,
                    )),
              _detail(
                  p.ownMoney > 0.004 ? cashLabel : 'Cash book',
                  Text(
                      p.ownMoney > 0.004
                          ? '− ${Money.inr(p.ownMoney)} entry removed'
                          : 'No change',
                      textAlign: TextAlign.right,
                      style: valueStyle),
                  last: true),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Text('This cannot be undone. To bring it back, make the bill again.',
            textAlign: TextAlign.center,
            style: Bl.inter(12, w: FontWeight.w500, c: Bl.body, h: 1.45)),
        if (_error != null) _errorBox(_error!),
        const SizedBox(height: 16),
        BlSlide('Slide to delete bill', danger: true, onConfirmed: _delete),
        const SizedBox(height: 8),
        BlButton('Keep it',
            kind: BlButtonKind.soft,
            onTap: _busy ? null : () => Navigator.of(context).pop()),
      ]);
    }
    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: body,
      ),
    );
  }
}
