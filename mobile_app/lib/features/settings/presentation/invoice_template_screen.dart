import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/feature_gate.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';

const _grey = Color(0xFF7A8088);

/// One switch on the template: its key in bill_settings and what it is called.
typedef _Toggle = ({String key, String label});

final _toggles = <_Toggle>[
  (key: 'show_gstin', label: 'Business GSTIN'),
  (key: 'show_customer_gstin', label: 'Customer GSTIN'),
  (key: 'show_tax_breakdown', label: 'Tax breakdown'),
  (key: 'show_address', label: 'Address'),
  (key: 'show_phone', label: 'Phone'),
  (key: 'show_customer_name', label: 'Customer name'),
  (key: 'show_upi', label: 'UPI QR'),
  (key: 'show_discount', label: 'Discount line'),
];

const _modes = ['INCLUSIVE', 'EXCLUSIVE', 'NONE'];
const _modeLabels = ['GST included', 'GST added', 'No GST'];

/// "Invoice Template" (canvas): a sample bill that changes as the switches
/// below it are flipped, and how prices carry GST.
class InvoiceTemplateScreen extends ConsumerStatefulWidget {
  /// Where the switches save; the server unless a test says otherwise.
  final BillSettingsStore? store;
  const InvoiceTemplateScreen({super.key, this.store});

  @override
  ConsumerState<InvoiceTemplateScreen> createState() =>
      _InvoiceTemplateScreenState();
}

class _InvoiceTemplateScreenState extends ConsumerState<InvoiceTemplateScreen> {
  // What the owner just tapped, shown at once while the save is on its way.
  // Cleared for a setting when its save fails, so the screen falls back to
  // what the server holds.
  final Map<String, dynamic> _local = {};

  // The GST mode changes what every bill charges, so it is not shown as chosen
  // until the server has it.
  String? _modeBusy;

  // Saves and re-reads on their way. The screen cannot be left before they
  // settle: the re-read may bring another GST mode, and it must not arrive
  // while a checkout is open, which would show one total and save another.
  // Never held longer than [_holdLimit] in all, however many are waiting.
  int _waiting = 0;
  static const _holdLimit = Duration(seconds: 30);
  Timer? _hold;
  bool _heldLongEnough = false;

  // How the saves ended, when not well. Kept on the screen until the owner
  // closes it, so no later message can take its place.
  final Set<String> _notes = {};
  bool _sayingWait = false;

  late String? _shop = ref.read(tenantContextProvider).valueOrNull?.tenantId;
  late final _store = widget.store ?? BillSettingsStore.server();

  void _begin() {
    if (_waiting++ > 0) return;
    _heldLongEnough = false;
    _hold = Timer(_holdLimit, () {
      if (mounted) setState(() => _heldLongEnough = true);
    });
  }

  void _end() {
    if (--_waiting == 0) _hold?.cancel();
  }

