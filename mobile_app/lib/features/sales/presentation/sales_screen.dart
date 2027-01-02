import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/core/auth/feature_gate.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_control.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/returns/presentation/providers/returns_provider.dart';
import 'package:mobile_app/features/returns/presentation/sales_returns_tab.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/bill_actions.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/sales/presentation/sales_view.dart';

// This font pads a tabular '1' visibly ("₹8,1 10"), so figures stay proportional.

/// Set once the owner has pressed and held a bill: the hint above the list
/// goes for good, the way the Clients swipe hint does.
const kSalesHoldHintSeen = 'sales.holdHintSeen';

/// Board 11: one line above the bills, until the first press and hold.
class SalesHoldHint extends StatelessWidget {
  const SalesHoldHint({super.key});

  static const _infoIcon =
      '<circle cx="12" cy="12" r="8.5"/><path d="M12 11v5M12 8h.01"/>';

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
            color: const Color(0xFFF7F7F6),
            borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            const BlIcon(_infoIcon, size: 15, color: Color(0xFF6E737A)),
            const SizedBox(width: 8),
            Expanded(
              child: Text('Press and hold a bill for more actions',
                  style: Bl.inter(12,
                      w: FontWeight.w500, c: const Color(0xFF6E737A))),
            ),
          ],
        ),
      );
}

class SalesScreen extends ConsumerStatefulWidget {
  const SalesScreen({super.key});

  @override
  ConsumerState<SalesScreen> createState() => _SalesScreenState();
}

class _SalesScreenState extends ConsumerState<SalesScreen> {
  int _filterIndex = 0; // 0=All, 1=Credit, 2=Failed
  SalesPeriod _period = SalesPeriod.today;
  int _historyIndex = 0; // 0=Sales, 1=Returns
  int _limit = salesPageSize;
  final _scroll = ScrollController();

  static const _filters = ['All', 'Credit', 'Failed'];

  bool _showHoldHint = false;

