// Till bills on the phone: boards P1 to P4 of
// rust-desktop-plan/till-attention-screens.html.
//
//   P1  the entry: a red card on Sales while a till bill is refused, a quiet
//       grey line when only flagged (TillBillsCard), and "Till bills" with
//       its count in the drawer (TillBillsDrawerEntry)
//   P2  the list (TillBillsScreen)
//   P3  one refused bill, full screen (TillRefusedScreen)
//   P4  one flagged bill or shift, a bottom sheet over the list
//
// Reads need the internet; offline, the last list loaded this session stays
// on screen, read-only. The two writes (Set aside, Mark as seen) go straight
// to the server, never through the offline send queue. "Add stock", "Correct
// stock", "Collect payment" and "Open bill" only open existing screens
// (TillBillsNav); nothing here touches stock, money or a sale. There is
// deliberately no "make this sale here instead": the till would later send
// the same bill and book it twice.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_settlement_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/inventory/presentation/inventory_screen.dart'
    show showProductDetailSheet;
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/data/till_bills.dart';
import 'package:mobile_app/features/sales/presentation/providers/till_bills_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

const _noWifi =
    '<path d="M2 8.5a15 15 0 0120 0M5 12a10 10 0 0114 0M8.5 15.5a5 5 0 017 0"/><path d="M12 19h.01"/><path d="M3 3l18 18"/>';
const _warnIcon =
    '<path d="M10.3 3.9L1.8 18a2 2 0 001.7 3h17a2 2 0 001.7-3L13.7 3.9a2 2 0 00-3.4 0z"/><path d="M12 9v4M12 17h.01"/>';
const _monitor = '<rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/>';

const _badText = Color(0xFF7F1D1D);
const _goodText = Color(0xFF14532D);
const _amberText = Color(0xFF6B3F06);

const kSetAsideNeedsInternet = 'Setting a bill aside needs the internet. Nothing was sent.';
const kMarkSeenNeedsInternet = 'Marking as seen needs the internet. Nothing was sent.';

// ── navigation ─────────────────────────────────────────────────────────────

/// Where the buttons go. Tests hand in a fake.
class TillBillsNav {
  const TillBillsNav();

  /// "Add stock": the phone has no new purchase that opens with an item on
  /// its first line, so this opens the product's own sheet, where Adjust
  /// stock is. The same sheet serves "Correct stock".
  Future<void> addStock(BuildContext context, WidgetRef ref, String productId) =>
      _openProduct(context, ref, productId);

  Future<void> correctStock(BuildContext context, WidgetRef ref, String productId) =>
      _openProduct(context, ref, productId);

  Future<void> _openProduct(BuildContext context, WidgetRef ref, String productId) async {
    try {
      final products = await ref.read(productsProvider.future);
      final p = products.where((x) => x.id == productId).firstOrNull;
      if (!context.mounted) return;
      if (p == null) {
        _say(context, 'This item is not on this phone yet. Open Inventory and search for it.');
        return;
      }
      await showProductDetailSheet(context, p);
    } catch (e) {
      debugPrint('[till] open product failed: $e');
      if (context.mounted) _say(context, 'Could not open the item: $e');
    }
  }

  /// "Collect payment": the client's Settle screen.
  Future<void> collect(BuildContext context, WidgetRef ref, String clientId) async {
    try {
      final clients = await ref.read(clientsProvider.future);
      final c = clients.where((x) => x.id == clientId).firstOrNull;
      if (!context.mounted) return;
      if (c == null) {
        _say(context, 'This customer is not on this phone yet. Open Clients and search for them.');
        return;
      }
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => ClientSettlementScreen(client: c)));
    } catch (e) {
      debugPrint('[till] open client failed: $e');
      if (context.mounted) _say(context, 'Could not open the customer: $e');
    }
  }

  /// "Open bill": the booked bill, read from the server, on the bill screen.
  Future<void> openBill(BuildContext context, WidgetRef ref, String saleId) async {
    final ctx = ref.read(tenantContextProvider).valueOrNull;
    if (ctx == null) return;
    try {
      final row = await ref.read(tillBillsApiProvider).saleRow(ctx.tenantId, saleId);
      if (!context.mounted) return;
      if (row == null) {
        _say(context, 'This bill is not on the server any more. It may have been deleted.');
        return;
      }
      final sale = Sale.fromJson(row);
      await Navigator.push(context,
          MaterialPageRoute(builder: (_) => InvoiceDetailScreen(invoice: Invoice.fromSale(sale))));
    } catch (e) {
      debugPrint('[till] open bill failed: $e');
      if (context.mounted) {
        _say(context, 'Could not open the bill. Opening it needs the internet.');
      }
    }
  }
}

final tillBillsNavProvider = Provider<TillBillsNav>((ref) => const TillBillsNav());

void _say(BuildContext context, String text) => ScaffoldMessenger.maybeOf(context)
  ?..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text)));

Future<void> openTillBills(BuildContext context) => Navigator.push(
    context, MaterialPageRoute(builder: (_) => const TillBillsScreen()));

// ── P1: the entry points ───────────────────────────────────────────────────

/// On Sales: the red card while a till bill is refused, the grey line when
/// only flagged, nothing otherwise (and nothing for a shop with no till or a
/// login that may not review).
class TillBillsCard extends ConsumerWidget {
  const TillBillsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(tillSummaryProvider).data;
    if (showsRefusedBanner(s)) {
      final title = refusedCardTitle(s!);
      final sub = refusedCardSub(s);
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
        child: BlTap(
          label: '$title. $sub. Open till bills',
          onTap: () => openTillBills(context),
          child: Container(
            key: const Key('till-refused-card'),
            padding: const EdgeInsets.fromLTRB(13, 12, 13, 12),
            decoration: BoxDecoration(
              color: const Color(0xFFFFF7F7),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFFF5C2C2)),
            ),
            child: Row(children: [
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: const BoxDecoration(color: Bl.redSoft, shape: BoxShape.circle),
                child: const BlIcon(_warnIcon, size: 17, color: Bl.redDeep),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: Bl.tight(14.5, w: FontWeight.w600, c: Bl.redDeep)),
                  Text(sub, style: Bl.inter(12.5, c: _badText, h: 1.35)),
                ]),
              ),
              const BlIcon(BlIcons.chevronRight, size: 17, color: Bl.redDeep),
            ]),
          ),
        ),
      );
    }
    if (showsFlaggedLine(s)) {
      final text = flaggedLineText(s!);
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
        child: BlTap(
          label: '$text. Open till bills',
          onTap: () => openTillBills(context),
          child: Container(
            key: const Key('till-flagged-line'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration:
                BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              const BlIcon(_monitor, size: 15, color: Bl.body),
              const SizedBox(width: 8),
              Expanded(
                child: Text(text, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.body)),
              ),
              const BlIcon(BlIcons.chevronRight, size: 15, color: Bl.body),
            ]),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}

