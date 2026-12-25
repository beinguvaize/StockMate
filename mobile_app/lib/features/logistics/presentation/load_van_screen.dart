import 'package:flutter/material.dart';
import 'package:mobile_app/features/logistics/data/van_place.dart';
import 'package:mobile_app/features/logistics/data/van_load_words.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// LoadVanScreen — warehouse → vehicle stock transfer.
/// Mirrors the web `loadVan` flow: one transfer_inventory_atomic per product
/// (moveOntoVan). What did not move stays picked, so it can be sent again.
class LoadVanScreen extends ConsumerStatefulWidget {
  final String vehicleId;
  final String vehicleName;
  const LoadVanScreen({
    super.key,
    required this.vehicleId,
    required this.vehicleName,
  });

  @override
  ConsumerState<LoadVanScreen> createState() => _LoadVanScreenState();
}

class _WarehouseItem {
  final String productId;
  final String name;
  final double available;
  _WarehouseItem({required this.productId, required this.name, required this.available});
}

class _LoadVanScreenState extends ConsumerState<LoadVanScreen> {
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  /// What the last try did not do. Above the button: a floating message would
  /// cover it, and pressing it again is what the words ask for.
  String? _notice;
  String _search = '';
  String? _warehouseLocId;

  List<_WarehouseItem> _items = [];
  final Map<String, int> _qty = {}; // productId → qty to load

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  Future<void> _fetch() async {
    setState(() { _loading = true; _error = null; });
    try {
      final tenantId = ref.read(tenantContextProvider).value?.tenantId;
      if (tenantId == null) throw 'No tenant';

      // Warehouse location
      final whRows = await supabase
          .from('inventory_locations')
          .select('id').isFilter('deleted_at', null)
          .eq('tenant_id', tenantId)
          .eq('type', 'WAREHOUSE')
          // The oldest one, as on the web: without an order it could change.
          // By id as well, for two made in the same moment.
          .order('created_at', ascending: true)
          .order('id', ascending: true)
          .limit(1);
      if (whRows.isEmpty) throw 'No warehouse location found';
      _warehouseLocId = whRows[0]['id'].toString();

      // Warehouse balances + product names
      final bals = await supabase
          .from('inventory_balances')
          .select('product_id, quantity')
          .eq('location_id', _warehouseLocId!);
      final prods = await supabase
          .from('products')
          .select('id, name').isFilter('deleted_at', null)
          .eq('tenant_id', tenantId);

      final nameById = {
        for (final p in prods) p['id'].toString(): (p['name']?.toString() ?? 'Unnamed')
      };

      final items = <_WarehouseItem>[];
      for (final b in bals) {
        final qty = (b['quantity'] as num?)?.toDouble() ?? 0;
        if (qty <= 0) continue;
        final pid = b['product_id'].toString();
        items.add(_WarehouseItem(
          productId: pid,
          name: nameById[pid] ?? 'Unnamed',
          available: qty,
        ));
      }
      items.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

      setState(() { _items = items; _loading = false; });
    } catch (e) {
      setState(() { _error = e.toString(); _loading = false; });
    }
  }

  int get _totalUnits => _qty.values.fold(0, (s, q) => s + q);

  void _setQty(_WarehouseItem item, int next) {
    final capped = next.clamp(0, item.available.toInt());
    setState(() {
      if (capped <= 0) {
        _qty.remove(item.productId);
      } else {
        _qty[item.productId] = capped;
      }
    });
  }

