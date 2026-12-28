import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;
import 'dart:async';

import 'package:mobile_app/core/sync/bill_guard.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/units.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/sync/money_actions.dart'
    show isMissingFunction, refusalCode, serverReason;
import 'package:mobile_app/core/sync/money_refresh.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/core/utils/return_refund.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart'
    show tenantProfileProvider;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/theme/colors.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/refunds/data/client_refund.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/refunds/presentation/refund_widgets.dart';
import 'package:mobile_app/features/returns/presentation/providers/returns_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

// ─── Item parse helper (mirrors _parseItems in invoice_detail_screen.dart) ────

class _ParsedItem {
  final String name;
  final num quantity;
  final double rate;
  /// Needed to decide whether a fractional return quantity is meaningful —
  /// 0.25 KG is, 0.25 carry bags is not.
  final String? unit;
  final Map<String, dynamic> raw;

  const _ParsedItem({
    required this.name,
    required this.quantity,
    required this.rate,
    this.unit,
    required this.raw,
  });
}

double _priceOf(Map<String, dynamic> m) =>
    double.tryParse('${m['rate'] ?? m['price'] ?? m['unit_price'] ?? m['unitPrice'] ?? m['sellingPrice']}') ?? 0;

List<_ParsedItem> _parseItems(Invoice invoice) {
  final raw = invoice.items;
  if (raw == null || raw.isEmpty) return [];

  // We need total qty for proportional rate fallback.
  num totalAllQty = 0;
  for (final item in raw) {
    final m = item as Map<String, dynamic>? ?? {};
    totalAllQty += num.tryParse(
            (m['quantity'] ?? m['qty'])?.toString() ?? '1') ??
        1;
  }

  // A line without a price on a bill that has prices was free: it stays free.
  final priced = raw.any((item) => _priceOf(item as Map<String, dynamic>? ?? {}) > 0);

  return raw.map((item) {
    final m = item as Map<String, dynamic>? ?? {};

    final name = m['name']?.toString() ??
        m['productName']?.toString() ??
        m['product_name']?.toString() ??
        'Item';

    final itemQty =
        num.tryParse((m['quantity'] ?? m['qty'])?.toString() ?? '1') ?? 1;

    final itemUnit = m['unit']?.toString();

    double rate = _priceOf(m);

    // The bill's average, when no line of it has a price recorded.
    if (!priced && invoice.grandTotal > 0 && totalAllQty > 0) {
      rate = invoice.grandTotal * (itemQty / totalAllQty) / itemQty;
    }

    return _ParsedItem(
      name: name,
      unit: itemUnit,
      quantity: itemQty,
      rate: rate,
      raw: m,
    );
  }).toList();
}

// ─── The bill, as the server knows it ─────────────────────────────────────────

/// [bill]: the source bill's rule, discount and lines (the phone's saved copy of
/// a sale does not keep them). [known]: its GST way and earlier returns; null on
/// a server without sale_gst_way, where the shop's setting counts as before.
/// [failed]: something could not be read, so the figure can still change.
typedef ReturnBillAnswer = ({Map<String, dynamic>? bill, KnownBill? known, bool failed});

final returnBillReaderProvider =
    Provider<Future<ReturnBillAnswer> Function(String saleId)>((ref) => (saleId) async {
          final tenantId = (await ref.read(tenantContextProvider.future))?.tenantId;
          final db = Supabase.instance.client;
          var failed = tenantId == null;
          Future<T?> tried<T>(String what, Future<T> Function() read) async {
            try {
              return await read();
            } catch (e) {
              if (e is PostgrestException && e.code == 'PGRST202') rethrow;
              debugPrint('[return] could not read $what: $e');
              failed = true;
              return null;
            }
          }

          final bill = tried('the bill', () => db
              .from('sales')
              .select('gst_after_discount, discount, items')
              .eq('id', saleId)
              .maybeSingle());
          final before = tried('the earlier returns', () => db
              .from('sales_returns')
              .select('items, total_amount')
              .eq('tenant_id', tenantId ?? '')
              .eq('sale_id', saleId)
              .isFilter('deleted_at', null));
          var hasWay = true;
          final way = await tried<dynamic>('how the bill was made', () => db.rpc(
                  'sale_gst_way', params: {'p_sale_id': saleId, 'p_tenant_id': tenantId}))
              .catchError((Object _) {
            hasWay = false; // the server does not have the function yet
            return null;
          });
          final row = await bill;
          // Without the function the earlier returns are not used: no wait for them.
          if (!hasWay) return (bill: row, known: null, failed: row == null);
          final back = await before;
          if (row == null) failed = true;
          final known = KnownBill.fromRows(way, back ?? const []);
          return (
            bill: row,
            // Without the earlier returns the way counts, the closing does not.
            known: back == null && known != null ? KnownBill(known.way, null) : known,
            failed: failed || known == null,
          );
        });

// ─── Screen ───────────────────────────────────────────────────────────────────

class SalesReturnFormScreen extends ConsumerStatefulWidget {
  final Invoice invoice;

  const SalesReturnFormScreen({super.key, required this.invoice});

  @override
  ConsumerState<SalesReturnFormScreen> createState() =>
      _SalesReturnFormScreenState();
}