/// The drawer row "Till bills" with its count: red while refused, amber when
/// only flagged. Shown only for a shop with a till and a login that may
/// review.
class TillBillsDrawerEntry extends ConsumerWidget {
  /// Closes the drawer before the screen opens.
  final VoidCallback? beforeOpen;
  const TillBillsDrawerEntry({super.key, this.beforeOpen});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(tillSummaryProvider).data;
    if (s == null || !s.hasTill) return const SizedBox.shrink();
    final badge = tillMenuBadge(s);
    final nav = Navigator.of(context);
    return BlTap(
      label: badge == null ? 'Till bills' : 'Till bills, ${badge.label} to check',
      onTap: () {
        beforeOpen?.call();
        nav.push(MaterialPageRoute(builder: (_) => const TillBillsScreen()));
      },
      child: Container(
        key: const Key('till-drawer-entry'),
        height: 44,
        margin: const EdgeInsets.symmetric(horizontal: 10),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(children: [
          const BlIconTile(_monitor, size: 30, bg: Bl.wellSoft, fg: Bl.ink3),
          const SizedBox(width: 12),
          Expanded(
            child: Text('Till bills',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Bl.tight(14.5, w: FontWeight.w600)),
          ),
          if (badge != null)
            Container(
              key: Key('till-drawer-badge-${badge.tone.name}'),
              constraints: const BoxConstraints(minWidth: 22),
              height: 20,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: badge.tone == TillTone.bad ? Bl.redDeep : Bl.amber,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(badge.label,
                  style: Bl.tight(11.5, w: FontWeight.w700, ls: 0, c: Bl.white)),
            ),
        ]),
      ),
    );
  }
}

// ── small shared pieces ────────────────────────────────────────────────────

enum _BoxTone { bad, good, warn, info, grey }

class _Box extends StatelessWidget {
  final _BoxTone tone;
  final String? head;
  final String body;
  final Key? boxKey;
  const _Box(this.tone, {this.head, required this.body, this.boxKey});

  @override
  Widget build(BuildContext context) {
    final (Color bg, Color? border, Color headC, Color bodyC) = switch (tone) {
      _BoxTone.bad => (const Color(0xFFFFF7F7), const Color(0xFFF5C2C2), Bl.redDeep, _badText),
      _BoxTone.good => (Bl.greenSoft, null, Bl.green, _goodText),
      _BoxTone.warn => (Bl.amberSoft, null, Bl.amberDeep, _amberText),
      _BoxTone.info => (Bl.blueSoft, null, const Color(0xFF1E40AF), const Color(0xFF1E3A8A)),
      _BoxTone.grey => (Bl.tile, null, Bl.ink, Bl.ink2),
    };
    return Semantics(
      container: true,
      liveRegion: tone == _BoxTone.warn,
      child: Container(
        key: boxKey,
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(13, 12, 13, 12),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(16),
          border: border == null ? null : Border.all(color: border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (head != null) ...[
            Text(head!, style: Bl.tight(14.5, w: FontWeight.w600, c: headC)),
            const SizedBox(height: 2),
          ],
          Text(body, style: Bl.inter(13, w: FontWeight.w500, c: bodyC, h: 1.42)),
        ]),
      ),
    );
  }
}

class _Eyebrow extends StatelessWidget {
  final String text;
  const _Eyebrow(this.text);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 6),
        child: Text(text.toUpperCase(), style: Bl.eyebrow),
      );
}

/// Label / value row (`.pkv`).
class _Kv extends StatelessWidget {
  final String label;
  final String value;
  final bool strong;
  final Color? color;
  const _Kv(this.label, this.value, {this.strong = false, this.color});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(vertical: 7),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Bl.sep))),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: Text(label, style: Bl.inter(13, c: Bl.body))),
          const SizedBox(width: 12),
          Flexible(
            child: Text(value,
                textAlign: TextAlign.right,
                style: strong
                    ? Bl.tight(13.5, w: FontWeight.w700, c: color ?? Bl.ink)
                    : Bl.tight(13.5, w: FontWeight.w600, c: color ?? Bl.ink2)),
          ),
        ]),
      );
}

class _Steps extends StatelessWidget {
  final List<String> steps;
  const _Steps(this.steps);
  @override
  Widget build(BuildContext context) => Column(children: [
        for (var i = 0; i < steps.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                  width: 20,
                  child: Text('${i + 1}.', style: Bl.tight(13, w: FontWeight.w700, c: Bl.ink2))),
              Expanded(child: Text(steps[i], style: Bl.inter(13, c: Bl.ink2, h: 1.45))),
            ]),
          ),
      ]);
}

class _Code extends StatelessWidget {
  final TillItem item;
  final String? extra;
  final bool center;
  const _Code(this.item, {this.extra, this.center = false});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Text(
          [
            '${item['code'] ?? item['kind'] ?? ''}',
            ?extra,
            'ref ${supportRef(item['id'])}',
          ].where((s) => s.isNotEmpty).join(' · '),
          key: const Key('till-code'),
          textAlign: center ? TextAlign.center : TextAlign.start,
          style: Bl.tight(11.5, w: FontWeight.w500, ls: 0, c: Bl.mute),
        ),
      );
}

double _n(Object? v) => v is num ? v.toDouble() : (double.tryParse('${v ?? ''}') ?? 0);

Map<String, dynamic> _m(Object? v) =>
    v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};

