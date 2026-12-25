import 'package:mobile_app/core/sync/bill_guard.dart';
import 'package:mobile_app/core/sync/open_read_gate.dart';
import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart' show syncOnlineProvider;
import 'package:mobile_app/core/errors/bl_error_card.dart';
import 'package:mobile_app/core/errors/error_capture.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/errors/error_report.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/cash_collection/data/open_collections.dart';
import 'package:mobile_app/features/cash_collection/presentation/open_payment_card.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_with_bills.dart';
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/theme/colors.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart' show PendingBillPayment;
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;

class ClientSettlementScreen extends ConsumerStatefulWidget {
  final Client client;
  const ClientSettlementScreen({super.key, required this.client});

  @override
  ConsumerState<ClientSettlementScreen> createState() =>
      _ClientSettlementScreenState();
}

class _ClientSettlementScreenState
    extends ConsumerState<ClientSettlementScreen> {
  final _amountController = TextEditingController();
  final _notesController = TextEditingController();

  String _date = _todayIso();
  String _method = 'CASH';
  Set<String> _selectedInvoiceIds = {};
  bool _isLoading = false;
  // The payments of this client the server has not answered (kept on the phone).
  // While one is open the person says which payment a press is.
  List<PendingBillPayment> _open = const [];
  ErrorReport? _openReport;
  bool _asking = false;

  // The last failed save, shown as the outcome card. What was typed stays in
  // the fields; nothing here is cleared on failure.
  ErrorReport? _failure;
  String? _failureKept;
  bool _checking = false;
  // The client's balance as just re-read from the server by "Check client".
  double? _checkedOutstanding;
  // The one small balance read made when the screen opens, so the amount owed
  // is the server's and not a phone copy up to ten minutes old.
  final _openRead = OpenReadGate();

  static String _todayIso() => todayIst();

  @override
  void initState() {
    super.initState();
    _refreshOnOpen();
    _showOpen();
  }

  Future<List<PendingBillPayment>> _readOpen() async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) return const [];
    final open = await openCollections(ctx.tenantId, widget.client.id);
    final report = open.isEmpty
        ? null
        : await openPaymentReport(open.first, screen: 'Collect Payment');
    if (mounted) {
      setState(() {
        _open = open;
        _openReport = report;
      });
    }
    return open;
  }

  Future<void> _showOpen() async {
    try {
      await _readOpen();
    } catch (e) {
      // Read again before anything is sent (_submit).
      debugPrint('[collect payment] open payments could not be read: $e');
    }
  }

  /// One read of this client's balance when the screen opens. Offline or
  /// failing, the cached figure stays and collecting is not blocked. Not
  /// reported as an error: nothing was lost, and "Check client" is still there.
  Future<void> _refreshOnOpen() async {
    if (!_openRead.tryStart()) return;
    final started = _openRead.token;
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) return;
      final owes = await _readOutstanding(ctx.tenantId);
      // A save or a "Check client" got a newer figure while this was out.
      if (!mounted || owes == null || !_openRead.accepts(started)) return;
      setState(() => _checkedOutstanding = owes);
    } catch (e) {
      debugPrint('[collect payment] balance read on open failed: $e');
    }
  }

  /// The client's balance as the SERVER holds it now: one row, one column.
  Future<double?> _readOutstanding(String tenantId) async {
    final row = await supabase
        .from('clients')
        .select('outstanding_balance')
        .eq('id', widget.client.id)
        .eq('tenant_id', tenantId)
        .maybeSingle()
        .timeout(const Duration(seconds: 10));
    return (row?['outstanding_balance'] as num?)?.toDouble();
  }

  @override
  void dispose() {
    _amountController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  // ─── helpers ──────────────────────────────────────────────────────────────

  String _formatDate(String iso) {
    try {
      final d = DateTime.parse(iso);
      const months = [
        'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
        'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
      ];
      return '${d.day} ${months[d.month - 1]} ${d.year}';
    } catch (_) {
      return iso;
    }
  }

  /// Unpaid invoices PLUS part-paid/unpaid cash-type sales that were never
  /// converted to an invoice — those carry a real balance too, so the cashier
  /// must be able to see and settle them here. Synthetic rows get a `SALE:`
  /// id prefix; ticked, they are sent to the server as they are (p_bills
  /// takes an invoice id or 'SALE:' + sale id).
  List<Invoice> _unpaidInvoices(List<Invoice> all, List<Sale> sales) {
    final invRows = all
        .where((inv) =>
            inv.clientId == widget.client.id && inv.paymentStatus != 'PAID')
        .toList();
    final invoicedSaleIds =
        invRows.map((i) => i.saleId).whereType<String>().toSet();

    final saleRows = sales.where((s) {
      if (s.shopId != widget.client.id) return false;
      final method = (s.paymentMethod ?? '').toUpperCase();
      if (method == 'CREDIT') return false;
      final st = (s.paymentStatus ?? s.status ?? '').toUpperCase();
      if (!['PARTIAL', 'UNPAID', 'PENDING'].contains(st)) return false;
      return !invoicedSaleIds.contains(s.id);
    }).map((s) => Invoice(
          id: 'SALE:${s.id}',
          invoiceNumber: 'Sale ${s.id.split('-').last}',
          clientId: s.shopId,
          clientName: s.displayCustomerName,
          invoiceDate: s.date,
          dueDate: s.date,
          grandTotal: s.totalAmount ?? 0,
          paidAmount: s.paidAmount ?? 0,
          paymentStatus: (s.paymentStatus ?? 'UNPAID').toUpperCase(),
          paymentMethod: s.paymentMethod,
          items: s.items,
        ));

    return [...invRows, ...saleRows];
  }

  double _selectedTotal(List<Invoice> unpaid) => unpaid
      .where((inv) => _selectedInvoiceIds.contains(inv.id))
      .fold(0, (s, inv) => s + inv.outstanding);

  // ─── date picker ──────────────────────────────────────────────────────────

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.tryParse(_date) ?? now,
      firstDate: DateTime(now.year - 2),
      lastDate: DateTime(now.year + 1),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
            primary: AppColors.primary,
            onPrimary: Colors.white,
            surface: Colors.white,
            onSurface: AppColors.inkPrimary,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null) {
      setState(() {
        _date =
            '${picked.year.toString().padLeft(4, '0')}-'
            '${picked.month.toString().padLeft(2, '0')}-'
            '${picked.day.toString().padLeft(2, '0')}';
      });
    }
  }

  // ─── submit ───────────────────────────────────────────────────────────────

  Future<void> _submit({OpenPaymentChoice? choice}) async {
    if (_asking || _isLoading) return;
    _asking = true;
    try {
      await _askThenSend(choice);
    } finally {
      _asking = false;
    }
  }

  Future<void> _askThenSend(OpenPaymentChoice? choice) async {
    final typed =
        double.tryParse(_amountController.text.replaceAll(',', '')) ?? 0;
    if (typed <= 0 && choice != OpenPaymentChoice.same) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a valid amount')),
      );
      return;
    }
    // An earlier payment of this client has no answer: is this that one?
    PendingBillPayment? again;
    final open = await _readOpen();
    if (!mounted) return;
    final asked = openToAsk(open, typed, _method);
    if (asked != null) {
      final said = choice ??
          await askAboutOpenPayment(context, asked,
              clientName: widget.client.name ?? 'this client',
              open: open.length,
              screen: 'Collect Payment');
      if (!mounted || said == null) return;
      if (said == OpenPaymentChoice.same) again = asked;
    }
    if (again == null && typed <= 0) return;
    final amt = again?.amount ?? typed;
    // A bill of this client still waiting on this phone (send_bills_mode)
    // goes first: the payment is spread over the client's bills.
    if (!await ensureClientBillsOnServer(context, widget.client.id)) return;
    if (!mounted) return;
    // A save is starting: an open-read still in flight is now older than it.
    _openRead.supersede();
    setState(() {
      _isLoading = true;
      _failure = null;
    });
    // For the outcome card: did the request leave the phone? One call, so
    // there is no earlier write that could have landed.
    var sent = false;
    String? tenantId;
    PendingBillPayment? pay = again;
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) return;
      tenantId = ctx.tenantId;

      // One settle_client_payment call, ticked or not. The server writes one
      // receipt for the whole amount and spreads it: the ticked bills first,
      // in tick order (p_bills, collect_with_bills.dart), then the client's
      // open bills oldest first, then an advance. The phone writes no
      // invoice, sale or payment row. Same function web and desktop use.
      final p = pay ??= newCollection(
        tenantId: ctx.tenantId,
        clientId: widget.client.id,
        amount: amt,
        date: _date,
        method: _method,
        notes: _notesController.text,
        bills: billsForServer(_selectedInvoiceIds),
      );
      sent = true;
      final answer = await sendCollection(p,
          again: again != null,
          send: () => sendClientCollection(
                (name, params) => supabase.rpc(name, params: params),
                id: p.id,
                tenantId: p.tenantId,
                clientId: widget.client.id,
                amount: p.amount,
                date: p.date,
                method: p.method,
                notes: p.notes,
                recordedBy: supabase.auth.currentUser?.id,
                bills: p.bills,
              ));
      final what = readSettleAnswer(answer, resend: again != null);
      if (what == SettleAnswer.notRecorded) {
        // Another payment already used this id: this money is NOT in the
        // books. Say so and stay on the form; the next try gets a new id.
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text(kSettleNotRecorded),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 8),
          ));
        }
        return;
      }
      final already = what == SettleAnswer.alreadyRecorded;

      ref.invalidate(clientPaymentsProvider);
      ref.invalidate(clientPaymentsForClientProvider(widget.client.id));
      ref.invalidate(clientsProvider);
      ref.invalidate(invoicesProvider);

      if (already && mounted) {
        await showAlreadyRecorded(context, p,
            clientName: widget.client.name ?? 'this client',
            text: deletedSince(answer) ? kSettleDeletedSince : kSettleAlreadyRecorded,
            screen: 'Collect Payment');
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${Money.inr(amt)} payment recorded'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      if (!mounted) return;
      // The earlier payment is settled; a different amount on the form is not
      // recorded yet, so the form stays. The same while another one is open.
      final left = await _readOpen();
      if (!mounted) return;
      final done = again == null ||
          (left.isEmpty && !deletedSince(answer) && (typed <= 0 || (typed - amt).abs() < 0.005));
      if (done) Navigator.pop(context);
    } catch (e, st) {
      final kept = pay != null &&
          (await openCollections(pay.tenantId, widget.client.id)).any((p) => p.id == pay!.id);
      // Sent again and refused, or never sent: that says nothing about the
      // first try, so never "nothing was added".
      final base = classifyError(e);
      final unproven =
          again != null && kept && base.outcome != ErrorOutcome.mayHaveSaved;
      // captureError prints the full error and stack first, then logs it.
      final report = await captureError(e, st,
          // The server has no p_bills: nothing ran, nothing was written.
          result: e is TickedBillsNotOnServer
              ? ErrorResult(errorCodeInfo('DB-06'),
                  outcome: errorCodeInfo('DB-06').outcome,
                  serverReason: kTickedBillsNotOnServer)
              : unproven
                  ? ErrorResult(base.info,
                      outcome: ErrorOutcome.mayHaveSaved, serverReason: base.serverReason)
                  : null,
          screen: 'Collect Payment',
          action: 'Record payment',
          tenantId: tenantId ?? ref.read(tenantContextProvider).valueOrNull?.tenantId,
          userId: supabase.auth.currentUser?.id,
          sent: sent);
      if (kept) rememberOpenReport(pay.id, report);
      if (mounted) await _showOpen();
      if (mounted) {
        setState(() {
          _failure = report;
          _failureKept = _keptLine(amt);
        });
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // ─── failure card ─────────────────────────────────────────────────────────

  String _keptLine(double amt) {
    final method = _methods
        .firstWhere((m) => m.$1 == _method, orElse: () => _methods.first)
        .$2;
    final d = DateTime.tryParse(_date);
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final day = d == null ? _date : '${d.day} ${months[d.month - 1]}';
    final n = _selectedInvoiceIds.length;
    final bills = n == 0 ? '' : ', $n bill${n == 1 ? '' : 's'} ticked';
    return '${Money.inr(amt)}, $method, $day$bills is kept on screen';
  }

  /// "Try again". After "May have saved" the payment is still open, so [_submit]
  /// asks whether this is that one.
  Future<void> _retry() async {
    final f = _failure;
    if (f == null) return;
    await _submit();
  }

  /// "Check client": re-read the client's balance and latest payments from
  /// the SERVER. Not the list providers: those fall back to the phone's cache
  /// when offline, which would show an old balance as if it were fresh.
  Future<void> _checkClient() async {
    if (_checking) return;
    setState(() => _checking = true);
    String? tenantId;
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) return;
      tenantId = ctx.tenantId;
      final owes = await _readOutstanding(ctx.tenantId);
      final pays = await supabase
          .from('client_payments')
          .select('id, date, amount, payment_method, created_at')
          .eq('client_id', widget.client.id)
          .eq('tenant_id', ctx.tenantId)
          .isFilter('deleted_at', null)
          .order('created_at', ascending: false)
          .limit(5)
          .timeout(const Duration(seconds: 10));
      ref.invalidate(clientPaymentsProvider);
      ref.invalidate(clientPaymentsForClientProvider(widget.client.id));
      ref.invalidate(clientsProvider);
      ref.invalidate(invoicesProvider);
      if (!mounted) return;
      _openRead.supersede();
      setState(() => _checkedOutstanding = owes);
      // An open payment whose receipt is among these is recorded: answered.
      await foundInBooks([for (final p in pays) '${p['id']}'],
          tenantId: ctx.tenantId, clientId: widget.client.id);
      await _showOpen();
      if (!mounted) return;
      await _showChecked(owes, (pays as List).cast<Map<String, dynamic>>());
    } catch (e, st) {
      // A read changes nothing in the books, whatever the cause.
      final base = classifyError(e);
      final report = await captureError(e, st,
          screen: 'Collect Payment',
          action: 'Check client',
          tenantId: tenantId,
          userId: supabase.auth.currentUser?.id,
          result: ErrorResult(base.info, outcome: ErrorOutcome.noChange));
      if (!mounted) return;
      await showErrorCardDialog(context,
          report: report,
          message: 'Could not check the client: ${base.info.title.toLowerCase()}. '
              'Nothing was changed. ${base.info.advice}');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _showChecked(double? owes, List<Map<String, dynamic>> pays) {
    final name = widget.client.name ?? 'This client';
    String when(Map<String, dynamic> p) {
      final c = DateTime.tryParse('${p['created_at'] ?? ''}');
      if (c == null) return _formatDate('${p['date'] ?? ''}');
      return formatIst(c).replaceFirst(RegExp(r' \d{4},'), ',');
    }

    return showBlSheet<void>(
      context: context,
      builder: (ctx) => Column(
        key: const Key('checked-client'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const BlSheetTitle('Checked just now'),
          const SizedBox(height: 6),
          Text(
              owes == null
                  ? '$name was not found on the server.'
                  : owes > 0.5
                      ? '$name owes you ${Money.inr(owes)} now.'
                      : owes < -0.5
                          ? '$name has ${Money.inr(-owes)} paid in advance.'
                          : '$name is settled.',
              style: Bl.tight(15, w: FontWeight.w600)),
          const SizedBox(height: 12),
          Text('LATEST PAYMENTS', style: Bl.eyebrow),
          const SizedBox(height: 4),
          if (pays.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text('No payments recorded.',
                  style: Bl.inter(13, c: Bl.mute)),
            ),
          for (final p in pays)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: const BoxDecoration(
                  border: Border(bottom: BorderSide(color: Bl.sep))),
              child: Row(children: [
                Expanded(
                  child: Text(
                      '${when(p)} · ${(p['payment_method'] ?? '').toString()}',
                      style: Bl.inter(13, c: Bl.ink3)),
                ),
                Text(Money.inr((p['amount'] as num?)?.toDouble() ?? 0),
                    style: Bl.tight(14, w: FontWeight.w600)),
              ]),
            ),
          const SizedBox(height: 10),
          Text(
              'If the payment you just tried is in this list, it is saved: '
              'tap Got it on the card. If it is not, tap Try again.',
              style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
        ],
      ),
    );
  }

  Widget _failureSlot(bool? online) {
    final f = _failure;
    if (f == null) {
      final report = _openReport;
      if (_open.isEmpty || report == null) return const SizedBox.shrink();
      final typed =
          double.tryParse(_amountController.text.replaceAll(',', '')) ?? 0;
      return BlErrorCard(
        report: report,
        margin: const EdgeInsets.fromLTRB(14, 12, 14, 0),
        message: openPaymentText(openToAsk(_open, typed, _method)!,
            widget.client.name ?? 'this client',
            open: _open.length),
        actions: openPaymentActions(
            _isLoading ? null : (c) => _submit(choice: c)),
      );
    }
    final name = widget.client.name;
    final where = name == null || name.isEmpty
        ? "the client's payments"
        : "$name's payments";
    void dismiss() => setState(() => _failure = null);
    final actions = switch (f.result.outcome) {
      ErrorOutcome.notSent => [
          // NET-01: off while offline, back on by itself when the internet
          // returns. It never sends; the shopkeeper still taps.
          BlErrorAction('Try again',
              key: const Key('error-try-again'),
              primary: true,
              needsOnline: f.result.code == 'NET-01',
              onTap: _isLoading ? null : _retry),
        ],
      ErrorOutcome.mayHaveSaved => [
          BlErrorAction(_checking ? 'Checking' : 'Check client',
              key: const Key('error-check-client'),
              primary: true,
              onTap: _checking ? null : _checkClient),
          BlErrorAction('Try again',
              key: const Key('error-try-again'),
              onTap: _isLoading ? null : _retry),
        ],
      _ => [
          BlErrorAction('Got it',
              key: const Key('error-got-it'), primary: true, onTap: dismiss),
        ],
    };
    return BlErrorCard(
      report: f,
      online: online,
      margin: const EdgeInsets.fromLTRB(14, 12, 14, 0),
      message: plainMessage(f.result, noun: 'payment', checkWhere: where),
      keptLine: _failureKept,
      actions: [
        ...actions,
        // A checked "May have saved" can be closed once the list showed it.
        if (f.result.outcome == ErrorOutcome.mayHaveSaved &&
            _checkedOutstanding != null)
          BlErrorAction('Got it',
              key: const Key('error-got-it'), onTap: dismiss),
      ],
    );
  }

  // ─── build ────────────────────────────────────────────────────────────────

  static const _methods = [
    ('CASH', 'Cash', BlIcons.cash),
    (
      'UPI',
      'UPI',
      '<path d="M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h2v2h-2zM18 18h2v2h-2z"/>'
    ),
    ('BANK', 'Bank', BlIcons.bank),
    (
      'CHEQUE',
      'Cheque',
      '<path d="M3 7h18v10H3z"/><path d="M6 13h6M14 13l2 1.5 3-3"/>'
    ),
  ];

  static int _daysOld(String? iso) {
    final d = iso == null ? null : DateTime.tryParse(iso);
    if (d == null) return 0;
    final n = DateTime.now().difference(d).inDays;
    return n < 0 ? 0 : n;
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final name = client.name ?? 'Unnamed';
    final outstanding =
        _checkedOutstanding ?? client.outstandingBalance ?? 0.0;
    // null until the first reading: unknown leaves Try again and the slide on.
    final onlineKnown = ref.watch(syncOnlineProvider).valueOrNull;
    final online = onlineKnown ?? true;
    final failure = _failure?.result.outcome;
    final waitingForNet = _failure?.result.code == 'NET-01' && !online;
    final salesRead = ref.watch(clientSalesProvider(client.id));
    final sales = salesRead.valueOrNull ?? const <Sale>[];
    final unpaid = _unpaidInvoices(
        ref.watch(invoicesProvider).valueOrNull ?? const <Invoice>[], sales);
    // Same count and age the Clients list shows for this client.
    final aging = clientAging(sales, DateTime.now())[client.id];
    final billCount = aging?.unpaidBills ?? unpaid.length;
    final oldest = aging?.oldestDays ??
        unpaid.fold<int>(0, (m, inv) {
          final d = _daysOld(inv.invoiceDate);
          return d > m ? d : m;
        });
    final amount =
        double.tryParse(_amountController.text.replaceAll(',', '').trim()) ?? 0;
    final after = (outstanding - amount).clamp(0, double.infinity).toDouble();
    final allSelected = unpaid.isNotEmpty &&
        unpaid.every((inv) => _selectedInvoiceIds.contains(inv.id));

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Collect Payment'),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: BlEntrance.all([
                    // ── Who, and how much they owe ───────────────────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
                      child: Row(
                        children: [
                          BlTintAvatar(name, size: 44),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        Bl.tight(15, w: FontWeight.w600)),
                                const SizedBox(height: 1),
                                Text(
                                    salesRead.hasError
                                        ? 'Bills could not be read. Try again.'
                                        : billCount == 0
                                        ? 'No unpaid bills listed'
                                        : '$billCount unpaid bill${billCount == 1 ? '' : 's'} · oldest $oldest days',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Bl.inter(12.5,
                                        c: const Color(0xFF7A8088))),
                                if (billsShortNote(salesRead.valueOrNull) !=
                                    null)
                                  Text(billsShortNote(salesRead.valueOrNull)!,
                                      style:
                                          Bl.inter(11.5, c: Bl.redDeep)),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(Money.inr(outstanding.abs()),
                                  style: Bl.tight(20,
                                      w: FontWeight.w700,
                                      ls: -0.02,
                                      c: outstanding > 0.5
                                          ? Bl.redDeep
                                          : Bl.ink)),
                              Text(
                                  outstanding > 0.5
                                      ? 'owes you'
                                      : outstanding < -0.5
                                          ? 'paid in advance'
                                          : 'settled',
                                  style: Bl.inter(11.5,
                                      c: const Color(0xFF7A8088))),
                            ],
                          ),
                        ],
                      ),
                    ),

                    // ── Amount and date ──────────────────────────────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 13,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('Amount received',
                                    style: Bl.tight(13,
                                        w: FontWeight.w600,
                                        ls: 0,
                                        c: Bl.ink3)),
                                const SizedBox(height: 6),
                                Container(
                                  height: 50,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14),
                                  decoration: BoxDecoration(
                                    color: Bl.white,
                                    borderRadius: BorderRadius.circular(14),
                                    border:
                                        Border.all(color: Bl.brand, width: 2),
                                  ),
                                  child: Row(
                                    children: [
                                      Text('₹ ',
                                          style: Bl.tight(15.5,
                                              w: FontWeight.w600, ls: 0)),
                                      Expanded(
                                        child: TextField(
                                          controller: _amountController,
                                          keyboardType: const TextInputType
                                              .numberWithOptions(
                                              decimal: true),
                                          cursorColor: Bl.brand,
                                          onChanged: (_) => setState(() {}),
                                          style: Bl.tight(15.5,
                                              w: FontWeight.w600, ls: 0),
                                          decoration: InputDecoration(
                                            isCollapsed: true,
                                            filled: false,
                                            border: InputBorder.none,
                                            enabledBorder: InputBorder.none,
                                            focusedBorder: InputBorder.none,
                                            hintText: '0',
                                            hintStyle: Bl.tight(15.5,
                                                w: FontWeight.w500,
                                                ls: 0,
                                                c: const Color(0xFFA8ADB4)),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 10,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('Date',
                                    style: Bl.tight(13,
                                        w: FontWeight.w600,
                                        ls: 0,
                                        c: Bl.ink3)),
                                const SizedBox(height: 6),
                                Semantics(
                                  button: true,
                                  label: 'Date, ${_formatDate(_date)}',
                                  excludeSemantics: true,
                                  child: BlTap(
                                    onTap: _pickDate,
                                    child: Container(
                                      height: 50,
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 14),
                                      decoration: BoxDecoration(
                                          color: Bl.wellSoft,
                                          borderRadius:
                                              BorderRadius.circular(14)),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              alignment:
                                                  Alignment.centerLeft,
                                              child: Text(
                                                  _formatDate(_date),
                                                  style: Bl.tight(15.5,
                                                      w: FontWeight.w600,
                                                      ls: 0)),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          const BlIcon(
                                              '<rect x="3" y="5" width="18" height="16" rx="3"/><path d="M3 10h18M8 3v4M16 3v4"/>',
                                              size: 16,
                                              color: Color(0xFF7A8088)),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (outstanding > 0)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 1, 18, 0),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: BlTap(
                            label: 'Fill the full amount owed',
                            onTap: () => setState(() =>
                                _amountController.text =
                                    outstanding.toStringAsFixed(2)),
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 7),
                              child: Container(
                                height: 30,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFFF8EC),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                      color: const Color(0xFFF0C48A)),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text('Full ${Money.inr(outstanding)}',
                                        style: Bl.tight(12.5,
                                            w: FontWeight.w600,
                                            ls: 0,
                                            c: const Color(0xFFB86A0A))),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),

                    // ── How it was paid ──────────────────────────────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 7, 18, 0),
                      child: Row(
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
                                  child: Container(
                                    height: 64,
                                    decoration: BoxDecoration(
                                        color: _method == key
                                            ? Bl.brand
                                            : Bl.wellSoft,
                                        borderRadius:
                                            BorderRadius.circular(14)),
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        BlIcon(icon,
                                            size: 20,
                                            color: _method == key
                                                ? Bl.white
                                                : Bl.ink3),
                                        const SizedBox(height: 5),
                                        Text(label,
                                            style: Bl.tight(12.5,
                                                w: FontWeight.w600,
                                                ls: 0,
                                                c: _method == key
                                                    ? Bl.white
                                                    : Bl.ink3)),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    // ── The last failed save (always a slot, so the
                    //    entrance sequence keeps its positions) ────────────
                    _failureSlot(onlineKnown),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: BlField(
                        label: 'Notes (optional)',
                        hint: 'e.g. cheque number',
                        controller: _notesController,
                        capitalization: TextCapitalization.sentences,
                      ),
                    ),

                    // ── Which bills it pays ──────────────────────────────
                    if (unpaid.isNotEmpty) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 10, 10, 0),
                        child: Row(
                          children: [
                            Expanded(
                                child: Text('APPLY TO BILLS (OPTIONAL)',
                                    style: Bl.eyebrow)),
                            BlTap(
                              onTap: () => setState(() {
                                _selectedInvoiceIds = allSelected
                                    ? {}
                                    : unpaid.map((inv) => inv.id).toSet();
                              }),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 10),
                                child: Text(
                                    allSelected
                                        ? 'Clear all'
                                        : 'Select all',
                                    style: Bl.tight(12.5,
                                        w: FontWeight.w600,
                                        ls: 0,
                                        c: const Color(0xFFB86A0A))),
                              ),
                            ),
                          ],
                        ),
                      ),
                      for (var i = 0; i < unpaid.length; i++)
                        () {
                          final inv = unpaid[i];
                          final on = _selectedInvoiceIds.contains(inv.id);
                          final days = _daysOld(inv.invoiceDate);
                          return Semantics(
                            checked: on,
                            label:
                                '${inv.displayNumber}, ${Money.inr(inv.outstanding)}',
                            excludeSemantics: true,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => setState(() {
                                if (on) {
                                  _selectedInvoiceIds.remove(inv.id);
                                } else {
                                  _selectedInvoiceIds.add(inv.id);
                                }
                              }),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 18, vertical: 10),
                                decoration: i == unpaid.length - 1
                                    ? null
                                    : const BoxDecoration(
                                        border: Border(
                                            bottom:
                                                BorderSide(color: Bl.sep))),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 22,
                                      height: 22,
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: on ? Bl.brand : null,
                                        borderRadius:
                                            BorderRadius.circular(7),
                                        border: on
                                            ? null
                                            : Border.all(
                                                width: 1.5,
                                                color: const Color(
                                                    0xFFCFCFCF)),
                                      ),
                                      child: on
                                          ? const BlIcon(BlIcons.check,
                                              size: 13,
                                              color: Bl.white,
                                              stroke: 3)
                                          : null,
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(inv.displayNumber,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: Bl.tight(14,
                                                  w: FontWeight.w600)),
                                          const SizedBox(height: 1),
                                          Text(
                                              inv.dueDate != null
                                                  ? 'Due ${_formatDate(inv.dueDate!)}'
                                                  : 'No due date',
                                              style: Bl.inter(12,
                                                  c: const Color(
                                                      0xFF7A8088))),
                                        ],
                                      ),
                                    ),
                                    days > 60
                                        ? BlStatusPill.red('$days days')
                                        : days > 30
                                            ? BlStatusPill.yellow(
                                                '$days days')
                                            : BlStatusPill.green(
                                                '$days days'),
                                    const SizedBox(width: 10),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(
                                          minWidth: 58),
                                      child: Text(
                                          Money.inr(inv.outstanding),
                                          textAlign: TextAlign.right,
                                          style: Bl.tight(14,
                                              w: FontWeight.w600)),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }(),
                      if (_selectedInvoiceIds.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
                          child: Text(
                              'Ticked bills come to ${Money.inr(_selectedTotal(unpaid))}.',
                              style: Bl.inter(12, c: Bl.mute)),
                        ),
                    ],

                    // ── What this leaves ─────────────────────────────────
                    Container(
                      margin: const EdgeInsets.fromLTRB(18, 12, 18, 0),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFECEBE9)),
                      ),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text('Receiving now',
                                    style: Bl.inter(13,
                                        w: FontWeight.w500)),
                              ),
                              Text(Money.inr(amount),
                                  style: Bl.inter(13,
                                      w: FontWeight.w600,
                                      c: const Color(0xFF17663A))),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: Text('Still due after this',
                                    style: Bl.inter(13,
                                        w: FontWeight.w600,
                                        c: after > 0
                                            ? const Color(0xFFB86A0A)
                                            : const Color(0xFF17663A))),
                              ),
                              Text(Money.inr(after),
                                  style: Bl.inter(13,
                                      w: FontWeight.w600,
                                      c: after > 0
                                          ? const Color(0xFFB86A0A)
                                          : const Color(0xFF17663A))),
                            ],
                          ),
                          if (amount > outstanding + 0.005 && outstanding >= 0)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text('Kept as advance',
                                        style: Bl.inter(13,
                                            w: FontWeight.w500)),
                                  ),
                                  Text(Money.inr(amount - outstanding),
                                      style: Bl.inter(13,
                                          w: FontWeight.w600, c: Bl.ink)),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ]),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
              child: BlSlide(
                _isLoading
                    ? 'Recording'
                    : failure == ErrorOutcome.mayHaveSaved
                        ? 'Check first'
                        : waitingForNet
                            ? 'Waiting for internet'
                            : amount > 0
                                ? 'Slide to record ${Money.inr(amount)}'
                                : 'Enter the amount received',
                // After "May have saved" the slide is off: the card's Try
                // again asks first, so the payment is not recorded twice.
                enabled: amount > 0 &&
                    !_isLoading &&
                    failure != ErrorOutcome.mayHaveSaved &&
                    !waitingForNet,
                onConfirmed: _submit,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