class _SalesReturnFormScreenState
    extends ConsumerState<SalesReturnFormScreen> {
  // index → return quantity chosen by user
  final Map<int, double> _returnQtys = {};

  // Selected return date (defaults to today)
  late String _date;

  final TextEditingController _reason = TextEditingController();
  bool _isLoading = false;
  // One CRN- id per opened form, made when it opens and resent unchanged on
  // every slide, so a return (and the money paid back with it, whose id is
  // 'RFD-' || this id) that landed is never made twice, even if the person
  // changes the items or the amount after an unclear answer. The server
  // answers a second send of a recorded id as a replay and writes nothing;
  // the done screen then shows what the server holds, not what was typed.
  late final String _returnId = newId('CRN');

  /// Whether the last send that the server took carried the refund keys
  /// (false after the older-server fallback for a walk-in).
  bool _refundKeysLanded = true;

  // Parsed items cached once on build
  late final List<_ParsedItem> _parsedItems;

  // ── How do you settle this? ────────────────────────────────────────────
  /// Walk-in (no client id): the server pays the full value back at once.
  bool get _walkIn => (widget.invoice.clientId ?? '').trim().isEmpty;

  /// "Give money back now" chosen. Starts on "Keep as credit", today's only
  /// result, so nothing is paid out unless someone chooses it.
  bool _payBack = false;
  late RefundMethod _method =
      _walkIn ? walkInStartMethod(widget.invoice.paymentMethod) : RefundMethod.cash;
  final TextEditingController _amount = TextEditingController();
  bool _amountTouched = false;

  /// The most that can go back on a return of [_limitFor], from
  /// client_refund_limit. Null until read.
  double? _limit;
  double? _limitFor;
  bool _limitLoading = false;

  /// Why money cannot go back right now (offline, not allowed, the server
  /// has no refund functions, the limit could not be read). Null: it can.
  String? _settleBlocked;
  bool _settleRetry = false;

  /// What the client owes now (+) or holds (-), read with the limit.
  double? _balance;
  Timer? _limitTimer;

  String? _error;

  /// The server refused the amount (REFUND_OVER_CREDIT / _OVER_RETURN): its
  /// sentence, shown as the red line under the amount until it changes.
  String? _amountRefusal;

  /// An unclear answer: the slide stays off until "Check again" has read
  /// the return by its id. The server treats a resend of the same id as a
  /// replay even if the items or amount changed, so a resend before the
  /// re-read could look accepted while doing nothing new.
  bool _unclear = false;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    // A return is never dated before its bill.
    final billed = billDay(widget.invoice.invoiceDate);
    _date = todayIst();
    if (billed != null && _date.compareTo(isoDay(billed)) < 0) {
      _date = isoDay(billed);
    }
    _parsedItems = _parseItems(widget.invoice);
    _loadBill();
    if (!_walkIn) unawaited(_checkCanRefund());
  }

  bool? _canRefund;

  /// Once per form: online, and may this login pay money back.
  Future<void> _checkCanRefund() async {
    final api = ref.read(refundsApiProvider);
    try {
      await onlineOnlyRefund(api);
    } on String {
      if (mounted) setState(() => _settleBlocked = kRefundNeedsInternet);
      return;
    }
    try {
      final ok = await api.canRefund();
      if (!mounted) return;
      setState(() {
        _canRefund = ok;
        _settleBlocked = ok ? null : kRefundNotAllowed;
        _settleRetry = false;
      });
      if (ok) _scheduleLimit(now: true);
    } catch (e) {
      debugPrint('[return] can_refund failed: $e');
      if (!mounted) return;
      setState(() {
        _settleRetry = refundFailureKind(e) != RefundFailure.notOnServer;
        _settleBlocked = refundFailureKind(e) == RefundFailure.notOnServer
            ? kRefundNotOnServer
            : 'Could not check how much can go back. Keep it as credit, or try again.';
      });
    }
  }

  /// Read the limit for the current return value, a moment after the last
  /// change (the server decides, the phone only shows it).
  void _scheduleLimit({bool now = false}) {
    if (_walkIn || _canRefund != true) return;
    _limitTimer?.cancel();
    _limitTimer = Timer(
        now ? Duration.zero : const Duration(milliseconds: 350), _readLimit);
  }

  Future<void> _readLimit() async {
    final value = _returnTotal;
    if (value <= 0) return;
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null || !mounted) return;
    setState(() => _limitLoading = true);
    final api = ref.read(refundsApiProvider);
    try {
      final r = await Future.wait<dynamic>([
        api.refundLimit(ctx.tenantId, widget.invoice.clientId, returnValue: value),
        api.clientBalance(ctx.tenantId, widget.invoice.clientId!),
      ]);
      if (!mounted) return;
      setState(() {
        _limitLoading = false;
        _limit = r[0] as double;
        _limitFor = value;
        _balance = r[1] as double?;
        _settleBlocked = null;
        _settleRetry = false;
        // The amount starts at the most that can go back, and follows it
        // until the person types their own.
        if (!_amountTouched || parseRefundAmount(_amount.text) == null) {
          _amount.text = amountText(_limit!);
        }
        if (_limit! <= 0.004) _payBack = false;
      });
    } catch (e) {
      debugPrint('[return] client_refund_limit failed: $e');
      if (!mounted) return;
      final kind = refundFailureKind(e);
      setState(() {
        _limitLoading = false;
        _limit = null;
        _limitFor = null;
        _payBack = false;
        _settleRetry = kind != RefundFailure.notOnServer;
        _settleBlocked = kind == RefundFailure.notOnServer
            ? kRefundNotOnServer
            : kind == RefundFailure.notSent
                ? kRefundNeedsInternet
                : 'Could not check how much can go back. Keep it as credit, or try again.';
      });
    }
  }

  void _retrySettle() {
    setState(() {
      _settleBlocked = null;
      _settleRetry = false;
    });
    if (_canRefund == true) {
      _scheduleLimit(now: true);
    } else {
      _checkCanRefund();
    }
  }

  /// The limit on screen is for the return value on screen.
  bool get _limitFresh =>
      _limit != null &&
      _limitFor != null &&
      (_limitFor! - _returnTotal).abs() < 0.005;

  double? get _typedAmount => parseRefundAmount(_amount.text);

  // Read once per opened form (returnBillReaderProvider). Until it is there, or
  // when it could not be read, the figure can still change: said beside it, and
  // the slide names no amount. The server books the right one either way.
  Map<String, dynamic>? _bill;
  KnownBill? _known;
  bool _billAsked = false;
  bool _billFailed = false;
  bool get _unsure => _billAsked || _billFailed;

  Future<void> _loadBill() async {
    final saleId = widget.invoice.saleId ??
        (widget.invoice.isSaleSource ? widget.invoice.id : null);
    if (saleId == null) return;
    _billAsked = true;
    ReturnBillAnswer? a;
    try {
      a = await ref.read(returnBillReaderProvider)(saleId);
    } catch (e) {
      debugPrint('[return] could not read the bill for its refund rule: $e');
    }
    if (!mounted) return;
    setState(() {
      _billAsked = false;
      _billFailed = a == null || a.failed;
      _bill = a?.bill;
      _known = a?.known;
    });
    _scheduleLimit();
  }

  String? get _taxMode {
    final p = ref.read(tenantProfileProvider).valueOrNull;
    return (p?['tax_mode'] as String?)?.toUpperCase();
  }

  double _taxRateOf(_ParsedItem it) =>
      double.tryParse('${it.raw['taxRate'] ?? it.raw['tax_rate'] ?? 0}') ?? 0;

  String _idOf(_ParsedItem it) =>
      '${it.raw['id'] ?? it.raw['product_id'] ?? ''}';

  ReturnRefund get _refund => returnRefund(
        billItems: (_bill?['items'] as List?) ?? widget.invoice.items ?? const [],
        billDiscount:
            double.tryParse('${_bill?['discount'] ?? widget.invoice.discount}') ?? 0,
        flagged: _bill?['gst_after_discount'] == true,
        taxMode: _taxMode,
        known: _known,
        lines: [
          for (int i = 0; i < _parsedItems.length; i++)
            if ((_returnQtys[i] ?? 0) > 0)
              (
                id: _idOf(_parsedItems[i]),
                quantity: _returnQtys[i]!.toDouble(),
                rate: _parsedItems[i].rate,
                taxRate: _taxRateOf(_parsedItems[i]),
              ),
        ],
      );

  @override
  void dispose() {
    _limitTimer?.cancel();
    _reason.dispose();
    _amount.dispose();
    super.dispose();
  }

  // ── Computed return total ──────────────────────────────────────────────────

  // What the customer gets back: on a bill made by the GST-after-discount
  // rule, the units less their share of its discount, plus GST when prices
  // were before GST; in a shop without GST, less their part of the discount;
  // any other bill, units x rate (lib/core/utils/
  // return_refund.dart, the server's sales_return_refund_total).
  double get _returnTotal => _refund.total;

  // ── Date picker ───────────────────────────────────────────────────────────

  Future<void> _pickDate() async {
    final now = shopNow();
    final shown = DateTime.tryParse(_date) ?? now;
    final picked = await showDatePicker(
      context: context,
      initialDate: shown,
      firstDate: billDay(widget.invoice.invoiceDate) ?? DateTime(now.year - 2),
      lastDate: pickerCap(shown),
      currentDate: now,
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: ColorScheme.light(
            primary: AppColors.primary,
            onPrimary: AppColors.onPrimary,
            surface: AppColors.surface,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        _date =
            '${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
      });
    }
  }

  // ── Submit ─────────────────────────────────────────────────────────────────

  /// What this slide asks the server to pay back: null for "keep as
  /// credit". A walk-in sends only a method other than Cash (the server pays
  /// the full value, Cash unless told otherwise, and refuses any other
  /// amount, so the phone's preview of the value is never sent as one).
  ({double? amount, String? method})? get _refundAsk {
    if (_walkIn) {
      return (
        amount: null,
        method: _method == RefundMethod.cash ? null : _method.wire,
      );
    }
    if (!_payBack) return null;
    return (amount: _typedAmount, method: _method.wire);
  }

  Future<void> _submit() async {
    final ctx = ref.read(tenantContextProvider).valueOrNull;
    if (ctx == null) return;
    // A return of a bill still on this phone (waiting, or queued because it
    // could not be sent): send the bill first, or say it is still saving.
    if (!await ensureSaleSavedForReturn(
        context, widget.invoice.saleId ?? widget.invoice.id)) {
      return;
    }
    if (!mounted) return;

    setState(() {
      _isLoading = true;
      _error = null;
      _unclear = false;
    });
    final items = <Map<String, dynamic>>[];
    for (int i = 0; i < _parsedItems.length; i++) {
      final qty = _returnQtys[i] ?? 0;
      if (qty <= 0) continue;
      final item = _parsedItems[i];
      items.add({
        'id': item.raw['id'] ?? item.raw['product_id'] ?? '',
        'name': item.raw['name'] ?? item.raw['product_name'] ?? '',
        'quantity': qty,
        'rate': item.rate,
        'taxRate': _taxRateOf(item),
      });
    }
    final ask = _refundAsk;
    final api = ref.read(refundsApiProvider);
    Future<void> send({bool withRefund = true}) => api.processReturn(
          id: _returnId,
          tenantId: ctx.tenantId,
          saleId: widget.invoice.saleId,
          invoiceId: widget.invoice.isSaleSource ? null : widget.invoice.id,
          clientId: widget.invoice.clientId,
          clientName: widget.invoice.clientName,
          items: items,
          totalAmount: _returnTotal,
          reason: _reason.text.trim().isEmpty ? null : _reason.text.trim(),
          date: _date,
          refundAmount: withRefund ? ask?.amount : null,
          refundMethod: withRefund ? ask?.method : null,
        );
    try {
      // Money back is never queued: offline, nothing is sent (a return was
      // never queued either; it needs the server as before).
      // A walk-in's return always pays money back, Cash included.
      if (_walkIn || ask?.amount != null) {
        try {
          await onlineOnlyRefund(api);
        } on String {
          throw _walkIn ? kWalkInNeedsInternet : kRefundNeedsInternet;
        }
      }
      try {
        await send();
        _refundKeysLanded = true;
      } catch (e) {
        // A walk-in on a server without the refund parameters: the call was
        // refused before anything was written, so send the plain return (the
        // server then records it as before, with no cash-book line).
        if (_walkIn && ask?.method != null && isMissingFunction(e)) {
          await send(withRefund: false);
          _refundKeysLanded = false;
        } else {
          rethrow;
        }
      }
      await _landed(ctx.tenantId, items);
    } catch (e) {
      debugPrint('[return] $_returnId failed: $e');
      if (!mounted) return;
      final kind = refundFailureKind(e);
      final inline = kRefundInlineHints.contains(refusalCode(e));
      setState(() {
        _isLoading = false;
        _unclear = kind == RefundFailure.unclear;
        _amountRefusal = inline ? serverReason(e) : null;
        _error = inline
            ? null
            : e is String
                ? e
                : returnFailureText(e, where: 'Returns');
      });
      // Refused over the amount: the balance moved since it was read.
      if (kRefundAmountHints.contains(refusalCode(e))) _scheduleLimit(now: true);
    }
  }

  /// Re-read after an unclear answer: is the return on the server?
  Future<void> _checkAgain() async {
    final ctx = ref.read(tenantContextProvider).valueOrNull;
    if (ctx == null) return;
    setState(() => _checking = true);
    try {
      final row = await ref.read(refundsApiProvider).returnRow(ctx.tenantId, _returnId);
      if (!mounted) return;
      if (row != null) {
        setState(() => _checking = false);
        await _landed(ctx.tenantId, null);
        return;
      }
      setState(() {
        _checking = false;
        _unclear = false;
        _error = 'Not recorded yet: the server has no record of this return. '
            'Slide again to send it; it cannot be made twice.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _error = refundFailureText(e, where: 'Returns');
      });
    }
  }

  /// The return is on the server. Keep as credit ends as before (a note and
  /// back); money paid back ends on the done screen, with the figures the
  /// server holds.
  Future<void> _landed(String tenantId, List<Map<String, dynamic>>? items) async {
    final api = ref.read(refundsApiProvider);
    // Invalidate returns provider so list refreshes.
    ref.invalidate(salesReturnsProvider(tenantId));
    ref.invalidate(returnRefundsProvider(tenantId));
    if (!_walkIn) ref.invalidate(clientMoneyBackProvider(widget.invoice.clientId!));
    // Invalidate sales and invoices so parent lists stay current.
    try {
      ref.invalidate(recentSalesProvider);
    } catch (_) {}
    try {
      ref.invalidate(invoicesProvider);
    } catch (_) {}
    unawaited(refreshMoneyCopies(ref, clientId: widget.invoice.clientId));

    // What the server recorded (a replay after an unclear answer may hold
    // the first send's figures). Best effort: the local figures otherwise.
    double value = _returnTotal;
    double? booked = value; // null: it could not be read back
    ClientRefund? paid;
    double? left;
    try {
      final r = await Future.wait<dynamic>([
        api.returnRow(tenantId, _returnId),
        api.refundRow(tenantId, 'RFD-$_returnId'),
        if (!_walkIn) api.clientBalance(tenantId, widget.invoice.clientId!),
      ]);
      final ret = r[0] as Map<String, dynamic>?;
      value = (ret?['total_amount'] as num?)?.toDouble() ?? value;
      booked = value;
      paid = r[1] as ClientRefund?;
      if (r.length > 2) left = r[2] as double?;
    } catch (e) {
      debugPrint('[return] read-back failed, showing what was sent: $e');
      booked = null;
      final ask = _refundAsk;
      // The call that carried the refund succeeded, and the server writes
      // the refund in the same transaction as the return.
      if (_refundKeysLanded && ask != null && (_walkIn || ask.amount != null)) {
        paid = ClientRefund(
            id: 'RFD-$_returnId',
            amount: _walkIn ? value : ask.amount!,
            method: ask.method ?? 'CASH',
            date: _date);
      }
    }
    if (!mounted) return;
    setState(() => _isLoading = false);

    final note = returnValueNote(shown: _returnTotal, booked: booked);
    if (paid == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(['Return processed. Stock restored.', ?note].join(' ')),
        duration: Duration(seconds: note == null ? 4 : 10),
        behavior: SnackBarBehavior.floating,
      ));
      Navigator.pop(context);
      return;
    }
    final method = refundMethodFromWire(paid.method);
    final lines = [
      for (int i = 0; i < _parsedItems.length; i++)
        if ((_returnQtys[i] ?? 0) > 0)
          '${_parsedItems[i].name} ×${formatQty(_returnQtys[i]!, _parsedItems[i].unit)}',
    ];
    final units = _returnQtys.values.fold<double>(0, (a, q) => a + q);
    final unitsText =
        units == units.roundToDouble() ? units.toStringAsFixed(0) : '$units';
    final who = _walkIn ? 'Walk-in customer' : widget.invoice.displayClientName;
    Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => RefundDoneScreen(
        title: 'Return done, ${rupees(paid!.amount)} paid back',
        subtitle: '$who · ${method.label} · ${dayAndTime(_date, shopNow())}',
        rows: [
          (
            label: 'Back in stock',
            small: lines.isEmpty ? null : lines.join(', '),
            value: '$unitsText ${units == 1 ? 'unit' : 'units'}',
            out: false
          ),
          (label: 'Return value', small: note, value: rupees(value), out: false),
          (
            label: 'Paid back ${method.phrase}',
            small: null,
            value: rupees(paid.amount),
            out: true
          ),
          if (left != null)
            (
              label: 'Left on their account',
              small: null,
              value: leftOnAccountText(left),
              out: false
            ),
        ],
        cashLine: cashBookLine(paid.amount, method, paid.date),
        refundId: paid.id,
      ),
    ));
  }

  // ── Helpers ────────────────────────────────────────────────────────────────

  String _fmtDateDisplay(String iso) {
    try {
      final d = DateTime.parse(iso);
      const months = [
        'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
        'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
      ];
      return '${d.day} ${months[d.month - 1]} ${d.year}';
    } catch (_) {
      return iso;
    }
  }

  // ── Build ──────────────────────────────────────────────────────────────────

  void _setQty(int i, double v) {
    final max = _parsedItems[i].quantity.toDouble();
    setState(() => _returnQtys[i] = v.clamp(0, max).toDouble());
    _scheduleLimit();
  }

  Widget _stepBtn(String icon, String label, bool primary, VoidCallback? onTap) =>
      BlTap(
        label: label,
        onTap: onTap,
        child: Container(
          width: 30,
          height: 30,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: primary && onTap != null ? Bl.brand : Bl.white,
              shape: BoxShape.circle),
          child: BlIcon(icon,
              size: 14,
              stroke: 2.4,
              color: onTap == null
                  ? Bl.faint
                  : primary
                      ? Bl.white
                      : Bl.ink3),
        ),
      );

  Widget _field(String label, Widget child, {VoidCallback? onTap}) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label,
                style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
            const SizedBox(height: 6),
            BlTap(
              onTap: onTap,
              child: Container(
                height: 50,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.centerLeft,
                decoration: BoxDecoration(
                    color: Bl.wellSoft,
                    borderRadius: BorderRadius.circular(14)),
                child: child,
              ),
            ),
          ],
        ),
      );

  // ── The settle section (boards Phone 1, 2, 3, 6, 7, 8) ──────────────────

  /// Where the client's debt sits, from the bills this phone holds. Display
  /// only: the server's limit already counts every bill.
  ({OwedWhere where, String? bill}) _owedWhere() {
    final cid = widget.invoice.clientId;
    final sales = ref.watch(recentSalesProvider).valueOrNull;
    if (cid == null || sales == null) {
      return (where: OwedWhere.unknown, bill: null);
    }
    final thisSale = widget.invoice.saleId ??
        (widget.invoice.isSaleSource ? widget.invoice.id : null);
    final open = [
      for (final s in sales)
        if (s.shopId == cid &&
            !const ['PAID', 'VOIDED', 'FAILED']
                .contains((s.paymentStatus ?? '').toUpperCase()) &&
            (s.status ?? '').toUpperCase() != 'VOIDED' &&
            (s.totalAmount ?? 0) - (s.paidAmount ?? 0) > 0.5)
          s
    ];
    if (open.isEmpty) return (where: OwedWhere.nowhere, bill: null);
    if (open.length > 1) return (where: OwedWhere.unknown, bill: null);
    final one = open.single;
    if (one.id == thisSale) {
      return (where: OwedWhere.thisBill, bill: widget.invoice.displayNumber);
    }
    return (where: OwedWhere.otherBill, bill: Invoice.fromSale(one).displayNumber);
  }

  bool get _thisBillUnpaid =>
      widget.invoice.grandTotal - widget.invoice.paidAmount > 0.5;

  Widget _eyebrow(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 6),
        child: Text(text, style: Bl.eyebrow),
      );

  Widget _card({
    required String title,
    required String subtitle,
    required bool on,
    VoidCallback? onTap,
    Widget? inner,
    bool fixed = false,
    bool dim = false,
    Key? key,
  }) {
    final ring = fixed
        ? const Color(0xFFE6E5E2)
        : on
            ? Bl.amber
            : const Color(0xFFE6E5E2);
    return Semantics(
      key: key,
      button: onTap != null,
      selected: on,
      enabled: !dim,
      label: '$title. $subtitle',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: fixed
                ? Bl.tile
                : on
                    ? const Color(0xFFFFFBF5)
                    : Bl.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: ring, width: on && !fixed ? 2 : 1.5),
          ),
          child: Opacity(
            opacity: dim ? 0.55 : 1,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ExcludeSemantics(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 20,
                        height: 20,
                        margin: const EdgeInsets.only(top: 1),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Bl.white,
                          border: Border.all(
                              color: on
                                  ? (fixed ? Bl.ink : Bl.amber)
                                  : const Color(0xFFC9CDD2),
                              width: on ? 6 : 2),
                        ),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(title,
                                style: Bl.tight(14.5, w: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text(subtitle,
                                style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (inner != null) ...[
                  const SizedBox(height: 12),
                  Container(height: 1, color: const Color(0xFFF1E6D6)),
                  const SizedBox(height: 12),
                  inner,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _settleSection() {
    final pad = const EdgeInsets.symmetric(horizontal: 16);
    if (_walkIn) {
      // Phone 7: no cards, the amount is fixed at the return value.
      return [
        _eyebrow('MONEY BACK'),
        Padding(
          padding: pad,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFE6E5E2), width: 1.5)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Paid with',
                        style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3)),
                    const SizedBox(height: 6),
                    RefundMethodSwitch(
                        value: _method,
                        onChanged: _isLoading
                            ? null
                            : (m) => setState(() => _method = m)),
                    Container(
                      margin: const EdgeInsets.only(top: 10),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                          color: Bl.tile, borderRadius: BorderRadius.circular(14)),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text('Goes back to the customer',
                                style: Bl.inter(13, w: FontWeight.w500, c: Bl.body)),
                          ),
                          Text('${_unsure ? 'About ' : ''}${rupees(_returnTotal)}',
                              style: Bl.tight(22, w: FontWeight.w700, ls: -0.02)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              const RefundReasonLine(
                  'A walk-in has no account to keep credit on, so the full return value goes back.'),
            ],
          ),
        ),
      ];
    }

    final name = widget.invoice.displayClientName;
    final fresh = _limitFresh;
    final plan = fresh ? SettlePlan(value: _returnTotal, limit: _limit!) : null;

    // Phone 3: nothing can go back. One fixed result, no cards.
    if (plan != null && plan.onlyLowersDebt) {
      final before = _balance;
      return [
        _eyebrow('HOW DO YOU SETTLE THIS?'),
        Padding(
          padding: pad,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _card(
                key: const ValueKey('settle-fixed'),
                title: 'Take it off what they owe',
                subtitle: _thisBillUnpaid
                    ? '$name still owes for this bill'
                    : '$name still owes you',
                on: true,
                fixed: true,
                inner: before == null
                    ? null
                    : Row(
                        children: [
                          Text('Owes you',
                              style: Bl.tight(13, w: FontWeight.w600, c: Bl.body)),
                          const SizedBox(width: 8),
                          Text(rupees(before),
                              style: Bl.tight(13, w: FontWeight.w500, c: Bl.mute)
                                  .copyWith(decoration: TextDecoration.lineThrough)),
                          const SizedBox(width: 8),
                          const BlIcon(BlIcons.arrowRight, size: 15, color: Bl.body),
                          const SizedBox(width: 8),
                          Text(rupees(before - _returnTotal < 0 ? 0 : before - _returnTotal),
                              style: Bl.tight(15, w: FontWeight.w700)),
                        ],
                      ),
              ),
              const SizedBox(height: 8),
              RefundReasonLine(_thisBillUnpaid
                  ? 'No money to give back: this bill has not been paid yet.'
                  : 'No money to give back: they still owe more than this return on other bills.'),
            ],
          ),
        ),
      ];
    }

    final owed = _owedWhere();
    final blocked = _settleBlocked;
    final checking = blocked == null && !fresh;
    final keepSub = plan == null
        ? 'Used against their next bill'
        : keepCreditSubtitle(plan, where: owed.where);
    final backSub = blocked ??
        (plan == null
            ? 'Checking how much can go back'
            : moneyBackSubtitle(plan, where: owed.where, otherBill: owed.bill));
    final canChoose = blocked == null && plan != null && !_isLoading;

    return [
      _eyebrow('HOW DO YOU SETTLE THIS?'),
      Padding(
        padding: pad,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _card(
              key: const ValueKey('settle-keep'),
              title: 'Keep as credit on their account',
              subtitle: keepSub,
              on: !_payBack,
              onTap: _isLoading ? null : () => setState(() => _payBack = false),
            ),
            const SizedBox(height: 8),
            _card(
              key: const ValueKey('settle-back'),
              title: 'Give money back now',
              subtitle: backSub,
              on: _payBack && canChoose,
              dim: blocked != null || checking,
              onTap: canChoose ? () => setState(() => _payBack = true) : null,
              inner: _payBack && canChoose ? _moneyBackInner(plan, owed.bill) : null,
            ),
            if (blocked != null && _settleRetry)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: RefundChip('Try again',
                      neutral: true, onTap: _retrySettle),
                ),
              ),
            if (checking && _limitLoading)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: LinearProgressIndicator(
                    minHeight: 2, color: Bl.amber, backgroundColor: Bl.well),
              ),
          ],
        ),
      ),
    ];
  }

  Widget _moneyBackInner(SettlePlan plan, String? owedBill) {
    final typed = _typedAmount;
    final check = checkRefundAmount(typed, plan.limit);
    final over = check == AmountCheck.over;
    final breakdown = refundBreakdown(
        plan: plan,
        amount: typed,
        method: _method,
        owedBill: plan.cleared > 0 ? owedBill : null);
    final all = check == AmountCheck.ok && (plan.limit - typed!).abs() < 0.005;
    void fill() => setState(() {
          _amount.text = amountText(plan.limit);
          _amountTouched = false;
          _amountRefusal = null;
        });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RefundMethodSwitch(
            value: _method, onChanged: (m) => setState(() => _method = m)),
        Container(
          height: 56,
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
          decoration: BoxDecoration(
            color: Bl.white,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
                color: over || _amountRefusal != null
                    ? Bl.redDeep
                    : const Color(0xFFE6E5E2),
                width: over || _amountRefusal != null ? 2 : 1.5),
          ),
          child: Row(
            children: [
              Text('₹', style: Bl.tight(20, w: FontWeight.w500, c: Bl.mute)),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  key: const ValueKey('refund-amount'),
                  controller: _amount,
                  onChanged: (_) => setState(() {
                    _amountTouched = true;
                    _amountRefusal = null;
                  }),
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                  ],
                  cursorColor: Bl.brand,
                  style: Bl.tight(24, w: FontWeight.w700, ls: -0.02),
                  decoration: const InputDecoration(
                    isCollapsed: true,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                ),
              ),
              if (over)
                RefundChip('Use ${rupees(plan.limit)}', onTap: fill)
              else if (all)
                const RefundChip('All of it', neutral: true)
              else
                RefundChip('All ${rupees(plan.limit)}', onTap: fill),
            ],
          ),
        ),
        if (_amountRefusal != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: RefundReasonLine(_amountRefusal!, color: Bl.redDeep),
            ),
          )
        else if (over)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: RefundReasonLine(overLimitText(plan.limit),
                  color: Bl.redDeep),
            ),
          )
        else if (check == AmountCheck.zero || check == AmountCheck.empty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
                'Enter an amount above zero. To give nothing back, keep it as credit.',
                style: Bl.inter(12, c: Bl.body, h: 1.45)),
          )
        else if (breakdown.isNotEmpty)
          _breakdownBox(breakdown)
        else
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(amountNote(limit: plan.limit, amount: typed!),
                style: Bl.inter(12, c: Bl.body, h: 1.45)),
          ),
      ],
    );
  }

  Widget _breakdownBox(List<BreakdownLine> lines) {
    Color dot(BreakdownKind k) => switch (k) {
          BreakdownKind.clears => const Color(0xFFB7BCC2),
          BreakdownKind.paidBack => kOut,
          BreakdownKind.staysCredit => Bl.brand,
        };
    final total = lines.fold<double>(0, (a, l) => a + l.amount);
    return Container(
      key: const ValueKey('refund-breakdown'),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
          color: Bl.tile, borderRadius: BorderRadius.circular(12)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 7),
            child: Row(
              children: [
                Expanded(
                    child: Text('This return',
                        style: Bl.tight(13, w: FontWeight.w600))),
                Text(rupees(total), style: Bl.tight(13, w: FontWeight.w600)),
              ],
            ),
          ),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: SizedBox(
              height: 6,
              child: Row(
                children: [
                  for (var i = 0; i < lines.length; i++) ...[
                    if (i > 0) const SizedBox(width: 2),
                    Expanded(
                      flex: (lines[i].amount * 100).round().clamp(1, 1 << 30),
                      child: Container(color: dot(lines[i].kind)),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 9),
          for (final l in lines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration:
                        BoxDecoration(color: dot(l.kind), shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(l.label,
                        style: Bl.inter(13, w: FontWeight.w500, c: Bl.ink2)),
                  ),
                  Text(rupees(l.amount),
                      style: Bl.tight(13.5,
                          w: FontWeight.w700,
                          c: l.kind == BreakdownKind.paidBack ? kOut : Bl.ink)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Kept loaded: the slide and the limit read it without waiting.
    ref.watch(tenantContextProvider);
    final inv = widget.invoice;
    final name = inv.displayClientName;
    final initials = BlPartyAvatar.initials(name);
    final picked = _returnQtys.values.where((q) => q > 0).length;
    final units = _returnQtys.values.fold<double>(0, (a, q) => a + q);
    final unitsText =
        units == units.roundToDouble() ? units.toStringAsFixed(0) : '$units';
    final unitWord = units == 1 ? 'unit' : 'units';
    // The footer and the slide name the money when money goes back.
    final payNow = !_walkIn && _payBack;
    final check = payNow
        ? (_limitFresh
            ? checkRefundAmount(_typedAmount, _limit!)
            : AmountCheck.empty)
        : AmountCheck.ok;
    final String? paidBackLine = _walkIn && units > 0 && _returnTotal > 0
        ? '${_unsure ? 'About ' : ''}${rupees(_returnTotal)}'
        : payNow && _typedAmount != null && _typedAmount! > 0
            ? rupees(_typedAmount!)
            : null;
    final slideOn = units > 0 && (!payNow || check == AmountCheck.ok);
    final slideLabel = _walkIn && units > 0 && _returnTotal > 0
        ? (_unsure ? 'Slide to return and pay' : 'Slide to return and pay ${rupees(_returnTotal)}')
        : payNow && !_limitFresh && units > 0
            ? 'Checking how much can go back'
            : payNow && _unsure && units > 0 && check == AmountCheck.ok
            ? 'Slide to return and pay'
            : returnSlideLabel(
                units: units,
                payBack: payNow,
                amount: _typedAmount,
                check: check);

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Process Return'),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: BlEntrance.all([
                    // ── Which bill ───────────────────────────────────────
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                          color: Bl.tile,
                          borderRadius: BorderRadius.circular(16)),
                      child: Row(
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            alignment: Alignment.center,
                            decoration: const BoxDecoration(
                                color: Color(0xFFFFF3D6),
                                shape: BoxShape.circle),
                            child: initials.isEmpty
                                ? const BlIcon(BlIcons.person,
                                    size: 16, color: Bl.ink3)
                                : Text(initials,
                                    style: Bl.tight(13,
                                        w: FontWeight.w700,
                                        ls: 0,
                                        c: Bl.ink3)),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        Bl.tight(14.5, w: FontWeight.w600)),
                                const SizedBox(height: 1),
                                Text(
                                    [
                                      inv.displayNumber,
                                      if (inv.invoiceDate != null)
                                        _fmtDateDisplay(inv.invoiceDate!),
                                      'credit note',
                                    ].join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Bl.inter(12,
                                        c: const Color(0xFF7A8088))),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(Money.inr(inv.grandTotal),
                                  style: Bl.tight(15, w: FontWeight.w700)),
                              Text(
                                  inv.paidAmount > 0.5 &&
                                          inv.grandTotal - inv.paidAmount > 0.5
                                      ? '${rupees(inv.paidAmount)} paid'
                                      : 'sale total',
                                  style: Bl.inter(11.5,
                                      c: const Color(0xFF7A8088))),
                            ],
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 16, 18, 4),
                      child: Row(
                        children: [
                          Expanded(
                              child: Text('WHAT IS COMING BACK?',
                                  style: Bl.eyebrow)),
                          Text('$picked of ${_parsedItems.length}',
                              style: Bl.eyebrow),
                        ],
                      ),
                    ),

                    // ── Items: tick to return, then set how many ─────────
                    if (_parsedItems.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 8, 18, 8),
                        child: Text('No item details available',
                            style: Bl.inter(13, c: Bl.mute)),
                      )
                    else
                      Column(
                        children: [
                          for (var i = 0; i < _parsedItems.length; i++)
                            () {
                              final item = _parsedItems[i];
                              final qty = _returnQtys[i] ?? 0;
                              final max = item.quantity.toDouble();
                              final on = qty > 0;
                              return Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 18, vertical: 8),
                                decoration: BoxDecoration(
                                  color:
                                      on ? const Color(0xFFFFFBF3) : null,
                                  border: const Border(
                                      bottom: BorderSide(color: Bl.sep)),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Semantics(
                                        checked: on,
                                        label: item.name,
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: () => _setQty(
                                              i, on ? 0 : (max < 1 ? max : 1)),
                                          child: Padding(
                                            padding:
                                                const EdgeInsets.symmetric(
                                                    vertical: 3),
                                            child: Row(
                                              children: [
                                                Container(
                                                  width: 24,
                                                  height: 24,
                                                  alignment: Alignment.center,
                                                  decoration: BoxDecoration(
                                                    color: on
                                                        ? Bl.brand
                                                        : null,
                                                    shape: BoxShape.circle,
                                                    border: on
                                                        ? null
                                                        : Border.all(
                                                            width: 1.5,
                                                            color: const Color(
                                                                0xFFCFCFCF)),
                                                  ),
                                                  child: on
                                                      ? const BlIcon(
                                                          BlIcons.check,
                                                          size: 13,
                                                          color: Bl.white,
                                                          stroke: 3)
                                                      : null,
                                                ),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .start,
                                                    children: [
                                                      Text(item.name,
                                                          maxLines: 2,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: Bl.tight(14.5,
                                                              w: FontWeight
                                                                  .w600)),
                                                      const SizedBox(height: 1),
                                                      Text(
                                                          '${Money.inr(item.rate)} each · up to ${formatQty(max, item.unit)}',
                                                          style: Bl.inter(12,
                                                              c: const Color(
                                                                  0xFF7A8088))),
                                                    ],
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (on)
                                      Container(
                                        margin: const EdgeInsets.only(left: 8),
                                        padding: const EdgeInsets.all(3),
                                        decoration: BoxDecoration(
                                            color: const Color(0xFFFFF3DC),
                                            borderRadius:
                                                BorderRadius.circular(999)),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            _stepBtn(BlIcons.minus, 'One less',
                                                false, () => _setQty(i, qty - 1)),
                                            ConstrainedBox(
                                              constraints: const BoxConstraints(
                                                  minWidth: 34),
                                              child: Text(
                                                  formatQty(qty, item.unit),
                                                  textAlign: TextAlign.center,
                                                  style: Bl.tight(14.5,
                                                      w: FontWeight.w700,
                                                      ls: 0)),
                                            ),
                                            _stepBtn(
                                                BlIcons.plus,
                                                'One more',
                                                true,
                                                qty < max
                                                    ? () => _setQty(i, qty + 1)
                                                    : null),
                                          ],
                                        ),
                                      ),
                                  ],
                                ),
                              );
                            }(),
                        ],
                      ),

                    if (units > 0) ..._settleSection(),

                    _field(
                      'Return date',
                      Row(
                        children: [
                          Expanded(
                            child: Text(_fmtDateDisplay(_date),
                                style: Bl.tight(15.5,
                                    w: FontWeight.w600, ls: 0)),
                          ),
                          const BlIcon(
                              '<rect x="4" y="5" width="16" height="15" rx="2"/><path d="M4 10h16M9 3v4M15 3v4"/>',
                              size: 16,
                              color: Color(0xFF7A8088)),
                        ],
                      ),
                      onTap: _pickDate,
                    ),
                    _field(
                      'Reason (optional)',
                      TextField(
                        controller: _reason,
                        cursorColor: Bl.brand,
                        textCapitalization: TextCapitalization.sentences,
                        style: Bl.tight(15.5, w: FontWeight.w600, ls: 0),
                        decoration: InputDecoration(
                          isCollapsed: true,
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          hintText: 'e.g. damaged pack',
                          hintStyle: Bl.tight(15.5,
                              w: FontWeight.w500,
                              ls: 0,
                              c: const Color(0xFFA8ADB4)),
                        ),
                      ),
                    ),
                  ]),
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
              decoration: const BoxDecoration(
                  color: Bl.white,
                  border: Border(top: BorderSide(color: Bl.sep))),
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text('Return total · $unitsText $unitWord',
                              style: Bl.tight(12.5,
                                  w: FontWeight.w500, c: Bl.mute)),
                        ),
                        Text(Money.inr(_returnTotal),
                            style:
                                Bl.tight(18, w: FontWeight.w800, ls: -0.03)),
                      ],
                    ),
                  ),
                  if (_unsure && units > 0)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: RefundReasonLine(
                          _billAsked
                              ? 'Checking how this bill was made. The amount may still change.'
                              : 'This bill could not be checked, so the amount may change. The server works it out when you save.',
                          key: const ValueKey('return-unsure')),
                    ),
                  if (paidBackLine != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text('Paid back ${_method.phrase}',
                                style: Bl.tight(12.5,
                                    w: FontWeight.w500, c: Bl.mute)),
                          ),
                          Text(paidBackLine,
                              key: const ValueKey('return-paid-back'),
                              style: Bl.tight(14,
                                  w: FontWeight.w700, c: kOut)),
                        ],
                      ),
                    )
                  else
                    const SizedBox(height: 4),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: RefundErrorBox(_error!,
                          checking: _checking,
                          onCheckAgain: _unclear ? _checkAgain : null),
                    ),
                  BlSlide(
                    _isLoading ? 'Processing' : slideLabel,
                    key: const ValueKey('return-slide'),
                    enabled: slideOn && !_isLoading && !_checking && !_unclear,
                    onConfirmed: _submit,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
