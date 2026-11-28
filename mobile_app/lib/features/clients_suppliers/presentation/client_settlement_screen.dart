import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_payment.dart';
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/theme/colors.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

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
  bool _isLoading = false;

  static String _todayIso() {
    final now = DateTime.now();
    return '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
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
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'May',
        'Jun',
        'Jul',
        'Aug',
        'Sep',
        'Oct',
        'Nov',
        'Dec',
      ];
      return '${d.day} ${months[d.month - 1]} ${d.year}';
    } catch (_) {
      return iso;
    }
  }

  /// Unpaid invoices PLUS part-paid/unpaid cash-type sales that were never
  /// converted to an invoice — those carry a real balance too, so the cashier
  /// must be able to see and settle them here. Synthetic rows get a `SALE:`
  /// id prefix so _submit knows to allocate onto the sale row directly.
  List<Invoice> _unpaidInvoices(List<Invoice> all, List<Sale> sales) {
    final invRows = all
        .where(
          (inv) =>
              inv.clientId == widget.client.id && inv.paymentStatus != 'PAID',
        )
        .toList();
    final invoicedSaleIds = invRows
        .map((i) => i.saleId)
        .whereType<String>()
        .toSet();

    final saleRows = sales
        .where((s) {
          if (s.shopId != widget.client.id) return false;
          final method = (s.paymentMethod ?? '').toUpperCase();
          if (method == 'CREDIT') return false;
          final st = (s.paymentStatus ?? s.status ?? '').toUpperCase();
          if (!['PARTIAL', 'UNPAID', 'PENDING'].contains(st)) return false;
          return !invoicedSaleIds.contains(s.id);
        })
        .map(
          (s) => Invoice(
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
          ),
        );

    return [...invRows, ...saleRows];
  }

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

  Future<void> _submit() async {
    final amt =
        double.tryParse(_amountController.text.replaceAll(',', '')) ?? 0;
    if (amt <= 0) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Enter a valid amount')));
      return;
    }
    setState(() => _isLoading = true);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) return;

      // ONE call, as web Collect Payment. The server spreads the money over
      // this client's unpaid bills, oldest first, and writes the receipt.
      // The phone used to let bills be ticked and then wrote invoice and sale
      // paid amounts itself, which the books must decide.
      final queued = await ref
          .read(syncServiceProvider)
          .rpcOnlineOrQueue(
            kSettleClientPayment,
            settleClientPaymentParams(
              id: 'CP-${DateTime.now().millisecondsSinceEpoch}',
              tenantId: ctx.tenantId,
              clientId: widget.client.id,
              amount: amt,
              date: _date,
              method: _method,
              notes: _notesController.text,
              recordedBy: supabase.auth.currentUser?.id,
            ),
          );

      ref.invalidate(clientPaymentsProvider);
      ref.invalidate(clientPaymentsForClientProvider(widget.client.id));
      ref.invalidate(clientsProvider);
      ref.invalidate(invoicesProvider);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(collectDoneText(Money.inr(amt), queued: queued)),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: queued ? 6 : 4),
          ),
        );
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(collectFailText(e)),
            backgroundColor: Bl.redDeep,
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 8),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // ─── build ────────────────────────────────────────────────────────────────

  static const _methods = [
    ('CASH', 'Cash', BlIcons.cash),
    (
      'UPI',
      'UPI',
      '<path d="M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h2v2h-2zM18 18h2v2h-2z"/>',
    ),
    ('BANK', 'Bank', BlIcons.bank),
    (
      'CHEQUE',
      'Cheque',
      '<path d="M3 7h18v10H3z"/><path d="M6 13h6M14 13l2 1.5 3-3"/>',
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
    final outstanding = client.outstandingBalance ?? 0.0;
    final sales = ref.watch(recentSalesProvider).valueOrNull ?? const <Sale>[];
    final unpaid = _unpaidInvoices(
      ref.watch(invoicesProvider).valueOrNull ?? const <Invoice>[],
      sales,
    );
    // Same count and age the Clients list shows for this client.
    final aging = clientAging(sales, DateTime.now())[client.id];
    final billCount = aging?.unpaidBills ?? unpaid.length;
    final oldest =
        aging?.oldestDays ??
        unpaid.fold<int>(0, (m, inv) {
          final d = _daysOld(inv.invoiceDate);
          return d > m ? d : m;
        });
    final amount =
        double.tryParse(_amountController.text.replaceAll(',', '').trim()) ?? 0;
    final after = (outstanding - amount).clamp(0, double.infinity).toDouble();
    // Oldest first: the order the server pays them in.
    unpaid.sort((a, b) => (a.invoiceDate ?? '').compareTo(b.invoiceDate ?? ''));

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
                                Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Bl.tight(15, w: FontWeight.w600),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  billCount == 0
                                      ? 'No unpaid bills listed'
                                      : '$billCount unpaid bill${billCount == 1 ? '' : 's'} · oldest $oldest days',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Bl.inter(
                                    12.5,
                                    c: const Color(0xFF7A8088),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                Money.inr(outstanding.abs()),
                                style: Bl.tight(
                                  20,
                                  w: FontWeight.w700,
                                  ls: -0.02,
                                  c: outstanding > 0.5 ? Bl.redDeep : Bl.ink,
                                ),
                              ),
                              Text(
                                outstanding > 0.5
                                    ? 'owes you'
                                    : outstanding < -0.5
                                    ? 'paid in advance'
                                    : 'settled',
                                style: Bl.inter(
                                  11.5,
                                  c: const Color(0xFF7A8088),
                                ),
                              ),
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
                                Text(
                                  'Amount received',
                                  style: Bl.tight(
                                    13,
                                    w: FontWeight.w600,
                                    ls: 0,
                                    c: Bl.ink3,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Container(
                                  height: 50,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Bl.white,
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: Bl.brand,
                                      width: 2,
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Text(
                                        '₹ ',
                                        style: Bl.tight(
                                          15.5,
                                          w: FontWeight.w600,
                                          ls: 0,
                                        ),
                                      ),
                                      Expanded(
                                        child: TextField(
                                          controller: _amountController,
                                          keyboardType:
                                              const TextInputType.numberWithOptions(
                                                decimal: true,
                                              ),
                                          cursorColor: Bl.brand,
                                          onChanged: (_) => setState(() {}),
                                          style: Bl.tight(
                                            15.5,
                                            w: FontWeight.w600,
                                            ls: 0,
                                          ),
                                          decoration: InputDecoration(
                                            isCollapsed: true,
                                            filled: false,
                                            border: InputBorder.none,
                                            enabledBorder: InputBorder.none,
                                            focusedBorder: InputBorder.none,
                                            hintText: '0',
                                            hintStyle: Bl.tight(
                                              15.5,
                                              w: FontWeight.w500,
                                              ls: 0,
                                              c: const Color(0xFFA8ADB4),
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
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 10,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Date',
                                  style: Bl.tight(
                                    13,
                                    w: FontWeight.w600,
                                    ls: 0,
                                    c: Bl.ink3,
                                  ),
                                ),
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
                                        horizontal: 14,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Bl.wellSoft,
                                        borderRadius: BorderRadius.circular(14),
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              alignment: Alignment.centerLeft,
                                              child: Text(
                                                _formatDate(_date),
                                                style: Bl.tight(
                                                  15.5,
                                                  w: FontWeight.w600,
                                                  ls: 0,
                                                ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          const BlIcon(
                                            '<rect x="3" y="5" width="18" height="16" rx="3"/><path d="M3 10h18M8 3v4M16 3v4"/>',
                                            size: 16,
                                            color: Color(0xFF7A8088),
                                          ),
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
                            onTap: () => setState(
                              () => _amountController.text = outstanding
                                  .toStringAsFixed(2),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 7),
                              child: Container(
                                height: 30,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFFF8EC),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: const Color(0xFFF0C48A),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      'Full ${Money.inr(outstanding)}',
                                      style: Bl.tight(
                                        12.5,
                                        w: FontWeight.w600,
                                        ls: 0,
                                        c: const Color(0xFFB86A0A),
                                      ),
                                    ),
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
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        BlIcon(
                                          icon,
                                          size: 20,
                                          color: _method == key
                                              ? Bl.white
                                              : Bl.ink3,
                                        ),
                                        const SizedBox(height: 5),
                                        Text(
                                          label,
                                          style: Bl.tight(
                                            12.5,
                                            w: FontWeight.w600,
                                            ls: 0,
                                            c: _method == key
                                                ? Bl.white
                                                : Bl.ink3,
                                          ),
                                        ),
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
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('UNPAID BILLS', style: Bl.eyebrow),
                            const SizedBox(height: 4),
                            Padding(
                              padding: const EdgeInsets.only(
                                right: 8,
                                bottom: 4,
                              ),
                              child: Text(
                                kOldestBillsFirst,
                                style: Bl.inter(12.5, c: Bl.body),
                              ),
                            ),
                          ],
                        ),
                      ),
                      for (var i = 0; i < unpaid.length; i++)
                        () {
                          final inv = unpaid[i];
                          final days = _daysOld(inv.invoiceDate);
                          return Semantics(
                            label:
                                '${inv.displayNumber}, ${Money.inr(inv.outstanding)}',
                            excludeSemantics: true,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                                vertical: 10,
                              ),
                              decoration: i == unpaid.length - 1
                                  ? null
                                  : const BoxDecoration(
                                      border: Border(
                                        bottom: BorderSide(color: Bl.sep),
                                      ),
                                    ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          inv.displayNumber,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Bl.tight(
                                            14,
                                            w: FontWeight.w600,
                                          ),
                                        ),
                                        const SizedBox(height: 1),
                                        Text(
                                          inv.dueDate != null
                                              ? 'Due ${_formatDate(inv.dueDate!)}'
                                              : 'No due date',
                                          style: Bl.inter(
                                            12,
                                            c: const Color(0xFF7A8088),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  days > 60
                                      ? BlStatusPill.red('$days days')
                                      : days > 30
                                      ? BlStatusPill.yellow('$days days')
                                      : BlStatusPill.green('$days days'),
                                  const SizedBox(width: 10),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      minWidth: 58,
                                    ),
                                    child: Text(
                                      Money.inr(inv.outstanding),
                                      textAlign: TextAlign.right,
                                      style: Bl.tight(14, w: FontWeight.w600),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }(),
                    ],

                    // ── What this leaves ─────────────────────────────────
                    Container(
                      margin: const EdgeInsets.fromLTRB(18, 12, 18, 0),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFECEBE9)),
                      ),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Receiving now',
                                  style: Bl.inter(13, w: FontWeight.w500),
                                ),
                              ),
                              Text(
                                Money.inr(amount),
                                style: Bl.inter(
                                  13,
                                  w: FontWeight.w600,
                                  c: const Color(0xFF17663A),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Still due after this',
                                  style: Bl.inter(
                                    13,
                                    w: FontWeight.w600,
                                    c: after > 0
                                        ? const Color(0xFFB86A0A)
                                        : const Color(0xFF17663A),
                                  ),
                                ),
                              ),
                              Text(
                                Money.inr(after),
                                style: Bl.inter(
                                  13,
                                  w: FontWeight.w600,
                                  c: after > 0
                                      ? const Color(0xFFB86A0A)
                                      : const Color(0xFF17663A),
                                ),
                              ),
                            ],
                          ),
                          if (amount > outstanding + 0.005 && outstanding >= 0)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      'Kept as advance',
                                      style: Bl.inter(13, w: FontWeight.w500),
                                    ),
                                  ),
                                  Text(
                                    Money.inr(amount - outstanding),
                                    style: Bl.inter(
                                      13,
                                      w: FontWeight.w600,
                                      c: Bl.ink,
                                    ),
                                  ),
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
                    : amount > 0
                    ? 'Slide to record ${Money.inr(amount)}'
                    : 'Enter the amount received',
                enabled: amount > 0 && !_isLoading,
                onConfirmed: _submit,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
