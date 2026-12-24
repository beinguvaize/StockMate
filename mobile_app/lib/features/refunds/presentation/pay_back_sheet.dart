// Phone 4: "Pay back credit". Same fields as Collect payment, turned around:
// amount (up to the credit the server says is held), Cash / UPI / Bank, date,
// note. One refund id per opened sheet, so a double slide or a retry after a
// dropped answer can never pay twice (refund_client_credit's replay guard).
//
// Online only. The sheet reads the most that can go back (client_refund_limit)
// and whether this login may pay money back (can_refund) when it opens;
// offline it says so and sends nothing. Never queued.

import 'package:mobile_app/core/utils/shop_time.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show refusalCode, serverReason;
import 'package:mobile_app/core/sync/money_refresh.dart';
import 'package:mobile_app/core/utils/ids.dart' show newId;
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/refunds/presentation/refund_widgets.dart';

/// Opens the pay-back sheet; on success shows the done screen and answers
/// true.
Future<bool> showPayBackSheet(BuildContext context, Client client) async {
  final nav = Navigator.of(context);
  final done = await showBlSheet<DoneArgs>(
    context: context,
    builder: (_) => PayBackSheet(client: client),
  );
  if (done == null) return false;
  await nav.push(MaterialPageRoute(
      builder: (_) => RefundDoneScreen(
            title: done.title,
            subtitle: done.subtitle,
            rows: done.rows,
            cashLine: done.cashLine,
            refundId: done.refundId,
          )));
  return true;
}

typedef DoneArgs = ({
  String title,
  String subtitle,
  List<DoneRow> rows,
  String? cashLine,
  String? refundId,
});

class PayBackSheet extends ConsumerStatefulWidget {
  final Client client;
  const PayBackSheet({super.key, required this.client});

  @override
  ConsumerState<PayBackSheet> createState() => _PayBackSheetState();
}

class _PayBackSheetState extends ConsumerState<PayBackSheet> {
  /// Made once when the sheet opens; every send of this sheet uses it.
  final String _refundId = newId('RFD');
  final _amount = TextEditingController();
  final _note = TextEditingController();
  RefundMethod _method = RefundMethod.cash;
  DateTime _date = shopNow();

  double? _limit;
  String? _blocked; // a plain reason the slide is off before anything is typed
  bool _loading = true;
  bool _busy = false;
  bool _sent = false;
  // An unclear answer keeps the slide off until "Check again" has read the
  // refund by its id (see the return form for why).
  bool _unclear = false;
  String? _error;
  String? _amountRefusal;