List<Map<String, dynamic>> _l(Object? v) => v is List
    ? v.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
    : const [];

String _tillName(String? p) => p == null ? 'the till' : 'Counter ${p.replaceFirst(RegExp('^[A-Z]'), '')} ($p)';

bool _madeOffline(TillItem item, TillLookups lk) =>
    _m(item['payload'])['offline'] == true ||
    _m(item['detail'])['offline'] == true ||
    (item['sale_id'] != null && lk.tillSales['${item['sale_id']}']?['offline'] == true);

String _subtitle(TillItem item, TillLookups lk, Map<String, String> dp, DateTime now) {
  final till = tillOf(item, dp);
  return [
    if (till != null) _tillName(till),
    ?cashierOf(item, lk),
    whenLabel(whenOf(item, lk), now),
    if (_madeOffline(item, lk)) 'made offline',
  ].where((s) => s.isNotEmpty).join(' · ');
}

/// The write's answer, under the buttons. An unclear one offers a re-read.
class _WriteError extends StatelessWidget {
  final TillWriteResult result;
  final VoidCallback? onCheckAgain;
  final bool checking;
  const _WriteError(this.result, {this.onCheckAgain, this.checking = false});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _Box(
            result.outcome == TillWriteOutcome.offline ? _BoxTone.grey : _BoxTone.warn,
            body: result.text ?? '',
            boxKey: const Key('till-write-error'),
          ),
          if (result.outcome == TillWriteOutcome.unconfirmed && onCheckAgain != null) ...[
            const SizedBox(height: 8),
            BlButton('Check again',
                key: const Key('till-check-again'),
                kind: BlButtonKind.soft,
                height: 40,
                fontSize: 14,
                loading: checking,
                onTap: onCheckAgain),
          ],
        ]),
      );
}

/// Re-reads the open list (and the dealt-with one if it was shown). Answers
/// whether [id] is still open, or null when the re-read failed.
Future<bool?> _recheck(WidgetRef ref, String id) async {
  final open = ref.read(tillListProvider(false).notifier);
  await open.load();
  if (ref.exists(tillListProvider(true))) ref.read(tillListProvider(true).notifier).load();
  final s = ref.read(tillListProvider(false));
  if (s.error != null || s.offline) return null;
  return s.items.any((i) => i['id'] == id && i['status'] == 'OPEN');
}

const kWentThrough = 'It went through. This bill is now dealt with.';

// ── P2: the list ───────────────────────────────────────────────────────────

class TillBillsScreen extends ConsumerStatefulWidget {
  /// Fixed in tests; null = the clock.
  final DateTime? now;
  const TillBillsScreen({super.key, this.now});

  @override
  ConsumerState<TillBillsScreen> createState() => _TillBillsScreenState();
}

class _TillBillsScreenState extends ConsumerState<TillBillsScreen> {
  TillFilter _filter = TillFilter.open;

  bool get _done => _filter == TillFilter.done;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(tillListProvider(false).notifier).load();
    });
  }

  void _setFilter(TillFilter f) {
    setState(() => _filter = f);
    if (f == TillFilter.done) ref.read(tillListProvider(true).notifier).load();
  }

  Future<void> _refresh() => ref.read(tillListProvider(_done).notifier).load();

  Future<void> _open(TillItem item, TillListState s) async {
    final dp = devicePrefixes(s.items);
    final now = widget.now ?? DateTime.now();
    String? said;
    if (isRefused(item)) {
      said = await Navigator.push<String>(
          context,
          MaterialPageRoute(
              builder: (_) => TillRefusedScreen(
                  item: item, lookups: s.lookups, devicePrefix: dp, readOnly: s.readOnly, now: now)));
    } else {
      said = await showBlSheet<String>(
          context: context,
          builder: (_) => TillFlaggedSheet(
              item: item, lookups: s.lookups, devicePrefix: dp, readOnly: s.readOnly, now: now));
    }
    if (said != null && mounted) _say(context, said);
  }

  @override
  Widget build(BuildContext context) {
    final who = ref.watch(tillReviewerProvider);
    final now = widget.now ?? DateTime.now();
    final open = ref.watch(tillListProvider(false));
    final s = _done ? ref.watch(tillListProvider(true)) : open;
    final top = MediaQuery.of(context).padding.top;

    final header = Padding(
      padding: EdgeInsets.fromLTRB(6, top + 4, 16, 0),
      child: Row(children: [
        BlRoundButton(BlIcons.back, label: 'Back', onTap: () => Navigator.of(context).maybePop()),
        const SizedBox(width: 2),
        Expanded(
          child: Semantics(
            header: true,
            child: Text('Till bills', style: Bl.tight(22, w: FontWeight.w700, ls: -0.02)),
          ),
        ),
      ]),
    );

    if (!who.allowed) {
      return Scaffold(
        backgroundColor: Bl.white,
        body: Column(children: [
          header,
          const Expanded(
            child: Center(
              child: BlEmpty(
                key: Key('till-no-access'),
                icon: BlIcons.lock,
                title: 'Till bills are for the owner',
                message:
                    'Only the owner, or a login allowed to edit sales, can see bills from the desktop tills.',
              ),
            ),
          ),
        ]),
      );
    }

    final dp = devicePrefixes(s.items);
    final shown = filterItems(s.items, filter: _filter, devicePrefix: dp);
    final groups = _done
        ? (shown.isEmpty ? <TillGroup>[] : [TillGroup('done', '', shown)])
        : groupItems(shown);
    final openN = open.openCount, refusedN = open.refusedOpen;
    String pill(String label, int? n) => n == null ? label : '$label $n';

    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
        child: Text('Refused bills are not in your books until the till sends them again.',
            style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
      ),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 5, 16, 0),
        child: Row(children: [
          BlOutlinePill(pill('All', openN),
              selected: _filter == TillFilter.open, onTap: () => _setFilter(TillFilter.open)),
          const SizedBox(width: 6),
          BlOutlinePill(pill('Refused', refusedN),
              selected: _filter == TillFilter.refused,
              onTap: () => _setFilter(TillFilter.refused)),
          const SizedBox(width: 6),
          BlOutlinePill(
              pill('Flagged', openN == null || refusedN == null ? null : openN - refusedN),
              selected: _filter == TillFilter.flagged,
              onTap: () => _setFilter(TillFilter.flagged)),
          const SizedBox(width: 6),
          BlOutlinePill('Dealt with',
              selected: _filter == TillFilter.done, onTap: () => _setFilter(TillFilter.done)),
        ]),
      ),
    ];

    if (s.offline) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: _OfflineLine(
          text: s.everLoaded
              ? 'No internet. This is the list as loaded at ${clockTime(s.loadedAt!)}. Set aside and Mark as seen need the internet.'
              : 'No internet. Till bills need the internet. Connect, then pull down to load them.',
        ),
      ));
    } else if (s.error != null) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _Box(_BoxTone.warn,
              boxKey: const Key('till-read-error'),
              body: 'Could not read till bills. ${_readErrorText(s.error!)}'
                  '${s.everLoaded ? ' This is the list as loaded at ${clockTime(s.loadedAt!)}.' : ''}'),
          const SizedBox(height: 8),
          BlButton('Try again',
              key: const Key('till-try-again'),
              kind: BlButtonKind.soft,
              height: 40,
              fontSize: 14,
              loading: s.loading,
              onTap: _refresh),
        ]),
      ));
    }

    if (s.loading && !s.everLoaded) {
      children.add(const Padding(
        padding: EdgeInsets.only(top: 60),
        child: Center(
          key: Key('till-loading'),
          child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2),
        ),
      ));
    } else if (s.everLoaded && groups.isEmpty) {
      children.add(_empty());
    } else {
      for (final g in groups) {
        if (g.label.isNotEmpty) {
          children.add(_GroupHead(g.label, '${g.items.length}', bad: g.key == 'refused'));
        } else {
          children.add(const SizedBox(height: 8));
        }
        for (final it in g.items) {
          children.add(_TillRow(
              item: it,
              lookups: s.lookups,
              devicePrefix: dp,
              done: _done,
              now: now,
              onTap: () => _open(it, s)));
        }
      }
    }
    children.add(SizedBox(height: 40 + MediaQuery.of(context).viewPadding.bottom));

    return Scaffold(
      backgroundColor: Bl.white,
      body: Column(children: [
        header,
        Expanded(
          child: RefreshIndicator(
            color: Bl.amber,
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: EdgeInsets.zero,
              children: children,
            ),
          ),
        ),
      ]),
    );
  }

  Widget _empty() {
    if (_done) {
      return const BlEmpty(
          key: Key('till-empty'),
          icon: BlIcons.check,
          title: 'Nothing dealt with yet',
          message: 'Bills you set aside or mark as seen will be listed here.');
    }
    if (_filter == TillFilter.open) {
      return const BlEmpty(
          key: Key('till-empty'),
          icon: BlIcons.check,
          title: 'Nothing needs attention',
          message: 'Every bill your tills have sent is in your books.');
    }
    return BlEmpty(
        key: const Key('till-empty'),
        icon: BlIcons.check,
        title: _filter == TillFilter.refused ? 'No refused bills' : 'No flagged bills');
  }
}

