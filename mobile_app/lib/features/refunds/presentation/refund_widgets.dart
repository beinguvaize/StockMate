// Pieces shared by the return form, the pay-back sheet and the statement:
// the Cash / UPI / Bank switch, the done screen (Phone 5), the refund line's
// sheet (Phone 9) and the delete confirmation (Phone 9).
//
// Colours: amber for the action, slate for money going out, green only for
// money coming in, red only for a wrong amount and for Delete refund.
//
// Print slip / Share slip go through the web app's /embed/refund/:refundId
// page (web PR 356), the same way receipts use /embed/receipt. There is no
// phone-made fallback slip: if the page is missing or unreachable the phone
// says so plainly, and the refund itself is unaffected.

import 'package:mobile_app/core/utils/shop_time.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/print/web_print_service.dart';
import 'package:printing/printing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_refresh.dart';
import 'package:mobile_app/features/refunds/data/client_refund.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';

/// Money out: calm slate, not red (the boards' --out).
const kOut = Color(0xFF3B4552);
const kOutSoft = Color(0xFFEDEFF2);
const kGreenText = Color(0xFF17663A);

const kOutIcon = '<path d="M7 17L17 7M9 7h8v8"/>';
const kReturnIcon = '<path d="M9 14L4 9l5-5"/><path d="M4 9h10a6 6 0 010 12h-3"/>';
const kInfoIcon = '<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 7.6v.4"/>';
const kRefundTrashIcon =
    '<path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3"/>';
const _tickIcon = '<path d="M5 12.5l4.5 4.5L19 7.5"/>';
const kPrintIcon =
    '<path d="M7 9V4h10v5"/><rect x="4" y="9" width="16" height="8" rx="2"/><path d="M7 14h10v6H7z"/>';
const kShareIcon = '<path d="M12 15V4M8 8l4-4 4 4M5 13v6h14v-6"/>';

/// The slip as PDF bytes, from the web app's refund slip page.
typedef RefundSlipRenderer = Future<Uint8List?> Function(String refundId);

/// Hands the PDF to the printer ([share] false) or the share sheet.
typedef RefundSlipOutput = Future<void> Function(
    Uint8List bytes, String refundId, bool share);

final refundSlipRendererProvider =
    Provider<RefundSlipRenderer>((ref) => WebPrintService.renderRefundPdf);

final refundSlipOutputProvider = Provider<RefundSlipOutput>((ref) =>
    (bytes, id, share) => share
        ? Printing.sharePdf(bytes: bytes, filename: 'refund-$id.pdf')
        // Like the receipt: no fixed page format, the PDF is sized to the slip.
        : Printing.layoutPdf(onLayout: (_) async => bytes));

/// Said when the slip cannot be made. The refund is saved either way.
const kSlipFailed =
    'Could not make the slip. The refund is saved. Check your internet, or the '
    'web app may not have the refund slip yet.';

/// Print or share one refund's slip. Never fails silently: a missing page,
/// no session or no internet ends in [kSlipFailed].
Future<void> printRefundSlip(BuildContext context, WidgetRef ref,
    String refundId, {required bool share}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    final bytes = await ref.read(refundSlipRendererProvider)(refundId);
    if (bytes == null || bytes.isEmpty) throw Exception('empty slip');
    await ref.read(refundSlipOutputProvider)(bytes, refundId, share);
  } catch (e) {
    debugPrint('[refund-slip] $refundId failed: $e');
    messenger?.showSnackBar(const SnackBar(
        key: ValueKey('refund-slip-failed'),
        content: Text(kSlipFailed),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 6)));
  }
}

/// The Print slip / Share pair under the done screen.
class RefundSlipButtons extends ConsumerStatefulWidget {
  final String refundId;
  const RefundSlipButtons({super.key, required this.refundId});

  @override
  ConsumerState<RefundSlipButtons> createState() => _RefundSlipButtonsState();
}

class _RefundSlipButtonsState extends ConsumerState<RefundSlipButtons> {
  bool _busy = false;