  @override
  void initState() {
    super.initState();
    // The hint shows until the owner has pressed and held a bill once.
    SharedPreferences.getInstance().then((p) {
      if (mounted && !(p.getBool(kSalesHoldHintSeen) ?? false)) {
        setState(() => _showHoldHint = true);
      }
    }).catchError((_) {});
    _scroll.addListener(() {
      if (_scroll.hasClients &&
          _scroll.position.extentAfter < 400 &&
          _canLoadMore) {
        _loadMore();
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool _canLoadMore = false;

  void _holdHintDone() {
    if (!_showHoldHint) return;
    setState(() => _showHoldHint = false);
    SharedPreferences.getInstance()
        .then((p) => p.setBool(kSalesHoldHintSeen, true))
        .catchError((_) => false);
  }

  void _loadMore() {
    _canLoadMore = false;
    setState(() => _limit += salesPageSize);
  }

  ({String? from, String? to}) get _range {
    final r = periodRange(_period, shopNow());
    return (
      from: r.from == null ? null : ymd(r.from!),
      to: r.to == null ? null : ymd(r.to!),
    );
  }

  static bool _isFailed(Sale s) {
    final st = (s.paymentStatus ?? '').toUpperCase();
    return s.isVoided || st == 'FAILED' || s.syncState == 'refused';
  }

  static bool _isCredit(Sale s) {
    final st = (s.paymentStatus ?? '').toUpperCase();
    return !s.isVoided && (st == 'PENDING' || st == 'UNPAID' || st == 'PARTIAL');
  }

  @override
  Widget build(BuildContext context) {
    final tenantId = ref.watch(tenantContextProvider).valueOrNull?.tenantId;
    final returnsCount = tenantId == null
        ? null
        : ref.watch(salesReturnsProvider(tenantId)).valueOrNull?.length;

    final returnsOpen = _historyIndex == 1;
    final tabs = SalesHistoryTabs(
      index: _historyIndex,
      returnsCount: returnsCount,
      onChanged: (i) => setState(() => _historyIndex = i),
    );

    final range = _range;
    final query = (from: range.from, to: range.to, limit: _limit);
    final salesAsync = ref.watch(salesHistoryProvider(query));
    // Keep showing the previous page while the next one loads.
    final sales = salesAsync.valueOrNull;
    final serverSummary = ref.watch(salesPeriodSummaryProvider(range)).valueOrNull;

    final totals = salesTotals(sales ?? const <Sale>[], serverSummary);

    final all = sales ?? const <Sale>[];
    final shown = all.where((s) {
      if (_filterIndex == 1) return _isCredit(s) && !s.isUnsynced;
      if (_filterIndex == 2) return _isFailed(s);
      return true;
    }).toList();
    _canLoadMore = all.length >= _limit && !salesAsync.isLoading;
    if (_filterIndex != 0 && _canLoadMore && shown.length < 12) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _canLoadMore) _loadMore();
      });
    }

    final groups = groupByDay(shown, shopNow());
    final clientById = <String, String>{};
    final clients = ref.watch(clientsProvider).valueOrNull;
    if (clients != null) {
      for (final c in clients) {
        clientById[c.id] = c.name ?? '';
      }
    }

    // Flatten day headers + rows into one sliver list.
    final items = <Object>[];
    for (final g in groups) {
      items.add(g);
      items.addAll(g.sales);
    }

    return ColoredBox(
      color: Bl.white,
      child: CustomScrollView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverToBoxAdapter(
            child: OfflineSalesBanner(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 4),
            ),
          ),
          SliverPersistentHeader(
            pinned: true,
            delegate: _PinnedHeader(
              height: returnsOpen ? 152 : 194,
              child: _SummaryHeader(
                total: totals.total,
                bills: totals.bills,
                due: totals.due,
                creditBills: totals.creditBills,
                period: _period,
                onPeriod: (p) => setState(() {
                  _period = p;
                  _limit = salesPageSize;
                }),
                tabs: tabs,
                filterIndex: _filterIndex,
                filters: returnsOpen ? const [] : _filters,
                onFilter: (i) => setState(() => _filterIndex = i),
              ),
            ),
          ),
          if (returnsOpen)
            SliverToBoxAdapter(
              child: SalesReturnsTab(tenantId: tenantId, embedded: true),
            )
          else if (sales == null && salesAsync.isLoading)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child:
                    CircularProgressIndicator(color: Bl.amber, strokeWidth: 2),
              ),
            )
          else if (sales == null && salesAsync.hasError)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'Could not load sales. Check your internet and try again.',
                    textAlign: TextAlign.center,
                    style: Bl.inter(13.5, c: Bl.redDeep, h: 1.5),
                  ),
                ),
              ),
            )
          else if (items.isEmpty)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: BlEmpty(
                    icon: BlIcons.receipt, title: 'No sales in this period.'),
              ),
            )
          else ...[
            if (_showHoldHint && _mayEditSales)
              const SliverToBoxAdapter(child: SalesHoldHint()),
            SliverList.builder(
              itemCount: items.length,
              itemBuilder: (context, i) {
                final it = items[i];
                if (it is DayGroup) {
                  return BlGroupHeader(it.label,
                      trailing: Money.inr(it.total));
                }
                final sale = it as Sale;
                return _SaleRow(
                  sale: sale,
                  name: _name(sale, clientById),
                  owes: saleOwes(sale) && !sale.isUnsynced,
                  due: saleDue(sale),
                  onHeld: _holdHintDone,
                );
              },
            ),
          ],
          SliverToBoxAdapter(
              child: SizedBox(
                  height: 96 + MediaQuery.of(context).viewPadding.bottom)),
        ],
      ),
    );
  }

  bool get _mayEditSales {
    final ctx = ref.read(tenantContextProvider).valueOrNull;
    return ctx != null &&
        canEdit('sales', roles: ctx.roles, permissions: ctx.permissions);
  }

  static String _name(Sale s, Map<String, String> clientById) {
    final fromShop = s.shopId != null ? clientById[s.shopId!] : null;
    if (fromShop != null && fromShop.isNotEmpty) return fromShop;
    final n = s.customerName?.isNotEmpty == true
        ? s.customerName!
        : (s.customerInfo?['name'] as String?) ?? '';
    return n.isEmpty ? 'Walk-in' : n;
  }
}

class _PinnedHeader extends SliverPersistentHeaderDelegate {
  final double height;
  final Widget child;
  _PinnedHeader({required this.height, required this.child});

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) =>
      ColoredBox(color: Bl.white, child: child);

  @override
  bool shouldRebuild(covariant _PinnedHeader old) => true;
}

