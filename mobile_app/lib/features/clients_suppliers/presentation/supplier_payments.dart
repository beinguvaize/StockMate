// Money paid to a supplier, on the Supplier screen: each payment row has the
// same ⋮ as a client's payment (Edit payment / Delete payment), the same
// editor sheet and the same "Delete this payment?" sheet.
//
// Both actions are one server call each, unchanged: edit_supplier_payment and
// delete_supplier_payment. They need the internet and are never queued: a
// delete replayed after it already landed is refused ("already deleted") and
// would sit in the queue as a failure the person did not cause. On the sheet,
// a second press after an unclear try that meets "already deleted" is the
// first try having landed, and is reported as done.
//
// One "Pay supplier" can be saved as several rows (one per bill it paid, and
// the advance it left). delete_supplier_payment removes all of them together,
// so the delete sheet says so and shows the whole amount.
//
// Purchases have their own menu and delete sheet: purchase_actions.dart.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/feature_gate.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const _greenDeep = Color(0xFF17663A);
const _grey = Color(0xFF7A8088);

const kNeedsInternetPayment = 'Changing a payment needs the internet.';
const kCreditNoteHeld =
    'This links a credit note to a bill, so it is changed on the computer.';

String _short(String iso, {bool year = false}) {
  final d = DateTime.tryParse(iso);
  if (d == null) return iso;
  return '${d.day} ${_mon[d.month - 1]}${year ? ' ${d.year}' : ''}';
}