  Future<void> _go(bool share) async {
    setState(() => _busy = true);
    await printRefundSlip(context, ref, widget.refundId, share: share);
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Expanded(
            child: BlButton('Print slip',
                key: const ValueKey('refund-print-slip'),
                kind: BlButtonKind.soft,
                leading: const BlIcon(kPrintIcon, size: 17),
                onTap: _busy ? null : () => _go(false)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: BlButton('Share',
                key: const ValueKey('refund-share-slip'),
                kind: BlButtonKind.soft,
                leading: const BlIcon(kShareIcon, size: 17),
                onTap: _busy ? null : () => _go(true)),
          ),
        ],
      );
}

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String isoDay(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// "13 Dec", "13 Dec 2026".
String shortDay(String iso, {bool year = false}) {
  final d = DateTime.tryParse(iso);
  if (d == null) return iso;
  return '${d.day} ${_mon[d.month - 1]}${year ? ' ${d.year}' : ''}';
}

/// "13 Dec, 4:10 pm" when [at] is on [iso]'s day, else "13 Dec".
String dayAndTime(String iso, DateTime? at) {
  final day = shortDay(iso);
  final t = at?.toLocal();
  if (t == null || isoDay(t) != iso) return day;
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  return '$day, $h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'am' : 'pm'}';
}

/// Owner or platform admin: the only logins the server lets delete a refund
/// (delete_client_refund, is_tenant_admin()).
bool isRefundOwner(TenantContext? ctx) =>
    ctx != null &&
    (ctx.roles.contains('OWNER') || ctx.roles.contains('GLOBAL_ADMIN'));

/// The pill switch on the boards: Cash, UPI, Bank.
class RefundMethodSwitch extends StatelessWidget {
  final RefundMethod value;
  final ValueChanged<RefundMethod>? onChanged;
  const RefundMethodSwitch({super.key, required this.value, this.onChanged});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
            color: Bl.well, borderRadius: BorderRadius.circular(999)),
        child: Row(
          children: [
            for (final m in RefundMethod.values)
              Expanded(
                child: Semantics(
                  button: true,
                  selected: m == value,
                  label: m.label,
                  excludeSemantics: true,
                  child: GestureDetector(
                    key: ValueKey('refund-method-${m.wire}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: onChanged == null ? null : () => onChanged!(m),
                    child: Container(
                      height: 36,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: m == value ? Bl.white : null,
                        borderRadius: BorderRadius.circular(999),
                        boxShadow: m == value
                            ? const [
                                BoxShadow(
                                    color: Color(0x24111418),
                                    blurRadius: 2,
                                    offset: Offset(0, 1)),
                              ]
                            : null,
                      ),
                      child: Text(m.label,
                          style: Bl.tight(13.5,
                              w: FontWeight.w600,
                              ls: 0,
                              c: m == value ? Bl.ink : Bl.body)),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
}

/// A small rounded chip: amber ("All ₹660", "Use ₹860") or neutral
/// ("All of it").
class RefundChip extends StatelessWidget {
  final String label;
  final bool neutral;
  final VoidCallback? onTap;
  const RefundChip(this.label, {super.key, this.neutral = false, this.onTap});

  @override
  Widget build(BuildContext context) => Semantics(
        button: onTap != null,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
                color: neutral ? Bl.well : Bl.amberSoft,
                borderRadius: BorderRadius.circular(999)),
            child: Text(label,
                style: Bl.tight(12.5,
                    w: FontWeight.w600,
                    ls: 0,
                    c: neutral ? Bl.ink2 : Bl.amberDeep)),
          ),
        ),
      );
}

/// A one-line reason with the info mark (Phone 3, Phone 7, offline).
class RefundReasonLine extends StatelessWidget {
  final String text;
  final Color color;
  const RefundReasonLine(this.text, {super.key, this.color = Bl.body});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: BlIcon(kInfoIcon,
                  size: 15, color: color == Bl.body ? Bl.mute : color),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text,
                  style: Bl.inter(12.5,
                      w: color == Bl.body ? FontWeight.w400 : FontWeight.w500,
                      c: color,
                      h: 1.45)),
            ),
          ],
        ),
      );
}

/// The red box a refused or failed write shows, and the re-read under an
/// unclear one ("May have gone through ...").
class RefundErrorBox extends StatelessWidget {
  final String text;
  final VoidCallback? onCheckAgain;
  final bool checking;
  const RefundErrorBox(this.text,
      {super.key, this.onCheckAgain, this.checking = false});

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        container: true,
        child: Container(
          key: const ValueKey('refund-error'),
          margin: const EdgeInsets.only(top: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
              color: onCheckAgain == null ? Bl.redSoft : Bl.amberSoft,
              borderRadius: BorderRadius.circular(12)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(text,
                  style: Bl.inter(12.5,
                      w: FontWeight.w500,
                      c: onCheckAgain == null ? Bl.redDeep : Bl.amberDeep,
                      h: 1.4)),
              if (onCheckAgain != null) ...[
                const SizedBox(height: 8),
                BlButton(checking ? 'Checking' : 'Check again',
                    key: const ValueKey('refund-check-again'),
                    kind: BlButtonKind.soft,
                    height: 40,
                    fontSize: 13.5,
                    loading: checking,
                    onTap: checking ? null : onCheckAgain),
              ],
            ],
          ),
        ),
      );
}