  @override
  void initState() {
    super.initState();
    // The last read failed: read again now that the screen is opened.
    if (ref.read(profileMemoryProvider).missed(_shop)) {
      _modeBusy = 'Checking…';
      _begin();
      final shop = _shop;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await refreshProfiles(ProviderScope.containerOf(context, listen: false));
        if (!mounted || shop != _shop) return;
        setState(() {
          _end();
          _modeBusy = null;
        });
      });
    }
  }

  @override
  void dispose() {
    _hold?.cancel();
    super.dispose();
  }

  /// Another shop signed in under this open screen: nothing of the last one
  /// may stay on it.
  void _shopChanged(String? tenantId) {
    if (tenantId == _shop) return;
    _hold?.cancel();
    setState(() {
      _shop = tenantId;
      _local.clear();
      _notes.clear();
      _modeBusy = null;
      _waiting = 0;
    });
  }

  Future<void> _set(String column, dynamic value) async {
    final tenantId = _shop;
    if (tenantId == null) return;
    final isMode = column == 'tax_mode';
    // Taken before the first wait: the answer may come after this screen is
    // gone, and what New sale reads must be refreshed all the same.
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    bool here() => mounted && _shop == tenantId;
    setState(() {
      _begin();
      isMode ? _modeBusy = 'Saving…' : _local[column] = value;
    });
    try {
      final Map<String, dynamic> confirmed;
      if (isMode) {
        await _store.setTaxMode(tenantId, value as String);
        confirmed = {column: value};
      } else {
        // The switches live in bill_settings, where the web and the slip
        // read them.
        confirmed = {'bill_settings': await _store.setKey(tenantId, column, value)};
      }
      // Phone storage only; if it ever stalls, the re-read below still runs.
      await container
          .read(profileMemoryProvider)
          .confirm(tenantId, confirmed)
          .timeout(const Duration(seconds: 3), onTimeout: () {});
      if (isMode && here()) setState(() => _local[column] = value);
    } catch (e) {
      debugPrint('[settings] template save failed: $e');
      if (isMode && e is MayHaveSaved) container.read(profileMemoryProvider).unsure(tenantId);
      final said = switch (e) {
        StateError(:final message) => message,
        TimeoutException(:final message?) => message,
        _ => MayHaveSaved().message!,
      };
      if (here()) {
        setState(() {
          _local.remove(column);
          _notes.add(said);
        });
      } else if (!mounted && messenger.mounted) {
        messenger.showSnackBar(SnackBar(
          content: Text(said),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 8),
        ));
      }
    }
    await refreshProfiles(container);
    if (!here()) return;
    setState(() {
      _end();
      if (isMode) _modeBusy = null;
    });
  }

  void _sayWait() {
    if (_sayingWait) return;
    _sayingWait = true;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(
          content: Text('Still saving. One moment.'),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 2),
        ))
        .closed
        .then((_) => _sayingWait = false);
  }

  Widget _notesBox() => Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        padding: const EdgeInsets.fromLTRB(14, 4, 2, 4),
        decoration: BoxDecoration(
            color: const Color(0xFFFFF1C9),
            borderRadius: BorderRadius.circular(14)),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: Text(_notes.join('\n'),
                    style: Bl.inter(13, w: FontWeight.w500, c: Bl.ink, h: 1.4)),
              ),
            ),
            IconButton(
              tooltip: 'Close message',
              icon: const Icon(Icons.close, size: 18, color: Bl.ink),
              onPressed: () => setState(_notes.clear),
            ),
          ],
        ),
      );

  Widget _line(String label, String value,
          {bool bold = false, Color? color}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 2.5),
        child: Row(
          children: [
            Expanded(
              child: Text(label,
                  style: Bl.inter(bold ? 12.5 : 12,
                      w: bold ? FontWeight.w700 : FontWeight.w400,
                      c: color ?? (bold ? Bl.ink : Bl.ink3))),
            ),
            Text(value,
                style: Bl.inter(bold ? 12.5 : 12,
                    w: bold ? FontWeight.w700 : FontWeight.w500,
                    c: color ?? Bl.ink)),
          ],
        ),
      );

  Widget _preview(BusinessProfile p, bool Function(String) on, String mode) {
    const sub = 1575.0;
    final discount = on('show_discount') ? 75.0 : 0.0;
    final base = sub - discount;
    final taxable = mode == 'INCLUSIVE' ? base / 1.05 : base;
    final tax = mode == 'NONE' ? 0.0 : taxable * 0.05;
    final total = mode == 'EXCLUSIVE' ? base + tax : base;
    final contact = [
      if (on('show_address') && (p.address ?? '').trim().isNotEmpty)
        p.address!.trim(),
      if (on('show_phone') && (p.phone ?? '').trim().isNotEmpty)
        p.phone!.trim(),
    ].join(' · ');
    const rule = Divider(height: 17, color: Color(0xFFE6E5E3));

    return Semantics(
      label: 'Sample bill',
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: const Color(0xFFE9E8E6),
            borderRadius: BorderRadius.circular(20)),
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          decoration: BoxDecoration(
            color: Bl.white,
            borderRadius: BorderRadius.circular(6),
            boxShadow: const [
              BoxShadow(
                  color: Color(0x33000000),
                  blurRadius: 18,
                  spreadRadius: -8,
                  offset: Offset(0, 6)),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text((p.name ?? '').trim().isEmpty ? 'Your shop' : p.name!.trim(),
                  textAlign: TextAlign.center,
                  style: Bl.tight(15, w: FontWeight.w700)),
              if (on('show_gstin') &&
                  mode != 'NONE' &&
                  (p.gstNo ?? '').trim().isNotEmpty)
                Text('GSTIN ${p.gstNo!.trim()}',
                    textAlign: TextAlign.center,
                    style: Bl.inter(11, c: _grey)),
              if (contact.isNotEmpty)
                Text(contact,
                    textAlign: TextAlign.center,
                    style: Bl.inter(11, c: _grey)),
              rule,
              if (on('show_customer_name'))
                Text('Bill to: Ravi Kumar',
                    style: Bl.inter(12, w: FontWeight.w500, c: Bl.ink3)),
              if (on('show_customer_gstin') && mode != 'NONE')
                Text('GSTIN 27AAACH1234Q1Z2',
                    style: Bl.inter(11, c: _grey)),
              if (on('show_customer_name') ||
                  (on('show_customer_gstin') && mode != 'NONE'))
                const SizedBox(height: 6),
              _line('Basmati rice 5 kg × 2', Money.inr(1080)),
              _line('Fortune oil 1 L × 3', Money.inr(495)),
              if (discount > 0)
                _line('Discount', '− ${Money.inr(discount)}',
                    color: const Color(0xFF17663A)),
              rule,
              if (on('show_tax_breakdown') && mode != 'NONE') ...[
                _line('Taxable', Money.inrExact(taxable)),
                _line('CGST 2.5%', Money.inrExact(tax / 2)),
                _line('SGST 2.5%', Money.inrExact(tax / 2)),
              ],
              _line('Total', Money.inrExact(total), bold: true),
              if (on('show_upi')) ...[
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                          border: Border.all(color: Bl.ink, width: 1.5),
                          borderRadius: BorderRadius.circular(5)),
                      child: const BlIcon(
                          '<path d="M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h2v2h-2zM18 18h2v2h-2z"/>',
                          size: 20),
                    ),
                    const SizedBox(width: 8),
                    Text('Scan to pay by UPI',
                        style: Bl.inter(11.5, w: FontWeight.w500, c: Bl.ink3)),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(businessProfileProvider);
    final p = profileAsync.valueOrNull;

    ref.listen(tenantContextProvider,
        (_, next) => _shopChanged(next.valueOrNull?.tenantId));

    return PopScope(
      canPop: _waiting == 0 || _heldLongEnough,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _sayWait();
      },
      child: Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Invoice Template'),
            if (_notes.isNotEmpty) _notesBox(),
            Expanded(
              child: p == null
                  ? Center(
                      child: profileAsync.isLoading
                          ? const CircularProgressIndicator(
                              color: Bl.amber, strokeWidth: 2)
                          : Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                  'Could not load the template. Check your internet and try again.',
                                  textAlign: TextAlign.center,
                                  style: Bl.inter(13.5,
                                      c: Bl.redDeep, h: 1.5)),
                            ),
                    )
                  : Builder(builder: (context) {
                      bool on(String column) =>
                          (_local[column] as bool?) ??
                          p.billSettings.on(column);
                      final saved =
                          (p.taxMode ?? 'EXCLUSIVE').toUpperCase();
                      final mode = (_local['tax_mode'] as String?) ??
                          (_modes.contains(saved) ? saved : 'EXCLUSIVE');
                      // The server lets only the owner change the shop profile.
                      final canEdit = hasRole('OWNER',
                          ref.watch(tenantContextProvider).valueOrNull?.userProfile.roles ?? const []);
                      final count =
                          _toggles.where((t) => on(t.key)).length;
                      final ownerOnly = Padding(
                        padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
                        child: Text('Only the owner can change these.',
                            style: Bl.inter(12.5, c: _grey, h: 1.45)),
                      );
                      return ListView(
                        padding: const EdgeInsets.only(bottom: 24),
                        children: [
                          _preview(p, on, mode),
                          BlGroupHeader('Show on the bill',
                              trailing: '$count of ${_toggles.length} on'),
                          if (!canEdit) ownerOnly,
                          Container(
                            margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                            padding:
                                const EdgeInsets.symmetric(horizontal: 14),
                            decoration: BoxDecoration(
                                color: Bl.tile,
                                borderRadius: BorderRadius.circular(18)),
                            child: Column(
                              children: [
                                for (var i = 0; i < _toggles.length; i++)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 10),
                                    decoration: i == _toggles.length - 1
                                        ? null
                                        : const BoxDecoration(
                                            border: Border(
                                                bottom: BorderSide(
                                                    color:
                                                        Color(0xFFECEBE9)))),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Text(_toggles[i].label,
                                              style: Bl.tight(14.5,
                                                  w: FontWeight.w600)),
                                        ),
                                        Opacity(
                                          opacity: canEdit ? 1 : 0.45,
                                          child: BlToggle(
                                            value: on(_toggles[i].key),
                                            label: _toggles[i].label,
                                            onChanged: canEdit
                                                ? (v) => _set(_toggles[i].key, v)
                                                : null,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          BlGroupHeader('Prices and GST',
                              trailing: _modeBusy),
                          if (!canEdit) ownerOnly,
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                            child: Opacity(
                              opacity: canEdit ? 1 : 0.45,
                              child: IgnorePointer(
                                ignoring: !canEdit || _modeBusy != null,
                                child: BlSegmented(
                                  labels: _modeLabels,
                                  index: _modes.indexOf(mode),
                                  onChanged: (i) => _set('tax_mode', _modes[i]),
                                ),
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
                            child: Text(
                                switch (mode) {
                                  'INCLUSIVE' =>
                                    'The price you type already has GST in it. The bill shows the tax inside it.',
                                  'NONE' =>
                                    'Bills carry no GST. Use this if the shop is not registered.',
                                  _ =>
                                    'GST is added on top of the price you type.',
                                },
                                style: Bl.inter(12.5, c: _grey, h: 1.45)),
                          ),
                        ],
                      );
                    }),
            ),
          ],
        ),
      ),
      ),
    );
  }
}
