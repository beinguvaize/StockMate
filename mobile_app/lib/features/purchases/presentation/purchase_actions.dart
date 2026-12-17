// A purchase's actions on the phone: Open, Edit (on the computer), Delete.
//
// A bill of more than one line asks first (board 06): the whole bill, or one
// line entered by mistake. One line is delete_purchase with p_whole_bill
// false on that line's id, the web's one-line delete (PR 258): only that
// line's own returns and supplier payments hold it.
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
import 'package:mobile_app/core/design/bl_refused.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart'
    show Purchase;
import 'package:mobile_app/features/returns/presentation/purchase_return_form_screen.dart';
import 'package:mobile_app/core/plan/renew_poster.dart' show isPlanLockedOrPoster, planEndedSaveFailure;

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

/// The menu: Open, Edit on the computer, [extra] (the Purchase Order
/// screen's Mark pending / Mark ordered), Delete. [online] false: held.
List<BlMenuAction> purchaseMenuActions(
        {bool showOpen = false,
        bool? online,
        List<BlMenuAction> extra = const []}) =>
    [
      if (showOpen) const BlMenuAction('open', blOpenIcon, 'Open purchase'),
      const BlMenuAction('edit', blEditIcon, 'Edit purchase',
          held: kPurchaseEditHeld),
      ...extra,
      BlMenuAction('delete', blTrashIcon, 'Delete purchase',
          danger: true, held: online == false ? kNeedsInternetPurchase : null),
    ];

/// Opens the purchase menu at [anchor]. True once the purchase is deleted.
Future<bool> openPurchaseMenu(BuildContext context, WidgetRef ref,
    {required BuildContext anchor,
    required PurchaseTarget purchase,
    VoidCallback? onOpen,
    List<BlMenuAction> extra = const [],
    void Function(String value)? onExtra}) async {
  bool? online;
  try {
    online = await ref.read(moneyActionsProvider).isOnline();
  } catch (_) {}
  if (!context.mounted || !anchor.mounted) return false;
  final picked = await showBlRowMenu(context,
      anchor: anchor,
      actions: purchaseMenuActions(
          showOpen: onOpen != null, online: online, extra: extra),
      semanticLabel: '${purchase.name} actions');
  if (!context.mounted) return false;
  if (picked == 'open') onOpen?.call();
  if (picked != null && extra.any((a) => a.value == picked)) {
    onExtra?.call(picked);
  }
  if (picked == 'delete') return confirmDeletePurchase(context, ref, purchase);
  return false;
}