typedef DoneRow = ({String label, String? small, String value, bool out});

/// Phone 5: after the slide. The tick is slate: the job is done, but money
/// went out.
class RefundDoneScreen extends StatelessWidget {
  final String title;
  final String subtitle;
  final List<DoneRow> rows;
  final String? cashLine;

  /// The refund this screen is about, for Print slip / Share.
  final String? refundId;
  const RefundDoneScreen({
    super.key,
    required this.title,
    required this.subtitle,
    required this.rows,
    this.cashLine,
    this.refundId,
  });

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Bl.white,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 30, 20, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 20),
                Center(
                  child: Container(
                    width: 64,
                    height: 64,
                    alignment: Alignment.center,
                    decoration: const BoxDecoration(
                        color: kOutSoft, shape: BoxShape.circle),
                    child: const BlIcon(_tickIcon,
                        size: 30, color: kOut, stroke: 2.4),
                  ),
                ),
                const SizedBox(height: 16),
                Semantics(
                  header: true,
                  child: Text(title,
                      key: const ValueKey('refund-done-title'),
                      textAlign: TextAlign.center,
                      style: Bl.tight(24, w: FontWeight.w800, ls: -0.03, h: 1.2)),
                ),
                const SizedBox(height: 6),
                Text(subtitle,
                    textAlign: TextAlign.center,
                    style: Bl.inter(14, c: Bl.body, h: 1.45)),
                Container(
                  margin: const EdgeInsets.only(top: 22),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                  decoration: BoxDecoration(
                      color: Bl.tile, borderRadius: BorderRadius.circular(16)),
                  child: Column(
                    children: [
                      for (var i = 0; i < rows.length; i++)
                        Container(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          decoration: i == rows.length - 1
                              ? null
                              : const BoxDecoration(
                                  border: Border(
                                      bottom:
                                          BorderSide(color: Color(0xFFECEBE9)))),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(rows[i].label,
                                        style: Bl.inter(13.5,
                                            w: FontWeight.w500, c: Bl.ink2)),
                                    if (rows[i].small != null)
                                      Text(rows[i].small!,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: Bl.inter(11.5, c: Bl.mute)),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 10),
                              Text(rows[i].value,
                                  style: Bl.tight(14.5,
                                      w: FontWeight.w700,
                                      c: rows[i].out ? kOut : Bl.ink)),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                if (cashLine != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
                    child: Row(
                      children: [
                        const BlIcon(BlIcons.cash, size: 15, color: kOut),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(cashLine!,
                              style: Bl.inter(12.5,
                                  w: FontWeight.w500, c: Bl.body)),
                        ),
                      ],
                    ),
                  ),
                const Spacer(),
                if (refundId != null) ...[
                  RefundSlipButtons(refundId: refundId!),
                  const SizedBox(height: 10),
                ],
                BlButton('Done',
                    key: const ValueKey('refund-done'),
                    onTap: () => Navigator.of(context).pop()),
              ],
            ),
          ),
        ),
      );
}

/// "₹860 goes out of the cash book today." (or of the bank / UPI account).
String cashBookLine(double amount, RefundMethod method, String date) {
  final when = date == isoDay(shopNow()) ? 'today' : 'on ${shortDay(date)}';
  final book = method == RefundMethod.cash
      ? 'the cash book'
      : method == RefundMethod.upi
          ? 'your UPI account'
          : 'your bank account';
  return '${rupees(amount)} goes out of $book $when.';
}

// ── Phone 9: the refund line's sheet ─────────────────────────────────────

/// Opens the refund line's sheet. Returns true when the refund was deleted.
Future<bool> showRefundSheet(
  BuildContext context, {
  required ClientRefund refund,
  required String clientName,
  required double? owedNow,
  String? returnName,
}) async =>
    await showBlSheet<bool>(
      context: context,
      builder: (_) => _RefundSheet(
          refund: refund,
          clientName: clientName,
          owedNow: owedNow,
          returnName: returnName),
    ) ==
    true;

String refundTitle(ClientRefund r) =>
    'Refund paid ${rupees(r.amount)} · ${refundMethodFromWire(r.method).label}';