String _iso(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

String methodLabel(String m) => switch (m.toUpperCase()) {
      'CASH' => 'Cash',
      'CARD' => 'Card',
      'UPI' => 'UPI',
      'BANK' => 'Bank Transfer',
      'CHEQUE' => 'Cheque',
      'CREDIT_NOTE' => 'Credit note',
      _ => m,
    };

String _owes(double v) =>
    v < -0.5 ? '${Money.inr(-v)} advance' : Money.inr(v < 0 ? 0 : v);

class SupplierPayment {
  final String id;
  final String supplierId;
  final double amount;
  final String method;
  final String? referenceNo;
  final String date;
  final String? note;
  final String? purchaseId;
  final DateTime? createdAt;
  const SupplierPayment({
    required this.id,
    required this.supplierId,
    required this.amount,
    required this.method,
    required this.date,
    this.referenceNo,
    this.note,
    this.purchaseId,
    this.createdAt,
  });

  factory SupplierPayment.fromJson(Map<String, dynamic> j) => SupplierPayment(
        id: j['id'].toString(),
        supplierId: (j['supplier_id'] ?? '').toString(),
        amount: (j['amount'] as num?)?.toDouble() ?? 0,
        method: ((j['payment_method'] as String?) ?? 'CASH').toUpperCase(),
        referenceNo: j['reference_no'] as String?,
        date: (j['date'] ?? '').toString().split('T').first,
        note: j['note'] as String?,
        purchaseId: j['purchase_id'] as String?,
        createdAt: DateTime.tryParse('${j['created_at'] ?? ''}'),
      );

  bool get isCreditNote => method == 'CREDIT_NOTE';
}

/// The rows delete_supplier_payment removes together with [id]: the same
/// rule as the server, so the sheet can say the whole amount first.
///   root: strip "-APPn" (an advance's use) to the advance, then "-N" (a
///   slice of one Pay) to its first row when both were saved together.
///   group: the root, its "-N" slices saved with it, "-APPn" uses of it, and
///   "-N-APPn" uses of those slices.
List<SupplierPayment> supplierPaymentGroup(
    SupplierPayment self, List<SupplierPayment> all) {
  final byId = {for (final p in all) p.id: p};
  var root = self.id;
  var rootAt = self.createdAt;
  final app = RegExp(r'-APP[0-9]+$');
  if (app.hasMatch(root)) {
    final parent = byId[root.replaceFirst(app, '')];
    if (parent != null && parent.supplierId == self.supplierId) {
      root = parent.id;
      rootAt = parent.createdAt;
    }
  }
  final slice = RegExp(r'-[0-9]+$');
  if (slice.hasMatch(root)) {
    final parent = byId[root.replaceFirst(slice, '')];
    if (parent != null &&
        parent.supplierId == self.supplierId &&
        parent.createdAt == rootAt) {
      root = parent.id;
    }
  }
  final rootRow = byId[root];
  final at = rootRow?.createdAt;
  return [
    for (final p in all)
      if (p.supplierId == self.supplierId &&
          (p.id == root ||
              p.id == self.id ||
              (p.id.startsWith('$root-') &&
                  (() {
                    final rest = p.id.substring(root.length + 1);
                    if (RegExp(r'^[0-9]+$').hasMatch(rest)) {
                      return p.createdAt == at;
                    }
                    if (RegExp(r'^APP[0-9]+$').hasMatch(rest)) return true;
                    if (RegExp(r'^[0-9]+-APP[0-9]+$').hasMatch(rest)) {
                      return byId[p.id.replaceFirst(app, '')]?.createdAt == at;
                    }
                    return false;
                  })())))
        p,
  ];
}

final supplierPaymentsProvider =
    FutureProvider.family<List<SupplierPayment>, String>((ref, supplierId) async {
  final ctx = await requireShop(ref, 'supplierPaymentsProvider');
  final rows = await ref
      .read(moneyActionsProvider)
      .supplierPayments(ctx.tenantId, supplierId);
  return rows.map(SupplierPayment.fromJson).toList();
});

void _afterChange(WidgetRef ref, String supplierId) {
  ref.invalidate(supplierPaymentsProvider(supplierId));
  ref.invalidate(supplierOutstandingProvider);
  ref.invalidate(supplierAgingProvider);
  ref.invalidate(suppliersProvider);
}

bool canEditPurchases(WidgetRef ref) {
  final ctx = ref.read(tenantContextProvider).valueOrNull;
  if (ctx == null) return false;
  return canEdit('purchases', roles: ctx.roles, permissions: ctx.permissions);
}

/// The PAYMENTS list on the Supplier screen.
class SupplierPaymentsSection extends ConsumerStatefulWidget {
  final String supplierId;
  final String? supplierName;

  /// What you owe the supplier now, or null when not known.
  final double? owedNow;
  const SupplierPaymentsSection(
      {super.key, required this.supplierId, this.supplierName, this.owedNow});

  @override
  ConsumerState<SupplierPaymentsSection> createState() =>
      _SupplierPaymentsSectionState();
}

class _SupplierPaymentsSectionState
    extends ConsumerState<SupplierPaymentsSection> {
  String? _menuOpenFor;

  Future<void> _menu(BuildContext anchor, SupplierPayment p,
      List<SupplierPayment> all) async {
    setState(() => _menuOpenFor = p.id);
    final picked = await showBlRowMenu(context,
        anchor: anchor,
        semanticLabel: 'Payment of ${Money.inr(p.amount)}',
        actions: [
          BlMenuAction('edit', blEditIcon, 'Edit payment',
              held: p.isCreditNote ? kCreditNoteHeld : null),
          BlMenuAction('delete', blTrashIcon, 'Delete payment',
              danger: true, held: p.isCreditNote ? kCreditNoteHeld : null),
        ]);
    if (!mounted) return;
    setState(() => _menuOpenFor = null);
    if (picked == 'edit') await _edit(p, all);
    if (picked == 'delete') await _delete(p, all);
  }

  Future<void> _edit(SupplierPayment p, List<SupplierPayment> all) async {
    if (p.isCreditNote) return;
    final changed = await showBlSheet<bool>(
      context: context,
      builder: (_) => SupplierPaymentEditorSheet(
          payment: p,
          group: supplierPaymentGroup(p, all),
          supplierName: widget.supplierName,
          owedNow: widget.owedNow,
          onDelete: (ctx) => confirmDeleteSupplierPayment(ctx, p, all,
              supplierName: widget.supplierName, owedNow: widget.owedNow)),
    );
    if (changed == true && mounted) _afterChange(ref, widget.supplierId);
  }

  Future<void> _delete(SupplierPayment p, List<SupplierPayment> all) async {
    final done = await confirmDeleteSupplierPayment(context, p, all,
        supplierName: widget.supplierName, owedNow: widget.owedNow);
    if (done && mounted) _afterChange(ref, widget.supplierId);
  }

  Widget _row(SupplierPayment p, List<SupplierPayment> all, bool canEdit) {
    final menuOpen = _menuOpenFor == p.id;
    final detail = [
      _short(p.date),
      methodLabel(p.method),
      if ((p.referenceNo ?? '').trim().isNotEmpty) 'ref ${p.referenceNo!.trim()}',
      if ((p.note ?? '').trim().isNotEmpty) p.note!.trim(),
    ].join(' · ');
    final body = Container(
      padding: const EdgeInsets.fromLTRB(18, 9, 6, 9),
      decoration: BoxDecoration(
          color: menuOpen ? Bl.tile : null,
          border: const Border(bottom: BorderSide(color: Bl.sep))),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration: const BoxDecoration(
                color: Color(0xFFE3F5EA), shape: BoxShape.circle),
            child: const BlIcon(BlIcons.check, size: 16, color: _greenDeep),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(p.isCreditNote ? 'Credit note offset' : 'Payment made',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.tight(14, w: FontWeight.w600)),
                const SizedBox(height: 1),
                Text(detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.inter(12, c: _grey)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Text('− ${Money.inr(p.amount)}',
              style: Bl.tight(14.5, w: FontWeight.w600, c: _greenDeep)),
          const SizedBox(width: 4),
          const SizedBox(width: blRowSlotW),
        ],
      ),
    );
    if (!canEdit) return body;
    return Builder(
      builder: (rowCtx) => Stack(
        children: [
          GestureDetector(
            onLongPress: () => _menu(rowCtx, p, all),
            child: BlTap(onTap: () => _edit(p, all), child: body),
          ),
          Positioned(
            right: 6,
            top: 0,
            bottom: 1,
            width: blRowSlotW,
            child: BlKebabSlot(
              key: ValueKey('supplier-payment-actions-${p.id}'),
              label: 'Payment actions',
              open: menuOpen,
              onTap: (anchor) => _menu(anchor, p, all),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(supplierPaymentsProvider(widget.supplierId));
    final list = async.valueOrNull ?? const <SupplierPayment>[];
    final canEdit = canEditPurchases(ref);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 4),
          child: Row(
            children: [
              Expanded(child: Text('PAYMENTS', style: Bl.eyebrow)),
              Text('${list.length} payment${list.length == 1 ? '' : 's'}',
                  style: Bl.eyebrow),
            ],
          ),
        ),
        if (async.isLoading && !async.hasValue)
          const Padding(
            padding: EdgeInsets.only(top: 20),
            child: Center(
                child:
                    CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
          )
        else if (async.hasError && !async.hasValue)
          Padding(
            padding: const EdgeInsets.all(18),
            child: Text(
                'Could not load the payments. Check your internet and try again.',
                style: Bl.inter(13, c: Bl.redDeep)),
          )
        else if (list.isEmpty)
          const BlEmpty(icon: BlIcons.check, title: 'No payments to this supplier yet')
        else
          for (final p in list) _row(p, list, canEdit),
      ],
    );
  }
}

/// The delete confirmation. True once deleted.
Future<bool> confirmDeleteSupplierPayment(BuildContext context,
    SupplierPayment p, List<SupplierPayment> all,
    {String? supplierName, double? owedNow}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final msg = await showBlSheet<String>(
    context: context,
    builder: (_) => _DeleteSupplierPaymentSheet(
        payment: p,
        group: supplierPaymentGroup(p, all),
        supplierName: supplierName,
        owedNow: owedNow),
  );
  if (msg == null) return false;
  messenger?.showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  return true;
}

class _DeleteSupplierPaymentSheet extends ConsumerStatefulWidget {
  final SupplierPayment payment;
  final List<SupplierPayment> group;
  final String? supplierName;
  final double? owedNow;
  const _DeleteSupplierPaymentSheet(
      {required this.payment,
      required this.group,
      this.supplierName,
      this.owedNow});

  @override
  ConsumerState<_DeleteSupplierPaymentSheet> createState() =>
      _DeleteSupplierPaymentSheetState();
}

class _DeleteSupplierPaymentSheetState
    extends ConsumerState<_DeleteSupplierPaymentSheet> {
  bool _busy = false;
  String? _error;

  /// An earlier try on this sheet ended unclear: it may have landed.
  bool _unclearBefore = false;

  Future<void> _delete() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final total = await onlineOnly(api, kNeedsInternetPayment,
          () => api.deleteSupplierPayment(ctx.tenantId, widget.payment.id));
      if (mounted) {
        Navigator.of(context).pop(total > 0
            ? '${Money.inr(total)} of payments deleted.'
            : 'Payment deleted.');
      }
    } catch (e) {
      debugPrint('[supplier-pay] delete ${widget.payment.id} failed: $e');
      if (!mounted) return;
      // A second press after an unclear try: the server says the payment is
      // gone, so the first try landed. That is the outcome asked for.
      if (_unclearBefore && isAlreadyDeletedRefusal(e)) {
        ref.invalidate(supplierPaymentsProvider(widget.payment.supplierId));
        Navigator.of(context).pop('Payment deleted.');
        return;
      }
      setState(() {
        _busy = false;
        _error = writeFailureText(e, where: "the supplier's payments");
      });
      if (isUnclearFailure(e)) {
        _unclearBefore = true;
        ref.invalidate(supplierPaymentsProvider(widget.payment.supplierId));
      }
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

  @override
  Widget build(BuildContext context) {
    final p = widget.payment;
    final total = widget.group.fold<double>(0, (t, x) => t + x.amount);
    final parts = widget.group.length;
    final cash = p.method == 'CASH';
    final method = methodLabel(p.method);
    final methodWord = method == 'UPI' ? method : method.toLowerCase();
    final name = (widget.supplierName ?? '').trim();
    final first = name.isEmpty ? '' : name.split(RegExp(r'\s+')).first;
    final owed = widget.owedNow;
    final after = owed == null ? null : owed + total;
    final valueStyle = Bl.tight(14, w: FontWeight.w600);
    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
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
          Semantics(
            header: true,
            child: Text('Delete this payment?',
                textAlign: TextAlign.center,
                style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
          ),
          const SizedBox(height: 6),
          Text(
              'The ${Money.inr(p.amount)} $methodWord payment to '
              '${name.isEmpty ? 'this supplier' : name} is removed'
              '${parts > 1 ? ', with the $parts parts it was paid in together (${Money.inr(total)} in all)' : ''}. '
              'What you owe them is worked out again, and the '
              '${cash ? 'entry in your cash book' : 'entry in your accounts'} '
              'is removed too.',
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
                    'Payment',
                    Text('${Money.inr(total)} · $method · ${_short(p.date)}',
                        textAlign: TextAlign.right, style: valueStyle),
                    last: after == null && !cash),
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
                              text: ' now ${_owes(owed!)}',
                              style: Bl.inter(12, w: FontWeight.w500, c: _grey)),
                        ]),
                        textAlign: TextAlign.right,
                      ),
                      last: !cash),
                if (cash)
                  _detail('Cash book',
                      Text('${Money.inr(total)} paid-out entry removed',
                          textAlign: TextAlign.right, style: valueStyle),
                      last: true),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Text('To bring it back, record the payment again.',
              textAlign: TextAlign.center,
              style: Bl.inter(12, w: FontWeight.w500, c: Bl.body, h: 1.45)),
          if (_error != null)
            Container(
              margin: const EdgeInsets.only(top: 12),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                  color: Bl.redSoft, borderRadius: BorderRadius.circular(12)),
              child: Text(_error!,
                  style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
            ),
          const SizedBox(height: 16),
          BlSlide('Slide to delete payment',
              danger: true, onConfirmed: _delete),
          const SizedBox(height: 8),
          BlButton('Keep it',
              kind: BlButtonKind.soft,
              onTap: _busy ? null : () => Navigator.of(context).pop()),
        ],
      ),
    );
  }
}