/// The delete confirmation. True once deleted.
Future<bool> confirmDeletePurchase(
    BuildContext context, WidgetRef ref, PurchaseTarget purchase) async {
  // Plan ended: deleting a purchase changes an entry; the poster opens instead.
  if (isPlanLockedOrPoster(context, ref)) return false;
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

/// What deleting the bill (or one line of it) does, from the server's own
/// rows.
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

  /// The server's refusal code behind [held] (PURCHASE_GOODS_USED ...), or
  /// the same code for the phone's own pre-check. Null: no code.
  final String? heldCode;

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
    this.heldCode,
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
    String? held, code;
    if (returns > 0) {
      held = kPurchaseReturnHeld;
      code = 'PURCHASE_HAS_RETURN';
    } else if (laterPayments.count > 0) {
      final c = laterPayments.count;
      held = '$c ${c == 1 ? 'payment' : 'payments'} of '
          '${Money.inr(laterPayments.sum)} to the supplier '
          '${c == 1 ? 'is' : 'are'} recorded against this bill. Delete '
          '${c == 1 ? 'it' : 'them'} first (Supplier, Payments), then delete the bill.';
      code = 'PURCHASE_HAS_PAYMENTS';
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
      heldCode: code,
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

/// Board 07: "This line of ₹5,920 is removed from Purchases and from HUL
/// Stockist's account. Its 40 pieces come back out of stock. You owe HUL
/// Stockist ₹5,920 less." (the web's one-line wording, PR 258).
String purchaseLineDeleteBody(PurchaseDeletePreview p, {String? supplierName}) {
  final name = (supplierName ?? '').trim();
  final who = name.isEmpty ? 'the supplier' : name;
  final from = name.isEmpty ? "the supplier's account" : "$name's account";
  final stock = p.pieces > 0
      ? ' Its ${_pieces(p.pieces)} ${p.pieces == 1 ? 'piece comes' : 'pieces come'} back out of stock'
      : '';
  final cash = p.paidWithBill > 0.004
      ? '${stock.isEmpty ? ' The' : ', and the'} ${Money.inr(p.paidWithBill)} '
          'paid with it is put back in your accounts.'
      : (stock.isEmpty ? '' : '.');
  final owes = p.owedOnBill > 0.004
      ? ' You owe $who ${Money.inr(p.owedOnBill)} less.'
      : '';
  return 'This line of ${Money.inr(p.total)} is removed from Purchases and '
      'from $from.$stock$cash$owes';
}

/// The heading over the reason in the refused sheet (board 08).
String? purchaseRefusalHeading(String? code) => switch (code) {
      'PURCHASE_GOODS_USED' => 'Some of these goods are already sold',
      'PURCHASE_STOCK_SHORT' => 'Less stock is left than the bill added',
      'PURCHASE_HAS_PAYMENTS' => 'A payment is recorded against it',
      'PURCHASE_HAS_RETURN' => 'Goods were already returned',
      _ => null,
    };

/// Refusals a purchase return is the way out of: what is left of the goods
/// goes back to the supplier instead (board 08's "Make a purchase return").
const purchaseReturnNextCodes = {'PURCHASE_GOODS_USED', 'PURCHASE_STOCK_SHORT'};

class DeletePurchaseSheet extends ConsumerStatefulWidget {
  final PurchaseTarget purchase;
  const DeletePurchaseSheet({super.key, required this.purchase});

  @override
  ConsumerState<DeletePurchaseSheet> createState() => _DeletePurchaseSheetState();
}

enum _Scope { whole, line }

class _DeletePurchaseSheetState extends ConsumerState<DeletePurchaseSheet> {
  /// The bill's live lines, as the server has them.
  List<Map<String, dynamic>> _lines = const [];
  Map<String, String> _names = const {};
  double? _owedNow;

  /// The whole bill's figures (and its own hold, if any).
  PurchaseDeletePreview? _whole;

  /// What the confirmation (or the refusal) shows now.
  PurchaseDeletePreview? _p;

  /// Board 06: whole bill or one line, for a bill of more than one line.
  bool _choosing = false;
  _Scope? _scope;
  String? _pickedLine;

  /// The one line being deleted. Null: the whole bill.
  String? _lineId;
  bool _checkingLine = false;

  String? _loadError;
  bool _busy = false;
  String? _error;

  PurchaseTarget get t => widget.purchase;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Map<String, dynamic>? _line(String? id) {
    for (final l in _lines) {
      if ('${l['id']}' == id) return l;
    }
    return null;
  }

  String _lineName(Map<String, dynamic> l) {
    final n = (_names['${l['linked_product_id']}'] ?? '').trim();
    if (n.isNotEmpty) return n;
    final i = _lines.indexOf(l);
    return 'Line ${i < 0 ? 1 : i + 1}';
  }

  Future<void> _load() async {
    setState(() {
      _loadError = null;
      _p = null;
      _choosing = false;
      _lineId = null;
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
        _lines = lines;
        if (lines.isEmpty) {
          return PurchaseDeletePreview.fromServer(
              lines: lines, returns: 0, laterPayments: (count: 0, sum: 0.0));
        }
        final ids = [for (final l in lines) '${l['id']}'];
        final supplierId = lines.first['supplier_id']?.toString();
        final productIds = {
          for (final l in lines)
            if ((l['linked_product_id'] ?? '').toString().isNotEmpty)
              '${l['linked_product_id']}',
        }.toList();
        final r = await Future.wait<dynamic>([
          api.purchaseReturnCount(ctx.tenantId, ids),
          api.purchaseLaterPayments(ctx.tenantId, ids),
          if (supplierId != null && supplierId.isNotEmpty)
            api.supplierOwed(ctx.tenantId, supplierId),
        ]);
        _owedNow = r.length > 2 ? r[2] as double : null;
        if (lines.length > 1) {
          // Names only label the lines to pick from: a failed read leaves
          // "Line 1", "Line 2" and is logged, never blocks the delete.
          try {
            _names = await api.productNames(ctx.tenantId, productIds);
          } catch (e) {
            debugPrint('[purchase-delete] product names not read: $e');
          }
        }
        return PurchaseDeletePreview.fromServer(
          lines: lines,
          returns: r[0] as int,
          laterPayments: r[1] as ({int count, double sum}),
          owedNow: _owedNow,
        );
      });
      if (!mounted) return;
      setState(() {
        _whole = p;
        // A bill of several lines asks first: all of it, or one line. Its
        // own hold (a payment or return against some line) belongs to the
        // whole bill, so it is shown once that is picked.
        if (_lines.length > 1 && (p.held == null || p.heldCode != null)) {
          _choosing = true;
        } else {
          _p = p;
        }
      });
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

  /// Continue on board 06.
  Future<void> _continue() async {
    if (_scope == _Scope.whole) {
      setState(() {
        _choosing = false;
        _lineId = null;
        _p = _whole;
      });
      return;
    }
    final line = _line(_pickedLine);
    if (line == null) return;
    setState(() {
      _checkingLine = true;
      _loadError = null;
    });
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final id = '${line['id']}';
      // The line's own returns and payments: a payment on another line holds
      // the whole bill, not this line (the web's rule).
      final p = await onlineOnly(api, kNeedsInternetPurchase, () async {
        final r = await Future.wait<dynamic>([
          api.purchaseReturnCount(ctx.tenantId, [id]),
          api.purchaseLaterPayments(ctx.tenantId, [id]),
        ]);
        return PurchaseDeletePreview.fromServer(
          lines: [line],
          returns: r[0] as int,
          laterPayments: r[1] as ({int count, double sum}),
          owedNow: _owedNow,
        );
      });
      if (!mounted) return;
      setState(() {
        _checkingLine = false;
        _choosing = false;
        _lineId = id;
        _p = p;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checkingLine = false;
        _loadError = e is String
            ? e
            : 'Could not check this line with the server. Check your '
                'internet and try again. (${serverReason(e)})';
      });
    }
  }

  Future<void> _delete() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = ref.read(moneyActionsProvider);
    final lineId = _lineId;
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final r = await onlineOnly(
          api,
          kNeedsInternetPurchase,
          () => api.deletePurchase(ctx.tenantId, lineId ?? t.id,
              wholeBill: lineId == null));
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
      final stock = p.pieces > 0 || p.lines > 0 ? ' Its stock came back out.' : '';
      Navigator.of(context).pop(r['already_deleted'] == true
          ? 'Purchase ${t.name} was already deleted.'
          : lineId != null
              ? 'The line was deleted from ${t.name}.$stock'
              : 'Purchase ${t.name} deleted.$stock');
    } catch (e) {
      if (planEndedSaveFailure(context, e)) {
        if (mounted) setState(() => _busy = false);
        return;
      }
      debugPrint('[purchase-delete] ${lineId ?? t.id} failed: $e');
      if (!mounted) return;
      if (isMissingFunction(e)) {
        setState(() {
          _busy = false;
          _p = const PurchaseDeletePreview(held: kPurchaseDeleteOldServer);
        });
        return;
      }
      final code = refusalCode(e);
      if (purchaseHeldCodes.contains(code)) {
        setState(() {
          _busy = false;
          _p = PurchaseDeletePreview(held: serverReason(e), heldCode: code);
        });
        return;
      }
      setState(() {
        _busy = false;
        _error = writeFailureText(e, where: 'Purchases');
      });
    }
  }

  /// Board 08's next step: the return form for the line in question.
  void _makeReturn() {
    final line = _line(_lineId) ?? _line(t.id) ?? (_lines.isEmpty ? null : _lines.first);
    if (line == null) return;
    final nav = Navigator.of(context);
    nav.pop();
    nav.push(MaterialPageRoute(
        builder: (_) => PurchaseReturnFormScreen(purchase: Purchase.fromMap(line))));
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

  Widget _spinner() => const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(
            child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
      );

  /// One of the two big choices on board 06.
  Widget _choice(_Scope scope, String title, String sub) {
    final on = _scope == scope;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: on,
      button: true,
      label: '$title. $sub',
      excludeSemantics: true,
      child: BlTap(
        onTap: () => setState(() => _scope = scope),
        child: Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: on ? Bl.white : const Color(0xFFF6F5F3),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
                color: on ? Bl.ink : Colors.transparent, width: 2),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _radio(on, 22, on ? 7 : 2),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Bl.tight(14, w: FontWeight.w600, ls: 0)),
                    const SizedBox(height: 2),
                    Text(sub,
                        style: Bl.inter(12.5,
                            c: const Color(0xFF6E737A), h: 1.4)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _radio(bool on, double size, double border) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
              color: on ? Bl.ink : const Color(0xFFC9C7C3), width: border),
        ),
      );

  List<Widget> _chooseBody() {
    final w = _whole!;
    final n = _lines.length;
    return [
      BlSheetTitle('Delete from ${t.name}', size: 16),
      const SizedBox(height: 8),
      Text(
          'This bill has $n products. Delete all of it, or just one line that '
          'was entered by mistake.',
          style: Bl.inter(13.5, c: const Color(0xFF6E737A), h: 1.45)),
      _choice(_Scope.whole, 'The whole bill',
          '$n products, ${Money.inr(w.total)}. All of it comes back out of stock.'),
      _choice(_Scope.line, 'One line only',
          'Pick the product. The rest of the bill stays as it is.'),
      if (_scope == _Scope.line)
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
          child: Column(
            children: [
              for (final l in _lines)
                Builder(builder: (_) {
                  final id = '${l['id']}';
                  final on = _pickedLine == id;
                  final name = _lineName(l);
                  final amount = Money.inr(
                      (l['total_amount'] as num?)?.toDouble() ??
                          double.tryParse('${l['total_amount']}') ??
                          0);
                  return Semantics(
                    inMutuallyExclusiveGroup: true,
                    checked: on,
                    button: true,
                    label: '$name, $amount',
                    excludeSemantics: true,
                    child: BlTap(
                      onTap: () => setState(() => _pickedLine = id),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 44),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 2, vertical: 9),
                        decoration: const BoxDecoration(
                            border: Border(
                                bottom: BorderSide(color: Color(0xFFECEBE9)))),
                        child: Row(
                          children: [
                            _radio(on, 20, on ? 6 : 2),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Bl.inter(13.5, w: FontWeight.w500)),
                            ),
                            Text(amount,
                                style: Bl.tight(13.5,
                                    w: FontWeight.w600, ls: 0)),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
            ],
          ),
        ),
      if (_loadError != null) _errorBox(_loadError!),
      const SizedBox(height: 16),
      BlButton('Continue',
          loading: _checkingLine,
          onTap: _checkingLine ||
                  _scope == null ||
                  (_scope == _Scope.line && _pickedLine == null)
              ? null
              : _continue),
      const SizedBox(height: 8),
      BlButton('Keep it',
          kind: BlButtonKind.soft,
          onTap: _checkingLine ? null : () => Navigator.of(context).pop()),
    ];
  }

  List<Widget> _confirmBody(PurchaseDeletePreview p) {
    final valueStyle = Bl.tight(14, w: FontWeight.w600);
    final name = (t.supplierName ?? '').trim();
    final first = name.isEmpty ? '' : name.split(RegExp(r'\s+')).first;
    final after = p.owedAfter;
    final line = _line(_lineId);
    final oneLine = line != null;
    return [
      const SizedBox(height: 6),
      _bin(),
      const SizedBox(height: 10),
      _title(oneLine
          ? 'Delete ${_lineName(line)} from ${t.name}?'
          : 'Delete purchase ${t.name}?'),
      const SizedBox(height: 6),
      Text(
          oneLine
              ? purchaseLineDeleteBody(p, supplierName: t.supplierName)
              : purchaseDeleteBody(p, supplierName: t.supplierName),
          textAlign: TextAlign.center,
          style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
      Container(
        margin: const EdgeInsets.only(top: 14),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration:
            BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(12)),
        child: Column(
          children: [
            _detail(
                oneLine ? 'Line' : 'Bill',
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
      Text(
          oneLine
              ? 'This cannot be undone. To bring it back, add the line again on the computer.'
              : 'This cannot be undone. To bring it back, record the purchase again.',
          textAlign: TextAlign.center,
          style: Bl.inter(12, w: FontWeight.w500, c: Bl.body, h: 1.45)),
      if (_error != null) _errorBox(_error!),
      const SizedBox(height: 16),
      BlSlide(oneLine ? 'Slide to delete line' : 'Slide to delete purchase',
          danger: true, onConfirmed: _delete),
      const SizedBox(height: 8),
      BlButton('Keep it',
          kind: BlButtonKind.soft,
          onTap: _busy ? null : () => Navigator.of(context).pop()),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    final List<Widget> kids;
    if (_loadError != null && !_choosing) {
      kids = [
        const SizedBox(height: 6),
        _bin(),
        const SizedBox(height: 10),
        _title('Delete purchase ${t.name}?'),
        _errorBox(_loadError!),
        const SizedBox(height: 14),
        BlButton('Try again', onTap: _load),
        const SizedBox(height: 8),
        BlButton('Close',
            kind: BlButtonKind.soft, onTap: () => Navigator.of(context).pop()),
      ];
    } else if (_choosing) {
      kids = _chooseBody();
    } else if (p == null) {
      kids = [
        const SizedBox(height: 6),
        _bin(),
        const SizedBox(height: 10),
        _title('Delete purchase ${t.name}?'),
        _spinner(),
      ];
    } else if (p.held != null) {
      kids = blRefusedBody(
        title: _lineId != null
            ? 'This line cannot be deleted'
            : 'Purchase ${t.name} cannot be deleted',
        heading: purchaseRefusalHeading(p.heldCode),
        reason: p.held!,
        next: purchaseReturnNextCodes.contains(p.heldCode) && _lines.isNotEmpty
            ? BlNextStep('Make a purchase return', _makeReturn)
            : null,
        onClose: () => Navigator.of(context).pop(),
      );
    } else {
      kids = _confirmBody(p);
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