String _readErrorText(Object e) {
  if (e is PostgrestException && classifyFailure(e) != FailureKind.transport) {
    return 'The server said: ${e.message}';
  }
  return 'No answer from the server. Check the internet and try again.';
}

class _OfflineLine extends StatelessWidget {
  final String text;
  const _OfflineLine({required this.text});
  @override
  Widget build(BuildContext context) => Container(
        key: const Key('till-offline'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(12)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: BlIcon(_noWifi, size: 15, color: Bl.body),
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.body, h: 1.4))),
        ]),
      );
}

class _GroupHead extends StatelessWidget {
  final String label;
  final String count;
  final bool bad;
  const _GroupHead(this.label, this.count, {this.bad = false});
  @override
  Widget build(BuildContext context) {
    final style = bad ? Bl.eyebrow.copyWith(color: Bl.redDeep) : Bl.eyebrow;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Row(children: [
        Expanded(child: Text(label.toUpperCase(), style: style)),
        Text(count, style: style),
      ]),
    );
  }
}

class _TillRow extends StatelessWidget {
  final TillItem item;
  final TillLookups lookups;
  final Map<String, String> devicePrefix;
  final bool done;
  final DateTime now;
  final VoidCallback onTap;
  const _TillRow({
    required this.item,
    required this.lookups,
    required this.devicePrefix,
    required this.done,
    required this.now,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final refused = isRefused(item);
    final what = describeItem(item, lookups);
    final d = _m(item['detail']);
    final rounding = item['kind'] == 'TOTAL_DIFFERS' && _n(d['difference']).abs() <= 0.02;

    // Amount: a shift shows its cash difference signed (board P2).
    String? amount = amountOf(item, lookups);
    String? line3;
    Color line3c = Bl.amberDeep;
    if (item['kind'] == 'SHIFT_DIFFERENCE') {
      final cash = shiftLine(d, 'CASH');
      if (cash != null && cash.difference != 0) {
        amount = '${cash.difference < 0 ? '−' : '+'}${tillMoney(cash.difference.abs())}';
        line3 = cash.difference < 0 ? 'Cash short' : 'Cash over';
      } else {
        line3 = what.sub;
      }
      if (d['provisional'] == true) line3 = [?line3, 'Not final yet'].join(' · ');
    } else if (refused) {
      line3 = 'Refused · ${waitingLabel(item['first_at'], now)}';
      line3c = Bl.redDeep;
    } else if (rounding) {
      line3 = 'Rounding · nothing to do';
      line3c = Bl.body;
    } else {
      line3 = what.sub;
    }
    if (done) {
      line3 = [
        dealtWithLabel(item),
        if (item['resolved_at'] != null) shortDateTime(item['resolved_at']),
      ].join(' · ');
      line3c = Bl.body;
    }

    final (Color tileBg, Color tileFg) = done
        ? (Bl.well, Bl.ink2)
        : refused
            ? (Bl.redSoft, Bl.redDeep)
            : rounding
                ? (Bl.well, Bl.ink2)
                : (Bl.amberSoft, Bl.amberDeep);
    final till = tillOf(item, devicePrefix);
    final meta = [
      billShortNo(item),
      whenShort(whenOf(item, lookups), now),
      ?cashierOf(item, lookups),
    ].where((s) => s.isNotEmpty).join(' · ');

    return BlTap(
      label: '${what.title}. $meta. ${line3 ?? ''}',
      onTap: onTap,
      child: Padding(
        key: const Key('till-row'),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: tileBg, shape: BoxShape.circle),
            child: till == null
                ? BlIcon(_monitor, size: 16, color: tileFg)
                : Text(till, style: Bl.tight(12, w: FontWeight.w700, ls: 0, c: tileFg)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Text(what.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.tight(14.5, w: FontWeight.w600)),
                ),
                if (amount != null) ...[
                  const SizedBox(width: 8),
                  Text(amount, style: Bl.tight(14.5, w: FontWeight.w600)),
                ],
              ]),
              const SizedBox(height: 1),
              Text(meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Bl.inter(12, c: const Color(0xFF7A8088))),
              if (line3 != null && line3.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(line3,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.inter(12, w: FontWeight.w600, c: line3c)),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}

// ── the Set aside ask ──────────────────────────────────────────────────────

/// Asks once: the optional note and a slide. Pops with the write's result
/// (null when kept).
class _SetAsideSheet extends ConsumerStatefulWidget {
  final TillItem item;
  final TextEditingController note;
  const _SetAsideSheet({required this.item, required this.note});
  @override
  ConsumerState<_SetAsideSheet> createState() => _SetAsideSheetState();
}

class _SetAsideSheetState extends ConsumerState<_SetAsideSheet> {
  bool _busy = false;

  Future<void> _run() async {
    setState(() => _busy = true);
    final r = await resolveTillBill(ref.read(tillBillsApiProvider), '${widget.item['id']}',
        note: widget.note.text, needsInternet: kSetAsideNeedsInternet);
    if (mounted) Navigator.of(context).pop(r);
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_busy,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const BlSheetTitle('Set this bill aside?'),
            const SizedBox(height: 8),
            Text('This bill stays out of your books. The till keeps it in Waiting bills.',
                style: Bl.inter(13.5, c: Bl.body, h: 1.45)),
            const SizedBox(height: 14),
            BlField(
              key: const Key('till-note'),
              label: 'Note for set aside (optional)',
              hint: 'Why it is set aside',
              controller: widget.note,
              capitalization: TextCapitalization.sentences,
            ),
            const SizedBox(height: 16),
            BlSlide('Slide to set aside', key: const Key('till-slide'), onConfirmed: _run),
            const SizedBox(height: 8),
            BlButton('Keep it',
                kind: BlButtonKind.soft,
                onTap: _busy ? null : () => Navigator.of(context).pop()),
          ],
        ),
      );
}

