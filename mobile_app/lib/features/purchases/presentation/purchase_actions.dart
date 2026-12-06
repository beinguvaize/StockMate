// A purchase's actions on the phone: Open, Edit (on the computer), Delete.
//
// Delete is delete_purchase (server 20270105), the whole bill: its stock
// comes back out of the store it went into, its batch is closed, what it
// added to the supplier's balance is taken back, and its own cash entry and
// journal go. It needs the internet and is never queued. The server refuses,
// in a plain sentence, a bill with a return, with later payments, with goods
// already sold, or with less stock left than it added; that sentence is
// shown as it is.
//
// On a server without delete_purchase (production before 20270105) Delete
// stays held with the reason: nothing is written from the phone instead.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

const kNeedsInternetPurchase = 'Deleting a purchase needs the internet.';
const kPurchaseEditHeld = 'Edit this bill on the computer.';
/// delete_purchase found no purchase with this id: nothing was deleted.
const kPurchaseNotOnServer =
    'This purchase was not found on the server, so nothing was deleted. Refresh Purchases.';

const kPurchaseDeleteOldServer =
    'A purchase cannot be deleted from the phone yet: this server has no step '
    'that takes its stock back out with what you owe. Make a purchase return '
    'instead, or delete it on the computer once the server is updated.';
const kPurchaseReturnHeld =
    'Goods from this bill were returned to the supplier, so it cannot be '
    'deleted. A purchase return cannot be undone yet.';

/// Refusals the server gives for a purchase that cannot be deleted at all.
const purchaseHeldCodes = {
  'PURCHASE_HAS_RETURN',
  'PURCHASE_HAS_PAYMENTS',
  'PURCHASE_GOODS_USED',
  'PURCHASE_STOCK_SHORT',
  'PURCHASE_DELETE_WHOLE_BILL',
  'BILL_DELETE_NOT_ALLOWED',
};

String _short(String? iso) {
  final d = DateTime.tryParse(iso ?? '');
  return d == null ? (iso ?? '') : '${d.day} ${_mon[d.month - 1]}';
}

String _owes(double v) =>
    v < -0.5 ? '${Money.inr(-v)} advance' : Money.inr(v < 0 ? 0 : v);

bool _isCredit(String? t) =>
    const ['CREDIT', 'UDHAAR', 'POST-CAPITAL'].contains((t ?? '').toUpperCase());

/// The purchase a menu is about.
class PurchaseTarget {
  final String id;
  final String name; // "PO-1A2B3C4D"
  final String? supplierName;
  const PurchaseTarget({required this.id, required this.name, this.supplierName});
}

/// The menu: Open, Edit on the computer, Delete. [online] false: held.
List<BlMenuAction> purchaseMenuActions({bool showOpen = false, bool? online}) => [
      if (showOpen) const BlMenuAction('open', blOpenIcon, 'Open purchase'),
      const BlMenuAction('edit', blEditIcon, 'Edit purchase',
          held: kPurchaseEditHeld),
      BlMenuAction('delete', blTrashIcon, 'Delete purchase',
          danger: true, held: online == false ? kNeedsInternetPurchase : null),
    ];

/// Opens the purchase menu at [anchor]. True once the purchase is deleted.
Future<bool> openPurchaseMenu(BuildContext context, WidgetRef ref,
    {required BuildContext anchor,
    required PurchaseTarget purchase,
    VoidCallback? onOpen}) async {
  bool? online;
  try {
    online = await ref.read(moneyActionsProvider).isOnline();
  } catch (_) {}
  if (!context.mounted || !anchor.mounted) return false;
  final picked = await showBlRowMenu(context,
      anchor: anchor,
      actions: purchaseMenuActions(showOpen: onOpen != null, online: online),
      semanticLabel: '${purchase.name} actions');
  if (!context.mounted) return false;
  if (picked == 'open') onOpen?.call();
  if (picked == 'delete') return confirmDeletePurchase(context, ref, purchase);
  return false;
}

/// The delete confirmation. True once deleted.
Future<bool> confirmDeletePurchase(
    BuildContext context, WidgetRef ref, PurchaseTarget purchase) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final done = await showBlSheet<String>(
    context: context,
    builder: (_) => DeletePurchaseSheet(purchase: purchase),
  );
  if (done == null) return false;
  messenger?.showSnackBar(
      SnackBar(content: Text(done), behavior: SnackBarBehavior.floating));
  ref.invalidate(supplierOutstandingProvider);
  ref.invalidate(supplierAgingProvider);
  ref.invalidate(suppliersProvider);
  return true;
}

/// What deleting the bill does, from the server's own rows.
class PurchaseDeletePreview {
  final double total;
  final bool credit;
  final String? date;
  final int lines;
  final double pieces;

  /// Paid with the bill (its own cash entry), which leaves the books.
  final double paidWithBill;

  /// What the bill still adds to what you owe the supplier.
  final double owedOnBill;
  final double? owedNow;
  final String? held;