  String get _name => widget.client.name ?? 'This client';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _blocked = null;
    });
    final api = ref.read(refundsApiProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      try {
        await onlineOnlyRefund(api);
      } on String {
        if (mounted) {
          setState(() {
            _loading = false;
            _blocked = kPayBackNeedsInternet;
          });
        }
        return;
      }
      final r = await Future.wait<dynamic>([
        api.refundLimit(ctx.tenantId, widget.client.id),
        api.canRefund(),
      ]);
      if (!mounted) return;
      final limit = r[0] as double;
      setState(() {
        _loading = false;
        _limit = limit;
        if (r[1] != true) {
          _blocked = kRefundNotAllowed;
        } else if (limit <= 0.004) {
          _blocked = '$_name holds no credit to pay back.';
        }
        if (_amount.text.isEmpty && limit > 0) _amount.text = amountText(limit);
      });
    } catch (e) {
      debugPrint('[pay-back] could not read the limit: $e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _blocked = refundFailureKind(e) == RefundFailure.notOnServer
            ? kRefundNotOnServer
            : 'Could not check how much can go back. ${refundFailureText(e, where: 'the statement')}';
      });
    }
  }

  double? get _typed => parseRefundAmount(_amount.text);
  AmountCheck get _check => checkRefundAmount(_typed, _limit ?? 0);

  Future<void> _pickDate() async {
    final now = shopNow();
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(now.year - 2),
      lastDate: pickerCap(_date),
      currentDate: now,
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

  Future<void> _pay() async {
    final amount = _typed;
    if (_check != AmountCheck.ok || amount == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _unclear = false;
    });
    final api = ref.read(refundsApiProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      try {
        await onlineOnlyRefund(api);
      } on String {
        throw kPayBackNeedsInternet;
      }
      final resend = _sent;
      _sent = true;
      final res = await api.refundCredit(
        id: _refundId,
        tenantId: ctx.tenantId,
        clientId: widget.client.id,
        amount: amount,
        method: _method.wire,
        date: isoDay(_date),
        notes: _note.text.trim().isEmpty ? null : _note.text.trim(),
      );
      if (res['duplicate'] == true && !resend) {
        // The id belongs to another refund: nothing was paid by this send.
        throw 'Not paid. The server already had a refund with this number, so '
            'it did not record this one. Close the sheet and try again.';
      }
      await _finish(res);
    } catch (e) {
      debugPrint('[pay-back] $_refundId failed: $e');
      if (!mounted) return;
      final kind = refundFailureKind(e);
      final inline = kRefundInlineHints.contains(refusalCode(e));
      setState(() {
        _busy = false;
        _unclear = kind == RefundFailure.unclear;
        _amountRefusal = inline ? serverReason(e) : null;
        _error = inline
            ? null
            : e is String
                ? e
                : refundFailureText(e, where: 'the statement');
      });
      // A refusal about the amount: the balance moved since the sheet
      // opened. Read the most again so the screen shows today's figure.
      if (kRefundAmountHints.contains(refusalCode(e))) unawaited(_refreshLimit());
    }
  }

  Future<void> _refreshLimit() async {
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) return;
      final l = await ref.read(refundsApiProvider).refundLimit(ctx.tenantId, widget.client.id);
      if (mounted) setState(() => _limit = l);
    } catch (e) {
      debugPrint('[pay-back] limit re-read failed: $e');
    }
  }

  Future<void> _finish(Map<String, dynamic> res) async {
    final amount = (res['amount'] as num?)?.toDouble() ?? _typed ?? 0;
    final method = refundMethodFromWire(res['method']?.toString() ?? _method.wire);
    final left = (res['credit_left'] as num?)?.toDouble();
    unawaited(refreshMoneyCopies(ref, clientId: widget.client.id));
    ref.invalidate(clientMoneyBackProvider(widget.client.id));
    if (!mounted) return;
    final date = isoDay(_date);
    Navigator.of(context).pop<DoneArgs>((
      title: '${rupees(amount)} paid back to $_name',
      subtitle: '${method.label} · ${dayAndTime(date, shopNow())}',
      rows: [
        (label: 'Paid back ${method.phrase}', small: null, value: rupees(amount), out: true),
        if (left != null)
          (label: 'Left on their account', small: null, value: leftOnAccountText(-left), out: false),
      ],
      cashLine: cashBookLine(amount, method, date),
      refundId: _refundId,
    ));
  }

  /// Re-read: did the refund land? Found: done. Not found: slide again with
  /// the same id, which is safe.
  Future<void> _checkAgain() async {
    setState(() => _busy = true);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      final row = ctx == null
          ? null
          : await ref.read(refundsApiProvider).refundRow(ctx.tenantId, _refundId);
      if (!mounted) return;
      if (row != null) {
        await _finish({'amount': row.amount, 'method': row.method});
        return;
      }
      setState(() {
        _busy = false;
        _unclear = false;
        _error = 'Not paid back yet: the server has no record of it. Slide again to pay.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = refundFailureText(e, where: 'the statement');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final limit = _limit ?? 0;
    final typed = _typed;
    final check = _check;
    final over = check == AmountCheck.over;
    final ready = !_loading && _blocked == null;
    // Their balance after: today's advance (-limit) plus what goes back.
    final after = check == AmountCheck.ok ? -(limit - typed!) : -limit;
    final slideLabel = !ready
        ? 'Slide to pay back'
        : switch (check) {
            AmountCheck.over => 'Lower the amount to go on',
            AmountCheck.empty || AmountCheck.zero => 'Enter the amount to go on',
            AmountCheck.ok => 'Slide to pay back ${rupees(typed!)}',
          };
    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text('Pay back credit',
                style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
          ),
          const SizedBox(height: 5),
          Text(
              _limit == null
                  ? '$_name has money with you. Give back some or all of it.'
                  : '$_name has ${rupees(limit)} with you. Give back some or all of it.',
              style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(
                  child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
            )
          else if (_blocked != null) ...[
            const SizedBox(height: 14),
            RefundReasonLine(_blocked!),
            const SizedBox(height: 14),
            BlButton('Try again', kind: BlButtonKind.soft, onTap: _load),
          ] else
            IgnorePointer(
              ignoring: _busy,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 14, bottom: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text('Amount',
                              style: Bl.tight(13,
                                  w: FontWeight.w600, ls: 0, c: Bl.ink3)),
                        ),
                        if (over)
                          RefundChip('Use ${rupees(limit)}',
                              onTap: () => setState(
                                  () => _amount.text = amountText(limit)))
                        else if (check != AmountCheck.ok || (limit - typed!) > 0.004)
                          RefundChip('All ${rupees(limit)}',
                              onTap: () => setState(
                                  () => _amount.text = amountText(limit))),
                      ],
                    ),
                  ),
                  Container(
                    height: 62,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: Bl.wellSoft,
                      borderRadius: BorderRadius.circular(16),
                      border: over || _amountRefusal != null
                          ? Border.all(color: Bl.redDeep, width: 2)
                          : null,
                    ),
                    child: Row(
                      children: [
                        Text('₹',
                            style: Bl.tight(22,
                                w: FontWeight.w500, c: Bl.mute)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            key: const ValueKey('pay-back-amount'),
                            controller: _amount,
                            onChanged: (_) =>
                                setState(() => _amountRefusal = null),
                            keyboardType: const TextInputType.numberWithOptions(
                                decimal: true),
                            inputFormatters: [
                              FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                            ],
                            cursorColor: Bl.brand,
                            style: Bl.tight(28, w: FontWeight.w700, ls: -0.03),
                            decoration: const InputDecoration(
                              isCollapsed: true,
                              filled: false,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_amountRefusal != null)
                    RefundReasonLine(_amountRefusal!, color: Bl.redDeep)
                  else if (over)
                    RefundReasonLine(overLimitText(limit, held: true),
                        color: Bl.redDeep),
                  Padding(
                    padding: const EdgeInsets.only(top: 14, bottom: 6),
                    child: Text('Paid with',
                        style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
                  ),
                  RefundMethodSwitch(
                      value: _method,
                      onChanged: (m) => setState(() => _method = m)),
                  Row(
                    children: [
                      Expanded(
                        child: BlField(
                            label: 'Date',
                            value: shortDay(isoDay(_date), year: true),
                            onTap: _pickDate),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: BlField(
                            label: 'Note', hint: 'Optional', controller: _note),
                      ),
                    ],
                  ),
                  Container(
                    margin: const EdgeInsets.only(top: 12),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                        color: Bl.tile, borderRadius: BorderRadius.circular(12)),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text('Their account after this',
                              style: Bl.inter(13,
                                  w: FontWeight.w500, c: Bl.body)),
                        ),
                        Text(accountAfterText(after),
                            key: const ValueKey('pay-back-after'),
                            style: Bl.tight(13.5, w: FontWeight.w700)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          if (_error != null)
            RefundErrorBox(_error!,
                checking: _busy && _unclear,
                onCheckAgain: _unclear ? _checkAgain : null),
          const SizedBox(height: 14),
          BlSlide(slideLabel,
              key: const ValueKey('pay-back-slide'),
              enabled: ready && check == AmountCheck.ok && !_busy && !_unclear,
              onConfirmed: _pay),
        ],
      ),
    );
  }
}