// ── P3: one refused bill ───────────────────────────────────────────────────

class TillRefusedScreen extends ConsumerStatefulWidget {
  final TillItem item;
  final TillLookups lookups;
  final Map<String, String> devicePrefix;

  /// The list is the last loaded copy (offline or a failed re-read).
  final bool readOnly;
  final DateTime now;
  const TillRefusedScreen({
    super.key,
    required this.item,
    required this.lookups,
    required this.devicePrefix,
    required this.now,
    this.readOnly = false,
  });

  @override
  ConsumerState<TillRefusedScreen> createState() => _TillRefusedScreenState();
}

class _TillRefusedScreenState extends ConsumerState<TillRefusedScreen> {
  final _note = TextEditingController();
  TillWriteResult? _error;
  bool _checking = false;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _setAside() async {
    setState(() => _error = null);
    final r = await showBlSheet<TillWriteResult>(
        context: context, builder: (_) => _SetAsideSheet(item: widget.item, note: _note));
    if (r == null || !mounted) return;
    if (r.ok) {
      _afterWrite();
      Navigator.of(context).pop('Set aside. It stays out of your books.');
      return;
    }
    setState(() => _error = r);
  }

  void _afterWrite() {
    ref.read(tillListProvider(false).notifier).load();
    if (ref.exists(tillListProvider(true))) ref.read(tillListProvider(true).notifier).load();
  }