Widget _actionRow(Key key, String icon, String label, VoidCallback onTap) =>
    Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: BlTap(
        key: key,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 14),
          decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: Bl.sep))),
          child: Row(
            children: [
              BlIcon(icon, size: 18, color: Bl.ink),
              const SizedBox(width: 12),
              Text(label, style: Bl.tight(15, w: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );

class _RefundSheet extends ConsumerWidget {
  final ClientRefund refund;
  final String clientName;
  final double? owedNow;
  final String? returnName;
  const _RefundSheet(
      {required this.refund,
      required this.clientName,
      required this.owedNow,
      this.returnName});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final owner = isRefundOwner(ref.watch(tenantContextProvider).valueOrNull);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(refundTitle(refund),
              style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
        ),
        const SizedBox(height: 5),
        Text('$clientName · ${dayAndTime(refund.date, refund.createdAt)}',
            style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
        const SizedBox(height: 8),
        _actionRow(const ValueKey('refund-print-action'), kPrintIcon,
            'Print slip',
            () => printRefundSlip(context, ref, refund.id, share: false)),
        _actionRow(const ValueKey('refund-share-action'), kShareIcon,
            'Share slip',
            () => printRefundSlip(context, ref, refund.id, share: true)),
        if (owner)
          Semantics(
            button: true,
            label: 'Delete refund',
            excludeSemantics: true,
            child: BlTap(
              key: const ValueKey('refund-delete-action'),
              onTap: () async {
                final nav = Navigator.of(context);
                final gone = await showBlSheet<bool>(
                  context: context,
                  builder: (_) => DeleteRefundSheet(
                      refund: refund,
                      clientName: clientName,
                      owedNow: owedNow,
                      returnName: returnName),
                );
                if (gone == true) nav.pop(true);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 14),
                decoration: const BoxDecoration(
                    border: Border(bottom: BorderSide(color: Bl.sep))),
                child: Row(
                  children: [
                    const BlIcon(kRefundTrashIcon, size: 18, color: Bl.redDeep),
                    const SizedBox(width: 12),
                    Text('Delete refund',
                        style: Bl.tight(15, w: FontWeight.w600, c: Bl.redDeep)),
                  ],
                ),
              ),
            ),
          ),
        Container(
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
              color: Bl.tile, borderRadius: BorderRadius.circular(12)),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: BlIcon(kInfoIcon, size: 15, color: Bl.mute),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(owner ? kRefundLocked : kRefundOwnerOnly,
                    style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Phone 9: confirm with a slide. Says what moves: the cash-book entry goes,
/// the client is back in credit, the return stays.
class DeleteRefundSheet extends ConsumerStatefulWidget {
  final ClientRefund refund;
  final String clientName;
  final double? owedNow;
  final String? returnName;
  const DeleteRefundSheet(
      {super.key,
      required this.refund,
      required this.clientName,
      required this.owedNow,
      this.returnName});

  @override
  ConsumerState<DeleteRefundSheet> createState() => _DeleteRefundSheetState();
}

class _DeleteRefundSheetState extends ConsumerState<DeleteRefundSheet> {
  bool _busy = false;
  bool _sent = false;
  String? _error;
  bool _unclear = false;

  ClientRefund get r => widget.refund;

  Future<void> _delete() async {
    setState(() {
      _busy = true;
      _error = null;
      _unclear = false;
    });
    final api = ref.read(refundsApiProvider);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final online = await _online(api);
      if (!online) throw 'Deleting a refund needs the internet.';
      final res = await api.deleteRefund(ctx.tenantId, r.id);
      if (!mounted) return;
      final already = res['already'] == true;
      Navigator.of(context).pop(true);
      messenger?.showSnackBar(SnackBar(
          content: Text(already && _sent
              ? 'Refund deleted. The earlier try had already reached the server.'
              : already
                  ? 'This refund was already deleted.'
                  : 'Refund deleted. ${rupees(r.amount)} is back on ${widget.clientName}\'s account.'),
          behavior: SnackBarBehavior.floating));
      unawaited(refreshMoneyCopies(ref, clientId: r.clientId));
      _invalidate();
    } catch (e) {
      debugPrint('[refund-delete] ${r.id} failed: $e');
      if (!mounted) return;
      final kind = refundFailureKind(e);
      setState(() {
        _busy = false;
        _unclear = kind == RefundFailure.unclear;
        _error = refundFailureText(e, where: 'the statement');
      });
      if (kind != RefundFailure.notSent) _sent = true;
      if (_unclear) _invalidate();
    }
  }

  Future<bool> _online(RefundsApi api) async {
    try {
      await onlineOnlyRefund(api);
      return true;
    } on String {
      return false;
    }
  }

  void _invalidate() {
    if (r.clientId != null) ref.invalidate(clientMoneyBackProvider(r.clientId!));
  }

  /// Re-read: is the refund still there? Gone means the delete landed.
  Future<void> _checkAgain() async {
    setState(() => _busy = true);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      final still = ctx == null
          ? null
          : await ref.read(refundsApiProvider).refundRow(ctx.tenantId, r.id);
      if (!mounted) return;
      if (still == null) {
        Navigator.of(context).pop(true);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
            content: Text('Refund deleted. The earlier try reached the server.'),
            behavior: SnackBarBehavior.floating));
        _invalidate();
        return;
      }
      setState(() {
        _busy = false;
        _unclear = false;
        _error = 'Not deleted yet: the refund is still there. Slide again to delete it.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = refundFailureText(e, where: 'the statement');
      });
    }
  }

  Widget _row(String label, String small, Widget value, {bool last = false}) =>
      Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: last
            ? null
            : const BoxDecoration(
                border: Border(bottom: BorderSide(color: Color(0xFFECEBE9)))),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      style: Bl.inter(13.5, w: FontWeight.w500, c: Bl.ink2)),
                  Text(small, style: Bl.inter(11.5, c: Bl.mute)),
                ],
              ),
            ),
            const SizedBox(width: 10),
            value,
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final method = refundMethodFromWire(r.method);
    final amount = rupees(r.amount);
    final owed = widget.owedNow;
    final after = owed == null ? null : owed - r.amount;
    final walkIn = r.clientId == null;
    final book = method == RefundMethod.cash
        ? 'Cash book'
        : method == RefundMethod.upi
            ? 'UPI account'
            : 'Bank account';
    final out = method == RefundMethod.cash ? 'cash out' : '${method.label} out';
    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration:
                  const BoxDecoration(color: Bl.redSoft, shape: BoxShape.circle),
              child: const BlIcon(kRefundTrashIcon, size: 22, color: Bl.redDeep),
            ),
          ),
          const SizedBox(height: 12),
          Semantics(
            header: true,
            child: Text('Delete this refund?',
                style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
          ),
          const SizedBox(height: 5),
          Text(
              'Use this when the money was not really handed over, or the amount was wrong.',
              style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
          Container(
            margin: const EdgeInsets.only(top: 14),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            decoration: BoxDecoration(
                color: Bl.tile, borderRadius: BorderRadius.circular(16)),
            child: Column(
              children: [
                _row('$book, ${shortDay(r.date)}',
                    'The $amount $out entry is taken off',
                    Text('+$amount', style: Bl.tight(14.5, w: FontWeight.w700)),
                    last: walkIn && r.returnId == null),
                if (!walkIn)
                  _row(
                      widget.clientName,
                      'Their credit comes back',
                      Text(
                          after == null
                              ? '+$amount credit'
                              : leftOnAccountText(after),
                          style: Bl.tight(14.5,
                              w: FontWeight.w700,
                              c: after == null || after < -0.5
                                  ? kGreenText
                                  : Bl.ink)),
                      last: r.returnId == null),
                if (r.returnId != null)
                  _row('The return', 'Stays. Stock is not touched.',
                      Text('No change',
                          style: Bl.tight(14.5, w: FontWeight.w700)),
                      last: true),
              ],
            ),
          ),
          if (_error != null)
            RefundErrorBox(_error!,
                checking: _busy && _unclear,
                onCheckAgain: _unclear ? _checkAgain : null),
          const SizedBox(height: 16),
          BlSlide('Slide to delete refund',
              key: const ValueKey('refund-delete-slide'),
              danger: true,
              enabled: !_busy,
              onConfirmed: _delete),
          const SizedBox(height: 8),
          Text(
              walkIn
                  ? 'The return stays as it is.'
                  : 'To pay back a different amount, enter it again from their account.',
              textAlign: TextAlign.center,
              style: Bl.inter(12, c: Bl.body, h: 1.45)),
        ],
      ),
    );
  }
}

/// money_actions' onlineOnly, for the refunds API: throws a plain sentence offline.
Future<void> onlineOnlyRefund(RefundsApi api) async {
  bool online;
  try {
    online = await api.isOnline();
  } catch (e) {
    debugPrint('[refund] connectivity check failed: $e');
    online = true; // let the call itself say
  }
  if (!online) throw 'offline';
}