/// "Edit Payment" (board 02): the amount large, "Was" and "You owe after",
/// Paid by, Date, Reference, Note; "Slide to save" and a red "Delete
/// payment" under it.
///
/// edit_supplier_payment reverses the payment (with every part it was paid
/// in together, as delete_supplier_payment does) and records the new amount
/// in its place, so the amount it starts from, and "Was", is the whole
/// payment, not one part of it. It takes the reference (p_reference_no), so
/// the Reference field is sent as it stands.
class SupplierPaymentEditorSheet extends ConsumerStatefulWidget {
  final SupplierPayment payment;

  /// The rows saved with [payment] (supplierPaymentGroup). Empty: just it.
  final List<SupplierPayment> group;
  final String? supplierName;

  /// What you owe the supplier now, or null when not known.
  final double? owedNow;

  /// Opens the shared delete confirmation; true once deleted.
  final Future<bool> Function(BuildContext context) onDelete;
  const SupplierPaymentEditorSheet(
      {super.key,
      required this.payment,
      required this.onDelete,
      this.group = const [],
      this.supplierName,
      this.owedNow});

  @override
  ConsumerState<SupplierPaymentEditorSheet> createState() =>
      _SupplierPaymentEditorSheetState();
}

/// "22 Nov, 4:10 pm": the payment's day, with the time it was saved when
/// that was the same day.
String supplierPaymentWhen(SupplierPayment p) {
  final day = _short(p.date);
  final at = p.createdAt?.toLocal();
  final d = DateTime.tryParse(p.date);
  if (at == null || d == null) return day;
  if (at.year != d.year || at.month != d.month || at.day != d.day) return day;
  final h = at.hour % 12 == 0 ? 12 : at.hour % 12;
  final m = at.minute.toString().padLeft(2, '0');
  return '$day, $h:$m ${at.hour < 12 ? 'am' : 'pm'}';
}