String _periodPhrase(SalesPeriod p) => switch (p) {
      SalesPeriod.today => 'Sales today',
      SalesPeriod.yesterday => 'Sales yesterday',
      SalesPeriod.week => 'Sales this week',
      SalesPeriod.month => 'Sales this month',
      SalesPeriod.all => 'All sales',
    };

class _SummaryHeader extends StatelessWidget {
  final double total, due;
  final int bills, creditBills;
  final SalesPeriod period;
  final ValueChanged<SalesPeriod> onPeriod;
  final Widget tabs;
  final int filterIndex;
  final List<String> filters;
  final ValueChanged<int> onFilter;

  const _SummaryHeader({
    required this.total,
    required this.due,
    required this.bills,
    required this.creditBills,
    required this.period,
    required this.onPeriod,
    required this.tabs,
    required this.filterIndex,
    required this.filters,
    required this.onFilter,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${_periodPhrase(period)} · $bills ${bills == 1 ? 'bill' : 'bills'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.inter(13, w: FontWeight.w500),
                    ),
                    const SizedBox(height: 6),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        Money.inr(total),
                        maxLines: 1,
                        style: Bl.tight(36,
                            w: FontWeight.w700, ls: -0.04, h: 1.05),
                      ),
                    ),
                    const SizedBox(height: 6),
                    // Line kept even when nothing is due, so the header does
                    // not change height between periods.
                    Text(
                      due > 0
                          ? '${Money.inr(due)} due · $creditBills on credit'
                          : 'Nothing due',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.inter(12.5,
                          w: FontWeight.w600,
                          c: due > 0 ? Bl.amberDeep : Bl.mute),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PopupMenuButton<SalesPeriod>(
                tooltip: 'Change period',
                position: PopupMenuPosition.under,
                color: Bl.white,
                elevation: 3,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
                onSelected: onPeriod,
                itemBuilder: (_) => [
                  for (final p in SalesPeriod.values)
                    PopupMenuItem(
                      value: p,
                      height: 44,
                      child: Text(
                        p.label,
                        style: Bl.tight(14,
                            w: p == period ? FontWeight.w700 : FontWeight.w500),
                      ),
                    ),
                ],
                child: Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                      color: Bl.well,
                      borderRadius: BorderRadius.circular(999)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(period.label,
                          style: Bl.tight(13,
                              w: FontWeight.w600,
                              ls: 0,
                              c: const Color(0xFF303030))),
                      const SizedBox(width: 5),
                      const BlIcon(BlIcons.chevronDown,
                          size: 16, color: Color(0xFF303030)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        tabs,
        if (filters.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 5, 16, 0),
            child: Row(
              children: [
                for (var i = 0; i < filters.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  BlOutlinePill(filters[i],
                      selected: filterIndex == i, onTap: () => onFilter(i)),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

/// The line under a bill that is still on this phone. Held on purpose (Send my
/// bills) it waits, in amber; refused, or owed to the network, it is red.
class UnsentBillLine extends ConsumerWidget {
  const UnsentBillLine(this.sale, {super.key});
  final Sale sale;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final held = _heldWords(ref);
    return Text(held ?? 'Not sent · tap to retry',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Bl.inter(12,
            w: FontWeight.w600, c: held == null ? Bl.red : Bl.amberDeep));
  }

  /// Null: not a held bill.
  String? _heldWords(WidgetRef ref) {
    if (sale.syncState != 'pending') return null;
    final job = ref.watch(billOnPhoneProvider(sale.id));
    final sender = ref.watch(billSenderProvider);
    // "At once" is also what the sender says before the shop's setting is read.
    final atOnce = ref.watch(shopSyncSettingsProvider).hasValue &&
        sender.mode == SendBillsMode.atOnce;
    if (job.isLoading) return SyncStrings.waitingRow;
    // The list can be older than the outbox: the outbox decides.
    switch (job.valueOrNull) {
      case BillOnPhone.sent:
        return SyncStrings.syncing; // the list is still being read again
      case BillOnPhone.refused || null:
        return null;
      case BillOnPhone.owed:
        return sender.isSending ? SyncStrings.syncing : null;
      case BillOnPhone.held:
        if (sender.isSending) return SyncStrings.syncing;
        if (atOnce) return null; // nothing holds it: it should have gone
    }
    if (ref.watch(connectivityProvider).valueOrNull == ConnectivityResult.none) {
      return '${SyncStrings.waitingRow} · ${SyncStrings.noInternet}';
    }
    final at = sender.nextSendAt;
    if (at == null) return SyncStrings.waitingRow;
    final now = ref.watch(minuteTickProvider).valueOrNull ?? DateTime.now();
    return '${SyncStrings.waitingRow} · ${SyncStrings.sendsIn(minutesUntil(at, now))}';
  }
}

class _SaleRow extends ConsumerWidget {
  final Sale sale;
  final String name;
  final bool owes;
  final double due;

  /// Called when the bill is pressed and held (the hint is then done).
  final VoidCallback? onHeld;
  const _SaleRow({
    required this.sale,
    required this.name,
    required this.owes,
    required this.due,
    this.onHeld,
  });

  void _openInvoice(BuildContext context) => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => InvoiceDetailScreen(invoice: Invoice.fromSale(sale)),
        ),
      );

  void _open(BuildContext context) =>
      sale.isUnsynced ? UnsyncedSalesSheet.show(context) : _openInvoice(context);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctx = ref.watch(tenantContextProvider).valueOrNull;
    final mayEdit = !sale.isUnsynced &&
        ctx != null &&
        canEdit('sales', roles: ctx.roles, permissions: ctx.permissions);
    // Long press: Open bill / Edit bill / Delete bill (bill_actions.dart).
    return Builder(
      builder: (anchor) => GestureDetector(
        onLongPress: !mayEdit
            ? null
            : () {
                onHeld?.call();
                openBillMenu(context, ref,
                    anchor: anchor,
                    bill: BillTarget(
                      saleId: sale.id,
                      name: Invoice.fromSale(sale).displayNumber,
                      clientId:
                          (sale.shopId ?? '').isEmpty ? null : sale.shopId,
                      clientName: (sale.shopId ?? '').isEmpty ? null : name,
                      isGstInvoice: isGstTaxInvoice(
                          saleId: sale.id, invoiceId: sale.invoiceId),
                    ),
                    onOpen: () => _openInvoice(context));
              },
        child: _row(context),
      ),
    );
  }

  Widget _row(BuildContext context) {
    final st = (sale.paymentStatus ?? '').toUpperCase();
    final voided = sale.isVoided || st == 'FAILED';
    final meta = [
      shortSaleId(sale.id),
      timeLabel(sale.createdAt),
      methodLabel(sale.paymentMethod),
    ].where((e) => e.isNotEmpty).join(' · ');

    return BlTap(
      onTap: () => _open(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BlPartyAvatar(name),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Bl.tight(14.5, w: FontWeight.w600)),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        Money.inr(sale.totalAmount ?? 0),
                        style: Bl.tight(14.5,
                                w: FontWeight.w600,
                                c: voided ? const Color(0xFF9AA0A6) : Bl.ink)
                            .copyWith(
                                decoration:
                                    voided ? TextDecoration.lineThrough : null,
                                decorationColor: const Color(0xFF9AA0A6)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 1),
                  Text(meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.inter(12, c: const Color(0xFF7A8088))),
                  if (sale.isUnsynced)
                    Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: UnsentBillLine(sale),
                    )
                  else if (voided)
                    Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Text(sale.isVoided ? 'Voided' : 'Failed',
                          style: Bl.inter(12, w: FontWeight.w600, c: Bl.red)),
                    )
                  else if (owes)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text('Due ${Money.inr(due)}',
                                style: Bl.inter(12,
                                    w: FontWeight.w600, c: Bl.amberDeep)),
                          ),
                          BlTap(
                            label: 'Collect from $name',
                            onTap: () => _openInvoice(context),
                            child: Padding(
                              padding: const EdgeInsets.only(top: 6, left: 12),
                              child: Container(
                                height: 28,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 13),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                    color: Bl.amber,
                                    borderRadius: BorderRadius.circular(999)),
                                child: Text('Collect',
                                    style: Bl.tight(12.5,
                                        w: FontWeight.w600,
                                        ls: 0,
                                        c: Bl.white)),
                              ),
                            ),
                          ),
                        ],
                      ),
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