  const PurchaseDeletePreview({
    this.total = 0,
    this.credit = false,
    this.date,
    this.lines = 0,
    this.pieces = 0,
    this.paidWithBill = 0,
    this.owedOnBill = 0,
    this.owedNow,
    this.held,
  });

  double? get owedAfter => owedNow == null ? null : owedNow! - owedOnBill;

  factory PurchaseDeletePreview.fromServer({
    required List<Map<String, dynamic>> lines,
    required int returns,
    required ({int count, double sum}) laterPayments,
    double? owedNow,
  }) {
    double n(dynamic v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
    if (lines.isEmpty || lines.first['deleted_at'] != null) {
      return const PurchaseDeletePreview(held: 'This purchase is already deleted.');
    }
    var total = 0.0, pieces = 0.0, paid = 0.0, owed = 0.0;
    var credit = false;
    for (final l in lines) {
      final t = n(l['total_amount']);
      final p = n(l['paid_amount']);
      final isCredit = _isCredit(l['payment_type']?.toString());
      credit = credit || isCredit;
      total += t;
      pieces += n(l['quantity']);
      if (isCredit) {
        paid += p;
        owed += (t - p) > 0 ? t - p : 0;
      } else {
        // An old cash bill with no paid figure: the cash went out with it.
        paid += p > 0 ? p : t;
      }
    }
    String? held;
    if (returns > 0) {
      held = kPurchaseReturnHeld;
    } else if (laterPayments.count > 0) {
      final c = laterPayments.count;
      held = '$c ${c == 1 ? 'payment' : 'payments'} of '
          '${Money.inr(laterPayments.sum)} to the supplier '
          '${c == 1 ? 'is' : 'are'} recorded against this bill. Delete '
          '${c == 1 ? 'it' : 'them'} first (Supplier, Payments), then delete the bill.';
    }
    return PurchaseDeletePreview(
      total: total,
      credit: credit,
      date: lines.first['date']?.toString(),
      lines: lines.length,
      pieces: pieces,
      paidWithBill: paid,
      owedOnBill: owed,
      owedNow: owedNow,
      held: held,
    );
  }
}

String _pieces(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

String purchaseDeleteBody(PurchaseDeletePreview p, {String? supplierName}) {
  final name = (supplierName ?? '').trim();
  final who = name.isEmpty ? 'the supplier' : name;
  final stock = p.lines == 0
      ? ''
      : ' Its ${p.lines} product${p.lines == 1 ? '' : 's'} come back out of stock.';
  final owe = p.owedOnBill > 0.004
      ? ' What you owe $who goes down by ${Money.inr(p.owedOnBill)}.'
      : '';
  final cash = p.paidWithBill > 0.004
      ? ' The ${Money.inr(p.paidWithBill)} paid with it comes back into your accounts.'
      : '';
  return 'The ${Money.inr(p.total)} bill from $who is removed from Purchases.'
      '$stock$owe$cash';
}

class DeletePurchaseSheet extends ConsumerStatefulWidget {
  final PurchaseTarget purchase;
  const DeletePurchaseSheet({super.key, required this.purchase});

  @override
  ConsumerState<DeletePurchaseSheet> createState() => _DeletePurchaseSheetState();
}

class _DeletePurchaseSheetState extends ConsumerState<DeletePurchaseSheet> {
  PurchaseDeletePreview? _p;
  String? _loadError;
  bool _busy = false;
  String? _error;

  PurchaseTarget get t => widget.purchase;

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
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final p = await onlineOnly(api, kNeedsInternetPurchase, () async {
        if (!await api.deletePurchaseAvailable(ctx.tenantId)) {
          return const PurchaseDeletePreview(held: kPurchaseDeleteOldServer);
        }
        final lines = await api.purchaseBillLines(ctx.tenantId, t.id);
        if (lines.isEmpty) {
          return PurchaseDeletePreview.fromServer(
              lines: lines, returns: 0, laterPayments: (count: 0, sum: 0.0));
        }
        final ids = [for (final l in lines) '${l['id']}'];
        final supplierId = lines.first['supplier_id']?.toString();
        final r = await Future.wait<dynamic>([
          api.purchaseReturnCount(ctx.tenantId, ids),
          api.purchaseLaterPayments(ctx.tenantId, ids),
          if (supplierId != null && supplierId.isNotEmpty)
            api.supplierOwed(ctx.tenantId, supplierId),
        ]);
        return PurchaseDeletePreview.fromServer(
          lines: lines,
          returns: r[0] as int,
          laterPayments: r[1] as ({int count, double sum}),
          owedNow: r.length > 2 ? r[2] as double : null,
        );
      });
      if (mounted) setState(() => _p = p);
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = e is String
          ? e
          : isMissingColumn(e) || isMissingFunction(e)
              ? kPurchaseDeleteOldServer
              : 'Could not check this purchase with the server. Check your '
                  'internet and try again. (${serverReason(e)})');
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
      final r = await onlineOnly(api, kNeedsInternetPurchase,
          () => api.deletePurchase(ctx.tenantId, t.id));
      if (!mounted) return;
      // The server has no purchase with this id (server 20270136 answers
      // not_found instead of raising): nothing was deleted, so do not say so.
      if (r['not_found'] == true) {
        setState(() {
          _busy = false;
          _p = const PurchaseDeletePreview(held: kPurchaseNotOnServer);
        });
        return;
      }
      final p = _p!;
      Navigator.of(context).pop(r['already_deleted'] == true
          ? 'Purchase ${t.name} was already deleted.'
          : 'Purchase ${t.name} deleted.'
              '${p.lines > 0 ? ' Its stock came back out.' : ''}');
    } catch (e) {
      if (!mounted) return;
      if (isMissingFunction(e)) {
        setState(() {
          _busy = false;
          _p = const PurchaseDeletePreview(held: kPurchaseDeleteOldServer);
        });
        return;
      }
      if (purchaseHeldCodes.contains(refusalCode(e))) {
        setState(() {
          _busy = false;
          _p = PurchaseDeletePreview(held: serverReason(e));
        });
        return;
      }
      setState(() {
        _busy = false;
        _error = writeFailureText(e, where: 'Purchases');
      });
    }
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