  Future<void> _checkAgain() async {
    setState(() => _checking = true);
    final still = await _recheck(ref, '${widget.item['id']}');
    if (!mounted) return;
    setState(() => _checking = false);
    if (still == false) {
      Navigator.of(context).pop(kWentThrough);
    } else if (still == true) {
      setState(() => _error = const TillWriteResult(TillWriteOutcome.unconfirmed,
          'It is still open, so it did not go through. You can try again.'));
    } else {
      setState(() => _error = const TillWriteResult(TillWriteOutcome.unconfirmed, tillNoAnswerText));
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final lk = widget.lookups;
    final p = _m(item['payload']);
    final info = refusalInfo(item['code']);
    final title = describeItem(item, lk).title;
    final stock = item['code'] == 'NEGATIVE_STOCK_BLOCKED' ? parseStockRefusal(item['message']) : null;
    final payments =
        _l(p['payments']).where((x) => '${x['method']}'.toUpperCase() != 'CREDIT').toList();
    final paid = payments.fold<double>(0, (s, x) => s + _n(x['amount']));
    final lines = _l(p['lines']);
    final customer = p['customer_id'] != null
        ? (lk.clients['${p['customer_id']}'] ?? 'A customer of this shop')
        : 'Walk-in';
    final till = tillOf(item, widget.devicePrefix);
    final onTill = till != null
        ? 'On ${_tillName(till)}, open Waiting bills, pick this bill and choose Send again. It books itself and leaves this list.'
        : null;
    final steps = [
      ...(stock != null
          ? ['Add the stock for ${stock.name} (a purchase or a stock count).', onTill ?? info.todo[1]]
          : info.todo.map((s) => s.startsWith('Then on the till') && onTill != null ? onTill : s)),
      'Not wanted? Set it aside: it stays out of your books for good.',
    ];
    final isBill = item['op'] == null || item['op'] == 'SALE';
    final done = item['status'] == 'RESOLVED';
    final productId = refusedProductId(item, lk);

    final body = StringBuffer();
    if (stock != null) {
      body.write(
          'The bill needed ${tillQty(stock.want)} ${stock.name} and the books had ${tillQty((stock.have ?? 0) < 0 ? 0 : stock.have)}. Your shop stops sales below zero, so this bill was not booked. ');
    } else {
      if (info.sub != null) body.write('${info.sub}. ');
      body.write(isBill ? 'This bill was not booked. ' : 'The server did not do it. ');
    }
    if (isBill && paid > 0) {
      final how = payments.length == 1
          ? ('${payments.first['method']}'.toUpperCase() == 'CASH'
              ? ' in cash'
              : ' by ${methodWord(payments.first['method'])}')
          : '';
      body.write('The customer paid ${tillMoney(paid)}$how; that money is not in your sales.');
    } else if (isBill && p['client_total'] != null) {
      body.write('Its total, ${tillMoney(p['client_total'])}, is not in your sales.');
    }

    final top = MediaQuery.of(context).padding.top;
    final dockButtons = <Widget>[
      if (productId != null)
        Expanded(
          child: BlButton('Add stock',
              key: const Key('till-add-stock'),
              leading: const BlIcon(BlIcons.box, size: 16, color: Bl.white),
              onTap: () => ref.read(tillBillsNavProvider).addStock(context, ref, productId)),
        ),
      if (!done && !widget.readOnly) ...[
        if (productId != null) const SizedBox(width: 8),
        Expanded(
          child: BlButton('Set aside',
              key: const Key('till-set-aside'), kind: BlButtonKind.soft, onTap: _setAside),
        ),
      ],
    ];

    return Scaffold(
      backgroundColor: Bl.white,
      body: Column(children: [
        Padding(
          padding: EdgeInsets.fromLTRB(6, top + 4, 16, 0),
          child: Row(children: [
            BlRoundButton(BlIcons.back, label: 'Back', onTap: () => Navigator.of(context).maybePop()),
            const SizedBox(width: 2),
            Expanded(
              child: Text('Bill ${billLabel(item)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Bl.tight(20, w: FontWeight.w700, ls: -0.02)),
            ),
          ]),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
            children: [
              Text(
                  [done ? 'Dealt with' : 'Refused · not in your books',
                    _subtitle(item, lk, widget.devicePrefix, widget.now)]
                      .where((s) => s.isNotEmpty)
                      .join(' · '),
                  style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.body)),
              const SizedBox(height: 10),
              if (done) ...[
                _Box(_BoxTone.good,
                    boxKey: const Key('till-dealt-with'),
                    body: [
                      dealtWithLabel(item),
                      if (item['resolved_at'] != null) shortDateTime(item['resolved_at']),
                    ].join(' · ')),
                const SizedBox(height: 10),
              ],
              _Box(_BoxTone.bad, head: '$title.', body: body.toString().trim()),
              if (stock == null && item['message'] != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('The server said: ${item['message']}',
                      style: Bl.inter(12, c: Bl.mute, h: 1.4)),
                ),
              const _Eyebrow('What to do'),
              _Steps(steps),
              if (lines.isNotEmpty) ...[
                const _Eyebrow('The bill as the till sent it'),
                for (final l in lines)
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    decoration:
                        const BoxDecoration(border: Border(bottom: BorderSide(color: Bl.sep))),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(
                              '${l['name'] ?? lk.products['${l['product_id']}'] ?? l['product_id']}',
                              style: Bl.tight(13.5, w: FontWeight.w600)),
                          Text(
                              '${tillQty(l['qty'])} × ${tillMoney(l['unit_price'])} · GST ${tillQty(l['gst_rate'])}%',
                              style: Bl.inter(12, c: Bl.body)),
                        ]),
                      ),
                      Text(tillMoney(_n(l['qty']) * _n(l['unit_price']) - _n(l['line_discount'])),
                          style: Bl.tight(13.5, w: FontWeight.w600)),
                    ]),
                  ),
                if (_n(p['bill_discount']) > 0) _Kv('Bill discount', tillMoney(p['bill_discount'])),
                if (p['client_total'] != null)
                  _Kv("Till's total", tillMoney(p['client_total']), strong: true),
                if (payments.isNotEmpty)
                  _Kv(
                      'Paid',
                      payments.map((x) => '${methodWord(x['method'])} ${tillMoney(x['amount'])}').join(' + ') +
                          (_n(p['cash_tendered']) > 0 ? ' · handed ${tillMoney(p['cash_tendered'])}' : '')),
                _Kv('Customer', customer),
                _Kv(
                    'Tried',
                    (_n(item['attempts']) == 1 ? 'Once' : '${tillQty(item['attempts'])} times') +
                        (item['last_at'] != null
                            ? ' · last ${clockTime(DateTime.parse('${item['last_at']}'))}'
                            : '')),
              ],
              _Code(item),
            ],
          ),
        ),
        if (dockButtons.isNotEmpty || _error != null || (widget.readOnly && !done))
          Container(
            padding: EdgeInsets.fromLTRB(16, 10, 16, 12 + MediaQuery.of(context).viewPadding.bottom),
            decoration: const BoxDecoration(
                color: Bl.white, border: Border(top: BorderSide(color: Bl.sep))),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (_error != null)
                _WriteError(_error!, onCheckAgain: _checkAgain, checking: _checking),
              if (widget.readOnly && !done)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('Set aside needs the internet and a fresh list.',
                      key: const Key('till-read-only'),
                      textAlign: TextAlign.center,
                      style: Bl.inter(12, c: Bl.body)),
                ),
              if (dockButtons.isNotEmpty) Row(children: dockButtons),
            ]),
          ),
      ]),
    );
  }
}

// ── P4: one flagged bill or shift ──────────────────────────────────────────

class TillFlaggedSheet extends ConsumerStatefulWidget {
  final TillItem item;
  final TillLookups lookups;
  final Map<String, String> devicePrefix;
  final bool readOnly;
  final DateTime now;
  const TillFlaggedSheet({
    super.key,
    required this.item,
    required this.lookups,
    required this.devicePrefix,
    required this.now,
    this.readOnly = false,
  });