class _SupplierPaymentEditorSheetState
    extends ConsumerState<SupplierPaymentEditorSheet> {
  static const _methods = ['CASH', 'UPI', 'BANK', 'CARD', 'CHEQUE'];

  /// The whole payment: every part saved with it.
  late final double _was = widget.group.isEmpty
      ? widget.payment.amount
      : widget.group.fold<double>(0, (t, x) => t + x.amount);
  late final TextEditingController _amount =
      TextEditingController(text: _trim(_was));
  late final TextEditingController _notes =
      TextEditingController(text: widget.payment.note ?? '');
  late final TextEditingController _ref =
      TextEditingController(text: widget.payment.referenceNo ?? '');
  late String _method = widget.payment.method;
  late DateTime _date = DateTime.tryParse(widget.payment.date) ?? DateTime.now();
  bool _busy = false;
  String? _error;

  static String _trim(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  double? get _typed {
    final v = double.tryParse(_amount.text.trim());
    return v == null || v <= 0 ? null : v;
  }

  @override
  void dispose() {
    _amount.dispose();
    _notes.dispose();
    _ref.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final amount = _typed;
    if (amount == null) {
      setState(() => _error = 'Enter an amount greater than zero.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final reference = _ref.text.trim();
      await onlineOnly(
          api,
          kNeedsInternetPayment,
          () => api.editSupplierPayment(ctx.tenantId, widget.payment.id,
              amount: amount,
              method: _method,
              date: _iso(_date),
              note: _notes.text.trim(),
              referenceNo: reference.isEmpty ? null : reference));
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop(true);
      messenger?.showSnackBar(const SnackBar(
          content: Text('Payment updated.'),
          behavior: SnackBarBehavior.floating));
    } catch (e) {
      debugPrint('[supplier-pay] edit ${widget.payment.id} failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = writeFailureText(e, where: "the supplier's payments");
      });
      if (isUnclearFailure(e)) {
        ref.invalidate(supplierPaymentsProvider(widget.payment.supplierId));
      }
    }
  }

  Future<void> _delete() async {
    final deleted = await widget.onDelete(context);
    if (deleted && mounted) Navigator.of(context).pop(true);
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 1)),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
              primary: Bl.ink, onPrimary: Bl.white, onSurface: Bl.ink),
        ),
        child: child!,
      ),
    );
    if (picked != null && mounted) setState(() => _date = picked);
  }

  @override
  Widget build(BuildContext context) {
    final options = {..._methods, _method};
    final name = (widget.supplierName ?? '').trim();
    final typed = _typed;
    final owed = widget.owedNow;
    // What you owe once the payment is the new amount: the old one is taken
    // back and the new one put in. Shown before asking; the server works it
    // out again itself.
    final after = owed == null || typed == null ? null : owed + _was - typed;
    final label = typed == null ? 'Slide to save' : 'Slide to save ${Money.inr(typed)}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlSheetTitle('Edit Payment', size: 16),
        Container(
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
              color: const Color(0xFFF7F7F6),
              borderRadius: BorderRadius.circular(12)),
          child: Text(
              'Paid to ${name.isEmpty ? 'this supplier' : name} on '
              '${supplierPaymentWhen(widget.payment)}. Was ${Money.inr(_was)}.',
              style: Bl.inter(11.5,
                  w: FontWeight.w500, c: const Color(0xFF5E646C))),
        ),
        IgnorePointer(
          ignoring: _busy,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text('₹',
                      style: Bl.tight(26,
                          w: FontWeight.w800, c: const Color(0xFF8A9099))),
                  const SizedBox(width: 4),
                  IntrinsicWidth(
                    child: TextField(
                      key: const ValueKey('edit-supplier-payment-amount'),
                      controller: _amount,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(
                            RegExp(r'^\d*\.?\d{0,2}')),
                      ],
                      onChanged: (_) => setState(() => _error = null),
                      cursorColor: Bl.brand,
                      style: Bl.tight(44, w: FontWeight.w800, ls: -0.04, h: 1),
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
              if (after != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text.rich(
                    TextSpan(children: [
                      const TextSpan(text: 'You owe after: '),
                      TextSpan(
                          text: _owes(after),
                          style: Bl.inter(12,
                              w: FontWeight.w600,
                              c: after > 0.5 ? Bl.redDeep : Bl.ink)),
                      TextSpan(text: ' · now ${_owes(owed!)}'),
                    ]),
                    textAlign: TextAlign.center,
                    style: Bl.inter(12, w: FontWeight.w500, c: _grey),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.only(top: 14, bottom: 6),
                child: Text('Paid by',
                    style: Bl.tight(12.5, w: FontWeight.w600, ls: 0)),
              ),
              BlChoicePills(
                options: [for (final m in options) methodLabel(m)],
                selected: methodLabel(_method),
                onChanged: (label) => setState(() => _method =
                    options.firstWhere((m) => methodLabel(m) == label)),
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: BlField(
                      label: 'Date',
                      value: _short(_iso(_date), year: true),
                      onTap: _pickDate,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: BlField(
                        label: 'Reference', hint: 'Optional', controller: _ref),
                  ),
                ],
              ),
              BlField(label: 'Note', hint: 'Optional', controller: _notes),
            ],
          ),
        ),
        if (_error != null)
          Container(
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
                color: Bl.redSoft, borderRadius: BorderRadius.circular(12)),
            child: Text(_error!,
                style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        const SizedBox(height: 16),
        BlSlide(label, enabled: typed != null, onConfirmed: _save),
        Center(
          child: BlTap(
            label: 'Delete payment',
            onTap: _busy ? null : _delete,
            child: Container(
              height: 44,
              margin: const EdgeInsets.only(top: 12),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              alignment: Alignment.center,
              child: Text('Delete payment',
                  style: Bl.tight(14, w: FontWeight.w600, ls: 0, c: Bl.redDeep)),
            ),
          ),
        ),
      ],
    );
  }
}