  Widget _title(String s) => Semantics(
        header: true,
        child: Text(s,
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
    final kids = <Widget>[
      const SizedBox(height: 6),
      Center(
        child: Container(
          width: 48,
          height: 48,
          alignment: Alignment.center,
          decoration:
              const BoxDecoration(color: Bl.redSoft, shape: BoxShape.circle),
          child: const BlIcon(blTrashIcon, size: 20, color: Bl.redDeep),
        ),
      ),
      const SizedBox(height: 10),
    ];
    Widget close() => BlButton('Close',
        kind: BlButtonKind.soft, onTap: () => Navigator.of(context).pop());
    if (_loadError != null) {
      kids.addAll([
        _title('Delete purchase ${t.name}?'),
        _errorBox(_loadError!),
        const SizedBox(height: 14),
        BlButton('Try again', onTap: _load),
        const SizedBox(height: 8),
        close(),
      ]);
    } else if (p == null) {
      kids.addAll([
        _title('Delete purchase ${t.name}?'),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 24),
          child: Center(
              child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
        ),
      ]);
    } else if (p.held != null) {
      kids.addAll([
        _title('Purchase ${t.name} cannot be deleted here'),
        const SizedBox(height: 6),
        Text(p.held!,
            textAlign: TextAlign.center,
            style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
        const SizedBox(height: 14),
        close(),
      ]);
    } else {
      final valueStyle = Bl.tight(14, w: FontWeight.w600);
      final name = (t.supplierName ?? '').trim();
      final first = name.isEmpty ? '' : name.split(RegExp(r'\s+')).first;
      final after = p.owedAfter;
      kids.addAll([
        _title('Delete purchase ${t.name}?'),
        const SizedBox(height: 6),
        Text(purchaseDeleteBody(p, supplierName: t.supplierName),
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
                        p.credit ? 'Credit' : 'Paid',
                        if (p.date != null) _short(p.date),
                      ].join(' · '),
                      textAlign: TextAlign.right,
                      style: valueStyle)),
              _detail(
                  'Stock out',
                  Text(
                      '${p.lines} product${p.lines == 1 ? '' : 's'}, '
                      '${_pieces(p.pieces)} piece${p.pieces == 1 ? '' : 's'}',
                      textAlign: TextAlign.right,
                      style: valueStyle)),
              if (after != null)
                _detail(
                    'You owe ${first.isEmpty ? 'them' : first} after',
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(
                            text: _owes(after),
                            style: Bl.tight(14,
                                w: FontWeight.w600,
                                c: after > 0.5 ? Bl.redDeep : Bl.ink)),
                        TextSpan(
                            text: ' now ${_owes(p.owedNow!)}',
                            style: Bl.inter(12,
                                w: FontWeight.w500, c: const Color(0xFF7A8088))),
                      ]),
                      textAlign: TextAlign.right,
                    )),
              _detail(
                  'Cash book',
                  Text(
                      p.paidWithBill > 0.004
                          ? '${Money.inr(p.paidWithBill)} paid-out entry removed'
                          : 'No change',
                      textAlign: TextAlign.right,
                      style: valueStyle),
                  last: true),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Text('This cannot be undone. To bring it back, record the purchase again.',
            textAlign: TextAlign.center,
            style: Bl.inter(12, w: FontWeight.w500, c: Bl.body, h: 1.45)),
        if (_error != null) _errorBox(_error!),
        const SizedBox(height: 14),
        BlButton('Delete purchase',
            kind: BlButtonKind.danger,
            loading: _busy,
            onTap: _busy ? null : _delete),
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
        children: kids,
      ),
    );
  }
}