  @override
  ConsumerState<TillFlaggedSheet> createState() => _TillFlaggedSheetState();
}

class _TillFlaggedSheetState extends ConsumerState<TillFlaggedSheet> {
  bool _busy = false;
  bool _checking = false;
  TillWriteResult? _error;

  Future<void> _markSeen() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final r = await resolveTillBill(ref.read(tillBillsApiProvider), '${widget.item['id']}',
        needsInternet: kMarkSeenNeedsInternet);
    if (!mounted) return;
    if (r.ok) {
      ref.read(tillListProvider(false).notifier).load();
      if (ref.exists(tillListProvider(true))) ref.read(tillListProvider(true).notifier).load();
      Navigator.of(context).pop('Marked as seen.');
      return;
    }
    setState(() {
      _busy = false;
      _error = r;
    });
  }

  Future<void> _checkAgain() async {
    setState(() => _checking = true);
    final still = await _recheck(ref, '${widget.item['id']}');
    if (!mounted) return;
    setState(() => _checking = false);
    if (still == false) {
      Navigator.of(context).pop(kWentThrough);
    } else {
      setState(() => _error = still == true
          ? const TillWriteResult(TillWriteOutcome.unconfirmed,
              'It is still open, so it did not go through. You can try again.')
          : const TillWriteResult(TillWriteOutcome.unconfirmed, tillNoAnswerText));
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final lk = widget.lookups;
    final d = _m(item['detail']);
    final done = item['status'] == 'RESOLVED';
    final shift = isShift(item);
    final till = tillOf(item, widget.devicePrefix);
    final cashier = cashierOf(item, lk);
    final what = describeItem(item, lk);
    final provisional = item['kind'] == 'SHIFT_DIFFERENCE' && d['provisional'] == true;
    final nav = ref.read(tillBillsNavProvider);

    final sub = shift
        ? [
            '${till != null ? _tillName(till) : 'Till'} shift',
            ?cashier,
            whenLabel(whenOf(item, lk), widget.now),
          ].where((s) => s.isNotEmpty).join(' · ')
        : [billLabel(item), _subtitle(item, lk, const {}, widget.now)]
            .where((s) => s.isNotEmpty)
            .join(' · ');

    final content = <Widget>[];
    final booked = item['sale_id'] == null ? null : (lk.tillSales['${item['sale_id']}']?['server_total']);
    final bookedLine =
        booked != null ? 'This bill is in your books: ${tillMoney(booked)}. ' : 'This bill is in your books. ';

    switch (item['kind']) {
      case 'STOCK_BELOW_ZERO':
        final lines = _l(d['lines']);
        content.addAll([
          _Box(_BoxTone.good,
              body:
                  '${bookedLine}Nothing is missing. ${lines.length == 1 ? 'One item' : '${lines.length} items'} sold more than your stock showed, so the stock figure is now wrong.'),
          const SizedBox(height: 6),
          for (final l in lines) ...[
            _Kv('${l['name'] ?? l['product_id']}',
                'Had ${tillQty(_n(l['had']) < 0 ? 0 : _n(l['had']))} · sold ${tillQty(l['sold'])}'),
            _Kv('Short by', tillQty(l['short']), color: Bl.amberDeep, strong: true),
          ],
          _Kv('Stock now shows', '0'),
          const SizedBox(height: 8),
          Text(
              'Count the shelf. If there is stock, correct it to what you count. If a purchase was not entered, enter it now.${(d['offline'] == true || _madeOffline(item, lk)) ? ' The till was offline, so it could not check.' : ''}',
              style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
        ]);
      case 'TOTAL_DIFFERS':
        final diff = _n(d['difference']).abs();
        content.addAll([
          _Box(_BoxTone.good,
              body:
                  '${bookedLine}The server works out every total itself from the prices on the bill. It came to ${tillMoney(diff)} ${_n(d['difference']) > 0 ? 'less' : 'more'} than the till printed.'),
          const SizedBox(height: 6),
          _Kv('Till printed', tillMoney(d['client_total'])),
          _Kv('Booked', tillMoney(d['server_total']), strong: true),
          _Kv('Difference', tillMoney(diff)),
          const SizedBox(height: 8),
          Text(
              diff <= 0.02
                  ? 'A paisa or two is rounding; nothing to do. If you see bigger differences often, tell support: the till and the server are working totals out differently.'
                  : "The server's total was booked. Tell support: the till and the server are working totals out differently.",
              style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
        ]);
      case 'CREDIT_LIMIT_PASSED':
        final who = (d['customer_id'] != null ? lk.clients['${d['customer_id']}'] : null) ?? 'The customer';
        final over = _n(d['owed_before']) + _n(d['this_bill_adds']) - _n(d['limit']);
        content.addAll([
          _Box(_BoxTone.good,
              body:
                  '$who is past their credit limit. The bill was made while the till was offline, so the limit could not be checked. The bill is booked.'),
          const SizedBox(height: 6),
          _Kv('Owed before this bill', tillMoney(d['owed_before'])),
          _Kv('This bill adds', tillMoney(d['this_bill_adds'])),
          _Kv('Credit limit', tillMoney(d['limit'])),
          _Kv('Over the limit by', tillMoney(over < 0 ? 0 : over), strong: true),
          const SizedBox(height: 8),
          Text('Collect a payment, or raise the limit on the client.',
              style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
        ]);
      case 'TENDER_BOOKED_DIFFERENTLY':
        content.addAll([
          _Box(_BoxTone.good,
              body:
                  '$bookedLine${what.title}. The whole payment was booked as ${methodWord(d['booked_as'])}.'),
          const SizedBox(height: 6),
          for (final p in _l(d['payments']))
            _Kv('Paid by ${methodWord(p['method'])}', tillMoney(p['amount'])),
          _Kv('Bill total', tillMoney(d['total'])),
          _Kv('Booked as', methodWord(d['booked_as']), strong: true),
          const SizedBox(height: 8),
          Text("The exact split is kept with the bill and counted in the shift's expected drawer.",
              style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
        ]);
      case 'SALE_TIME_NOT_KEPT':
        content.addAll([
          _Box(_BoxTone.good,
              body:
                  '${bookedLine}Its time was more than 60 days old or more than 10 minutes ahead, so it is booked on its own date but timed when it arrived.'),
          const SizedBox(height: 6),
          _Kv('Time on the bill', shortDateTime(d['billed_at'])),
          _Kv('Booked on', shortDateTime(d['booked_date']), strong: true),
          _Kv('Arrived', shortDateTime(d['server_time'])),
          const SizedBox(height: 8),
          Text('If this happens often, check the date and time on the till PC.',
              style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
        ]);
      case 'DUPLICATE_DIFFERS':
        content.add(_Box(_BoxTone.good,
            body:
                '${bookedLine}The till sent this bill again with different lines or payments. The first copy stays booked; the second was kept for you and not booked. If the second is the right one, call support with the code below.'));
      case 'SHIFT_DIFFERENCE':
        final sh = lk.shifts['${item['ref_id']}'] ?? const <String, dynamic>{};
        final cash = shiftLine(d, 'CASH');
        final missing = _n(d['bills_on_till']) - _n(d['bills_on_server']);
        content.addAll([
          if (provisional)
            _Box(_BoxTone.info,
                head: 'Not final yet.',
                body:
                    'The till had ${tillQty(d['bills_on_till'])} bills, the server has ${tillQty(d['bills_on_server'])}. The expected figure will change when the last ${tillQty(missing < 0 ? 0 : missing)} arrive, and this clears itself if it then matches.')
          else
            _Box(_BoxTone.warn,
                body: cash != null && cash.difference != 0
                    ? 'Cash was ${tillMoney(cash.difference.abs())} ${cash.difference < 0 ? 'short' : 'over'} at close. ${cashier ?? 'The cashier'} counted ${tillMoney(cash.counted)} in the drawer. From the bills the server has for this shift, ${tillMoney(cash.expected)} was expected.'
                    : 'The drawer count did not match what the server expects for this shift.'),
          _Eyebrow(provisional ? 'Expected and counted, so far' : 'Expected and counted'),
          for (final l in shiftLines(d))
            _Kv(
                methodWord(l.method),
                '${tillMoney(l.expected)} expected · ${tillMoney(l.counted)} counted'
                '${l.difference != 0 ? ' · ${l.difference < 0 ? '−' : '+'}${tillMoney(l.difference.abs())}' : ''}',
                color: l.difference != 0 ? Bl.amberDeep : null),
          if (sh['opened_at'] != null)
            _Kv('Shift',
                '${shortDateTime(sh['opened_at'])}${sh['closed_at'] != null ? ' to ${clockTime(DateTime.parse('${sh['closed_at']}'))}' : ''}'),
          if (sh['opening_cash'] != null) _Kv('Opening cash', tillMoney(sh['opening_cash'])),
          _Kv('Bills',
              '${tillQty(d['bills_on_till'])} on the till · ${tillQty(d['bills_on_server'])} on the server'),
          const SizedBox(height: 8),
          Text(
              provisional
                  ? 'Usually nothing to do: wait for the till to send its last bills.'
                  : 'Expected cash = opening cash + cash payments. Credit and voided bills are left out. A drawer count writes no money anywhere: the books are not changed.',
              style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
        ]);
      default:
        content.add(_Box(_BoxTone.good, body: '$bookedLine${what.title}.'));
    }

    final stockProduct = item['kind'] == 'STOCK_BELOW_ZERO'
        ? (_l(d['lines']).isEmpty ? null : _l(d['lines']).first['product_id']?.toString())
        : null;
    final clientId = item['kind'] == 'CREDIT_LIMIT_PASSED' ? d['customer_id']?.toString() : null;
    final saleId = (item['op'] == null || item['op'] == 'SALE') ? item['sale_id']?.toString() : null;
    final dot = shift ? (provisional ? Bl.blue : Bl.amber) : Bl.amber;

    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Container(
                width: 8, height: 8, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Expanded(child: BlSheetTitle(shift ? 'Drawer count did not match' : what.title)),
          ]),
          Padding(
            padding: const EdgeInsets.only(left: 16, top: 1),
            child: Text(
                [if (done) 'Dealt with', sub].where((s) => s.isNotEmpty).join(' · '),
                style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.body)),
          ),
          const SizedBox(height: 12),
          if (done) ...[
            _Box(_BoxTone.good,
                boxKey: const Key('till-dealt-with'),
                body: [
                  dealtWithLabel(item),
                  if (item['resolved_at'] != null) shortDateTime(item['resolved_at']),
                ].join(' · ')),
            const SizedBox(height: 10),
          ],
          ...content,
          const SizedBox(height: 14),
          if (_error != null) _WriteError(_error!, onCheckAgain: _checkAgain, checking: _checking),
          if (!done && !widget.readOnly)
            BlButton('Mark as seen',
                key: const Key('till-mark-seen'),
                kind: provisional ? BlButtonKind.soft : BlButtonKind.primary,
                loading: _busy,
                leading: provisional ? null : const BlIcon(BlIcons.check, size: 16, color: Bl.white),
                onTap: _markSeen),
          if (!done && widget.readOnly)
            Text('Mark as seen needs the internet and a fresh list.',
                key: const Key('till-read-only'),
                textAlign: TextAlign.center,
                style: Bl.inter(12, c: Bl.body)),
          if (stockProduct != null) ...[
            const SizedBox(height: 8),
            BlButton('Correct stock',
                key: const Key('till-correct-stock'),
                kind: BlButtonKind.soft,
                onTap: () => nav.correctStock(context, ref, stockProduct)),
          ],
          if (clientId != null) ...[
            const SizedBox(height: 8),
            BlButton('Collect payment',
                key: const Key('till-collect'),
                kind: BlButtonKind.soft,
                onTap: () => nav.collect(context, ref, clientId)),
          ],
          if (saleId != null) ...[
            const SizedBox(height: 8),
            BlButton('Open bill',
                key: const Key('till-open-bill'),
                kind: BlButtonKind.soft,
                onTap: () => nav.openBill(context, ref, saleId)),
          ],
          _Code(item, extra: provisional ? 'provisional' : null, center: true),
        ],
      ),
    );
  }
}