  Future<void> _confirm() async {
    if (_submitting || _totalUnits <= 0) return;
    setState(() { _submitting = true; _notice = null; });
    try {
      final tenantId = ref.read(tenantContextProvider).value?.tenantId;
      if (tenantId == null) throw 'No tenant';

      // Resolve / create the vehicle inventory location
      Future<String?> vanPlace() => readVanPlace(supabase, widget.vehicleId, tenantId: tenantId);
      final place = await vanPlace();
      String vehicleLocId;
      if (place != null) {
        vehicleLocId = place;
      } else {
        try {
          final ins = await supabase.from('inventory_locations').insert({
            'type': 'VEHICLE',
            'reference_id': widget.vehicleId,
            'name': 'Van – ${widget.vehicleName}',
            'tenant_id': tenantId,
          }).select('id').single();
          vehicleLocId = ins['id'].toString();
        } on PostgrestException catch (e) {
          // Made elsewhere since the read above (20270281): use that one.
          if (e.hint != 'VAN_PLACE_EXISTS') rethrow;
          final made = await vanPlace();
          if (made == null) rethrow;
          vehicleLocId = made;
        }
      }

      final results = <VanLineResult>[];
      final onVan = <String, int>{};
      for (final MapEntry(key: pid, value: qty) in Map.of(_qty).entries) {
        if (qty <= 0) continue;
        final r = await moveOntoVan(
          (fn, params) => supabase.rpc(fn, params: params),
          productId: pid,
          fromLocationId: _warehouseLocId!,
          toLocationId: vehicleLocId,
          quantity: qty,
          tenantId: tenantId,
          vehicleId: widget.vehicleId,
        );
        results.add(r);
        if (r.line == VanLine.moved || r.line == VanLine.already) {
          onVan[pid] = qty;
        } else {
          debugPrint('[load-van] $pid ${r.line.name}: ${r.text}');
        }
      }

      if (!mounted) return;
      final words = vanLoadWords(results,
          units: onVan.values.fold(0, (s, q) => s + q),
          vehicle: widget.vehicleName);
      if (onVan.length == results.length) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(words), behavior: SnackBarBehavior.floating),
        );
        Navigator.pop(context, true);
        return;
      }
      // The rest stays picked, with its number, to be loaded again.
      setState(() {
        _notice = words;
        _qty.removeWhere((pid, _) => onVan.containsKey(pid));
        _items = [
          for (final i in _items)
            if (i.available > (onVan[i.productId] ?? 0))
              _WarehouseItem(
                  productId: i.productId,
                  name: i.name,
                  available: i.available - (onVan[i.productId] ?? 0)),
        ];
      });
    } catch (e) {
      debugPrint('[load-van] failed before any product: $e');
      // Only the van's own stock place is made before the products, and
      // their errors do not come here. An earlier try may still have moved them.
      final tenantId = ref.read(tenantContextProvider).value?.tenantId;
      var open = 0;
      final other = <String>[]; // open with another number than the one picked now
      for (final MapEntry(key: pid, value: qty) in Map.of(_qty).entries) {
        if (tenantId == null) break;
        final numbers = await OpenVanMoves.openNumbers(widget.vehicleId, tenantId: tenantId, productId: pid);
        if (numbers.contains(qty)) {
          open++;
        } else {
          final name = _items.where((i) => i.productId == pid).firstOrNull?.name ?? 'Unnamed';
          other.addAll(numbers.map((n) => '$n $name'));
        }
      }
      final why = refusedBusy(e) ? 'the server was busy. (SRV-02)' : 'the stock places could not be read. ($e)';
      if (mounted) {
        setState(() => _notice = open == 0 && other.isEmpty
            ? 'Nothing was loaded: $why Try again.'
            : [
                'Nothing was sent this time: $why',
                if (open > 0)
                  'The earlier try of $open product${open == 1 ? '' : 's'} is still not '
                      'confirmed. Load the same number again: what already moved is not moved twice.',
                if (other.isNotEmpty)
                  'An earlier load of ${other.join(', ')} is still not confirmed. Load that number again first: '
                      'another number is a new load.',
              ].join(' '));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = _search.trim().toLowerCase();
    final shown = q.isEmpty
        ? _items
        : _items.where((i) => i.name.toLowerCase().contains(q)).toList();
    final picked = _qty.length;

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Load Van'),
            Expanded(
              child: _loading
                  ? const Center(
                      child: CircularProgressIndicator(
                          color: Bl.amber, strokeWidth: 2))
                  : _error != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                                'Could not load warehouse stock. Check your internet and try again. ($_error)',
                                textAlign: TextAlign.center,
                                style:
                                    Bl.inter(13.5, c: Bl.redDeep, h: 1.5)),
                          ),
                        )
                      : ListView(
                          padding: const EdgeInsets.only(bottom: 20),
                          children: [
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(16, 6, 16, 0),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 12),
                                decoration: BoxDecoration(
                                    color: Bl.tile,
                                    borderRadius: BorderRadius.circular(16)),
                                child: Row(
                                  children: [
                                    Text('Warehouse',
                                        style: Bl.tight(14,
                                            w: FontWeight.w600)),
                                    const Padding(
                                      padding: EdgeInsets.symmetric(
                                          horizontal: 10),
                                      child: BlIcon(BlIcons.arrowRight,
                                          size: 16,
                                          color: Color(0xFF7A8088)),
                                    ),
                                    Expanded(
                                      child: Text(widget.vehicleName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Bl.tight(14,
                                              w: FontWeight.w600)),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Container(
                              height: 44,
                              margin:
                                  const EdgeInsets.fromLTRB(16, 12, 16, 0),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14),
                              decoration: BoxDecoration(
                                  color: Bl.well,
                                  borderRadius: BorderRadius.circular(999)),
                              child: Row(
                                children: [
                                  const BlIcon(BlIcons.search,
                                      size: 20, color: Bl.mute),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TextField(
                                      onChanged: (v) =>
                                          setState(() => _search = v),
                                      cursorColor: Bl.brand,
                                      style: Bl.inter(14,
                                          w: FontWeight.w500, c: Bl.ink),
                                      decoration: InputDecoration(
                                        isCollapsed: true,
                                        filled: false,
                                        border: InputBorder.none,
                                        enabledBorder: InputBorder.none,
                                        focusedBorder: InputBorder.none,
                                        hintText: 'Search products',
                                        hintStyle: Bl.inter(14,
                                            w: FontWeight.w500, c: Bl.mute),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            BlGroupHeader('Warehouse stock',
                                trailing: '${shown.length}'),
                            if (shown.isEmpty)
                              BlEmpty(
                                icon: BlIcons.box,
                                title: _items.isEmpty
                                    ? 'Nothing in the warehouse'
                                    : 'No results for "$_search"',
                                message: _items.isEmpty
                                    ? 'Stock has to be in the warehouse before it can go on a van.'
                                    : null,
                              ),
                            for (final item in shown)
                              Builder(builder: (context) {
                                final n = _qty[item.productId] ?? 0;
                                final avail = item.available.toInt();
                                return Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 18, vertical: 10),
                                  decoration: const BoxDecoration(
                                      border: Border(
                                          bottom:
                                              BorderSide(color: Bl.sep))),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(item.name,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: Bl.tight(14.5,
                                                    w: FontWeight.w600)),
                                            const SizedBox(height: 1),
                                            Text('$avail in warehouse',
                                                style: Bl.inter(12,
                                                    c: const Color(
                                                        0xFF7A8088))),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Container(
                                        padding: const EdgeInsets.all(3),
                                        decoration: BoxDecoration(
                                            color: Bl.wellSoft,
                                            borderRadius:
                                                BorderRadius.circular(999)),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            _StepBtn(
                                                icon: BlIcons.minus,
                                                label:
                                                    'One fewer ${item.name}',
                                                onTap: n > 0
                                                    ? () =>
                                                        _setQty(item, n - 1)
                                                    : null),
                                            SizedBox(
                                              width: 38,
                                              child: Text('$n',
                                                  textAlign: TextAlign.center,
                                                  style: Bl.tight(15,
                                                      w: FontWeight.w700,
                                                      c: n > 0
                                                          ? Bl.ink
                                                          : Bl.mute)),
                                            ),
                                            _StepBtn(
                                                icon: BlIcons.plus,
                                                label:
                                                    'One more ${item.name}',
                                                onTap: n < avail
                                                    ? () =>
                                                        _setQty(item, n + 1)
                                                    : null),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              }),
                          ],
                        ),
            ),
            if (!_loading && _error == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                                picked == 0
                                    ? 'Nothing picked yet'
                                    : 'Loading · $picked product${picked == 1 ? '' : 's'}',
                                style: Bl.inter(13,
                                    w: FontWeight.w500, c: Bl.body)),
                          ),
                          Text(
                              '$_totalUnits unit${_totalUnits == 1 ? '' : 's'}',
                              style: Bl.tight(14, w: FontWeight.w700)),
                        ],
                      ),
                    ),
                    if (_notice != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
                        child: Semantics(
                          liveRegion: true,
                          child: Text(_notice!,
                              style: Bl.inter(13, c: Bl.redDeep, h: 1.4)),
                        ),
                      ),
                    ValueListenableBuilder(
                      valueListenable: OpenVanMoves.notKept,
                      builder: (context, notKept, _) => !notKept
                          ? const SizedBox.shrink()
                          : Padding(
                              padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
                              child: Semantics(
                                liveRegion: true,
                                child: Text(vanLoadNotKept,
                                    style: Bl.inter(13, c: Bl.redDeep, h: 1.4)),
                              ),
                            ),
                    ),
                    BlButton('Load vehicle',
                        loading: _submitting,
                        onTap: _totalUnits > 0 && !_submitting
                            ? _confirm
                            : null),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StepBtn extends StatelessWidget {
  final String icon;
  final String label;
  final VoidCallback? onTap;
  const _StepBtn({required this.icon, required this.label, this.onTap});

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        enabled: onTap != null,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Opacity(
            opacity: onTap == null ? 0.35 : 1,
            child: Container(
              width: 34,
              height: 34,
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                  color: Bl.white, shape: BoxShape.circle),
              child: BlIcon(icon, size: 16, stroke: 2.2),
            ),
          ),
        ),
      );
}
