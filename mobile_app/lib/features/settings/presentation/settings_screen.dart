import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/settings/presentation/business_kind_section.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show pendingSyncCountProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/update/auto_updater.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/invoice_template_screen.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:mobile_app/core/utils/shop_text_style.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart' show signOutWithBillCheck;
import 'package:mobile_app/features/settings/presentation/sync_settings_sheets.dart';

const _grey = Color(0xFF7A8088);
const _lockIcon =
    '<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 018 0v3"/>';
const _clockIcon = '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>';
const _upIcon = '<path d="M12 19V5M6 11l6-6 6 6"/>';

/// Changes that could not be delivered and are parked for the owner.
final _failedSyncCountProvider = StreamProvider<int>(
    (ref) => ref.watch(syncServiceProvider).watchFailedCount());

/// "Settings" (canvas): the shop's profile, app switches and what a bill
/// shows.
class SettingsScreen extends ConsumerStatefulWidget {
  /// Where the business profile is saved; the server unless a test stands in.
  final BillSettingsStore? store;
  const SettingsScreen({super.key, this.store});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool _pushNotificationsEnabled = false;

  @override
  void initState() {
    super.initState();
    // The last read failed: read again now that the screen is opened.
    final tenantId = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    if (ref.read(profileMemoryProvider).missed(tenantId, ProfileCopy.settings)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.invalidate(businessProfileProvider);
      });
    }
  }

  void _openEditProfile(BusinessProfile profile) {
    showBlSheet<void>(
      context: context,
      builder: (_) => _EditBusinessProfileSheet(
        profile: profile,
        store: widget.store,
      ),
    );
  }

  Widget _fact(String label, String value, {bool last = false}) => Container(
        padding: const EdgeInsets.symmetric(vertical: 9),
        decoration: last
            ? null
            : const BoxDecoration(
                border: Border(bottom: BorderSide(color: Color(0xFFECEBE9)))),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 84,
              child: Text(label,
                  style: Bl.inter(13, w: FontWeight.w500, c: _grey)),
            ),
            Expanded(
              child: Text(value,
                  textAlign: TextAlign.right,
                  style: Bl.inter(13.5, w: FontWeight.w600, c: Bl.ink)),
            ),
          ],
        ),
      );

  Widget _row(
          {required String icon,
          required String title,
          String? sub,
          int subLines = 2,
          Widget? trailing,
          VoidCallback? onTap,
          String? badge,
          bool locked = false,
          Key? key,
          bool last = false}) {
    const dim = Color(0xFFA8ADB4);
    final row = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: last
          ? null
          : const BoxDecoration(
              border: Border(bottom: BorderSide(color: Color(0xFFECEBE9)))),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: locked ? const Color(0xFFEFEEEC) : Bl.white,
                borderRadius: BorderRadius.circular(11)),
            child: BlIcon(locked ? _lockIcon : icon,
                size: locked ? 16 : 17, color: locked ? dim : Bl.ink3),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Flexible(
                    child: Text(title,
                        style: Bl.tight(14.5,
                            w: FontWeight.w600, c: locked ? dim : Bl.ink)),
                  ),
                  if (badge != null)
                    Container(
                      margin: const EdgeInsets.only(left: 6),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 1),
                      decoration: BoxDecoration(
                          color: const Color(0xFFE4EEFF),
                          borderRadius: BorderRadius.circular(999)),
                      child: Text(badge.toUpperCase(),
                          style: Bl.tight(9.5,
                              w: FontWeight.w700,
                              ls: 0.05,
                              c: const Color(0xFF1D4E9E))),
                    ),
                ]),
                if (sub != null) ...[
                  const SizedBox(height: 1),
                  Text(sub,
                      maxLines: subLines,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.inter(12, c: _grey)),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 10), trailing],
        ],
      ),
    );
    return onTap == null
        ? KeyedSubtree(key: key, child: row)
        : Semantics(
            key: key,
            button: true,
            label: sub == null ? title : '$title. $sub',
            excludeSemantics: true,
            child: BlTap(onTap: onTap, child: row),
          );
  }

  Widget _group(String heading, List<Widget> rows) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BlGroupHeader(heading),
          Container(
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            decoration: BoxDecoration(
                color: Bl.tile, borderRadius: BorderRadius.circular(18)),
            child: Column(children: rows),
          ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(businessProfileProvider);
    final profile = profileAsync.valueOrNull;
    final waiting = (ref.watch(pendingSyncCountProvider).valueOrNull ?? 0) +
        (ref.watch(_failedSyncCountProvider).valueOrNull ?? 0);
    final taxMode = switch ((profile?.taxMode ?? 'EXCLUSIVE').toUpperCase()) {
      'INCLUSIVE' => 'GST included in prices',
      'NONE' => 'No GST',
      _ => 'GST added to prices',
    };
    const chevron =
        BlIcon(BlIcons.chevronRight, size: 16, color: Color(0xFFB8BCC2));
    // The two shop-wide sync settings (sync-01/05/07). Staff without the
    // Settings permission see them locked.
    final sync = ref.watch(currentShopSyncSettingsProvider);
    final canChange = canChangeShopSettings(ref.watch(tenantContextProvider).valueOrNull);
    void askOwner() => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(SyncStrings.askOwner),
          behavior: SnackBarBehavior.floating,
        ));
    String setBy(String v) => canChange ? v : '$v · ${SyncStrings.setByOwner}';
    const lockTrail = BlIcon(_lockIcon, size: 16, color: Color(0xFFA8ADB4));

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Settings'),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 24),
                children: [
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
                    decoration: BoxDecoration(
                        color: Bl.tile,
                        borderRadius: BorderRadius.circular(18)),
                    child: profileAsync.isLoading && profile == null
                        ? const Padding(
                            padding: EdgeInsets.symmetric(vertical: 30),
                            child: Center(
                                child: CircularProgressIndicator(
                                    color: Bl.amber, strokeWidth: 2)),
                          )
                        : profile == null
                            ? Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Text(
                                    'Could not load the business profile. Check your internet and try again.',
                                    style: Bl.inter(13,
                                        c: Bl.redDeep, h: 1.5)),
                              )
                            : Column(
                                children: [
                                  Row(
                                    children: [
                                      BlTintAvatar(profile.name ?? '',
                                          size: 44),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                                profile.name ??
                                                    'Your shop',
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: Bl.tight(16,
                                                    w: FontWeight.w700,
                                                    ls: -0.01)),
                                            const SizedBox(height: 1),
                                            Text(
                                                [
                                                  profile.email ?? '',
                                                  profile.phone ?? '',
                                                ]
                                                    .where((s) =>
                                                        s.trim().isNotEmpty)
                                                    .join(' · '),
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: Bl.inter(12,
                                                    c: _grey)),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Semantics(
                                        button: true,
                                        label: 'Edit business profile',
                                        excludeSemantics: true,
                                        child: BlTap(
                                          onTap: () =>
                                              _openEditProfile(profile),
                                          child: Container(
                                            height: 32,
                                            padding:
                                                const EdgeInsets.symmetric(
                                                    horizontal: 14),
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                                color: Bl.white,
                                                borderRadius:
                                                    BorderRadius.circular(
                                                        999)),
                                            child: Text('Edit',
                                                style: Bl.tight(13,
                                                    w: FontWeight.w600,
                                                    ls: 0)),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  _fact(
                                      'Address',
                                      (profile.address ?? '').trim().isEmpty
                                          ? 'Not set'
                                          : profile.address!.trim()),
                                  _fact(
                                      'GSTIN',
                                      (profile.gstNo ?? '').trim().isEmpty
                                          ? 'Not set'
                                          : profile.gstNo!.trim()),
                                  _fact('Currency', profile.currency ?? 'INR',
                                      last: true),
                                ],
                              ),
                  ),
                  const BusinessKindSection(),
                  _group('App', [
                    _row(
                      icon: BlIcons.bell,
                      title: 'Push notifications',
                      trailing: BlToggle(
                        value: _pushNotificationsEnabled,
                        label: 'Push notifications',
                        onChanged: (v) =>
                            setState(() => _pushNotificationsEnabled = v),
                      ),
                    ),
                    _row(
                      key: const Key('settings-sync-row'),
                      icon: _clockIcon,
                      title: SyncStrings.syncRow,
                      badge: canChange ? SyncStrings.newBadge : null,
                      locked: !canChange,
                      sub: setBy(SyncStrings.syncLabel(sync.syncMode)),
                      trailing: canChange ? chevron : lockTrail,
                      onTap: canChange
                          ? () => SyncModeSheet.show(context)
                          : askOwner,
                    ),
                    _row(
                      key: const Key('settings-send-row'),
                      icon: _upIcon,
                      title: SyncStrings.sendRow,
                      badge: canChange ? SyncStrings.newBadge : null,
                      locked: !canChange,
                      sub: setBy(SyncStrings.sendValue(sync.sendBillsMode)),
                      trailing: canChange ? chevron : lockTrail,
                      onTap: canChange
                          ? () => SendBillsModeSheet.show(context)
                          : askOwner,
                    ),
                    _row(
                      icon: BlIcons.sync,
                      title: 'Offline sync',
                      sub: 'Working in the background',
                      trailing: Text('On',
                          style: Bl.tight(13,
                              w: FontWeight.w600,
                              c: const Color(0xFF17663A))),
                    ),
                    _row(
                      icon: BlIcons.doc,
                      title: 'Sync diagnostics',
                      sub: 'Waiting or failed changes',
                      last: true,
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                            builder: (_) => const SyncDiagnosticsScreen()),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (waiting > 0) ...[
                            BlStatusPill.yellow('$waiting waiting'),
                            const SizedBox(width: 6),
                          ],
                          chevron,
                        ],
                      ),
                    ),
                  ]),
                  if (profile != null)
                    _group('Billing', [
                      _row(
                        icon: BlIcons.receipt,
                        title: 'Invoice template',
                        sub: 'What shows on a printed bill · $taxMode',
                        last: true,
                        trailing: chevron,
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                              builder: (_) => const InvoiceTemplateScreen()),
                        ),
                      ),
                    ]),
                  _group('Credits', [
                    _row(
                      icon:
                          '<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8v.01"/>',
                      title: 'Product names',
                      // TODO(lawyer): confirm this wording. The same line is on
                      // the web (SupportPanel.jsx).
                      sub:
                          'Some product names come from Open Food Facts (openfoodfacts.org), under the Open Database Licence.',
                      // Room for large text: a credit must never be cut off.
                      subLines: 8,
                      last: true,
                    ),
                  ]),
                  // GitHub APK only: in the Play build, Play updates the app.
                  if (AutoUpdater.instance.enabled)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                    child: BlButton('Check for updates',
                        kind: BlButtonKind.soft,
                        onTap: () => AutoUpdater.instance
                            .checkForUpdate(context, verbose: true)),
                  ),
                  Center(
                    child: BlTap(
                      // Never a silent sign-out with bills waiting (sync-12).
                      onTap: () => signOutWithBillCheck(context, ref),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 24, vertical: 14),
                        child: Text('Sign out',
                            style: Bl.tight(14.5,
                                w: FontWeight.w600, c: Bl.redDeep)),
                      ),
                    ),
                  ),
                  FutureBuilder<PackageInfo>(
                    future: PackageInfo.fromPlatform(),
                    builder: (context, snap) {
                      final v = snap.data;
                      return Text(
                          v == null
                              ? 'bookledger'
                              : 'bookledger · v${v.version} (build ${v.buildNumber})',
                          textAlign: TextAlign.center,
                          style: Bl.inter(12, c: Bl.mute));
                    },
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

// ── Edit business profile ────────────────────────────────────────────────────
class _EditBusinessProfileSheet extends ConsumerStatefulWidget {
  final BusinessProfile profile;
  final BillSettingsStore? store;
  const _EditBusinessProfileSheet({required this.profile, this.store});

  @override
  ConsumerState<_EditBusinessProfileSheet> createState() =>
      _EditBusinessProfileSheetState();
}

class _EditBusinessProfileSheetState
    extends ConsumerState<_EditBusinessProfileSheet> {
  late final _nameCtrl = TextEditingController(text: widget.profile.name ?? '');
  late final _gstinCtrl =
      TextEditingController(text: widget.profile.gstNo ?? '');
  late final _addressCtrl =
      TextEditingController(text: widget.profile.address ?? '');
  late final _phoneCtrl =
      TextEditingController(text: widget.profile.phone ?? '');
  late final _emailCtrl =
      TextEditingController(text: widget.profile.email ?? '');
  late final _currencyCtrl =
      TextEditingController(text: widget.profile.currency ?? '');

  late final _store = widget.store ?? BillSettingsStore.server();
  bool _isSaving = false;
  String? _error;

  /// The address field sets its own capitals when it is left; only typing
  /// counts as a change.
  bool _addressTyped = false;

  /// Columns of a save the server may have taken: what this sheet opened with
  /// may no longer be what it holds.
  final Set<String> _maybeSaved = {};

  @override
  void dispose() {
    for (final c in [
      _nameCtrl,
      _gstinCtrl,
      _addressCtrl,
      _phoneCtrl,
      _emailCtrl,
      _currencyCtrl
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    // A second tap can come before the button has been drawn as busy.
    if (_isSaving) return;
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() => _error = 'Business name is required.');
      return;
    }

    // Only what was changed in this sheet. The other fields may be older than
    // what the server has by now, and sending them would put that back.
    final opened = widget.profile;
    String? orNull(String? s) => s == null || s.trim().isEmpty ? null : s.trim();
    final address = orNull(_addressCtrl.text);
    final columns = <String, dynamic>{
      for (final (column, now, before) in [
        ('name', _nameCtrl.text, opened.name),
        ('gst_no', _gstinCtrl.text, opened.gstNo),
        ('phone', _phoneCtrl.text, opened.phone),
        ('email', _emailCtrl.text, opened.email),
        ('currency', _currencyCtrl.text, opened.currency),
      ])
        if (orNull(now) != orNull(before) || _maybeSaved.contains(column)) column: orNull(now),
      if ((_addressTyped && address != orNull(opened.address)) || _maybeSaved.contains('address'))
        'address': address == null ? null : caseName(address),
    };
    if (columns.isEmpty) {
      setState(() => _error = 'Nothing was changed, so there is nothing to save.');
      return;
    }
    setState(() {
      _isSaving = true;
      _error = null;
    });

    // Taken before the wait: the sheet can be swiped away while it saves, and
    // how the save ended is said all the same.
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    void say(String text) {
      if (!messenger.mounted) return;
      messenger.showSnackBar(SnackBar(
        content: Text(text),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
      ));
    }

    // The shop these fields were filled from, which must still be the open one.
    final shop = widget.profile.id;
    bool stillOpen() => shop == container.read(tenantContextProvider).valueOrNull?.tenantId;
    // Named, so that a save still out from a sheet closed earlier is the older.
    final started = container.read(profileMemoryProvider).startRead(shop);
    final Map<String, dynamic> row;
    try {
      if (shop.isEmpty || !stillOpen()) {
        throw StateError('Not saved: this is not the shop open now. Close this and open it again.');
      }
      row = await _store.setProfile(shop, columns);
    } catch (e) {
      debugPrint('[settings] profile save failed: $e');
      final said = switch (e) {
        MayHaveSaved() => 'No answer came back, so it may or may not have saved. Check the profile before trying again.',
        StateError(:final message) => message,
        TimeoutException(:final message?) => message,
        _ => 'It may or may not have saved. Check the profile before trying again.',
      };
      if (e is MayHaveSaved || (e is! StateError && e is! TimeoutException)) _maybeSaved.addAll(columns.keys);
      if (mounted && route?.isActive != false) {
        setState(() {
          _error = said;
          _isSaving = false;
        });
      } else {
        say(said);
      }
      // Only here is it unknown what the server has.
      if (e is MayHaveSaved && stillOpen()) await refreshProfilesWithOneRead(container, shop);
      return;
    }

    // Phone storage only: a fault there must not hold a finished save, or call
    // it unsaved.
    try {
      await container
          .read(profileMemoryProvider)
          .confirm(shop, {
            for (final MapEntry(:key, :value) in columns.entries) key: row.containsKey(key) ? row[key] : value,
          }, sentAt: started)
          .timeout(const Duration(seconds: 3));
    } catch (e) {
      debugPrint('[settings] saved, but not in the copy on this phone: $e');
    }
    // This sheet only: one swiped away is still here while it slides out, and
    // a pop would then close Settings.
    if (route != null && route.isActive) {
      route.isCurrent ? navigator.pop() : navigator.removeRoute(route);
    }
    say('Business profile updated.');
    // Settings and the slip show the row that came back.
    if (stillOpen()) await showProfileRow(container, shop, row, started);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlSheetTitle('Edit business profile', size: 16, divider: true),
        BlField(
          label: 'Business name',
          hint: 'e.g. Sharma General Store',
          controller: _nameCtrl,
          capitalization: TextCapitalization.words,
        ),
        BlField(
          label: 'GSTIN',
          hint: 'e.g. 29ABCDE1234F1Z5',
          controller: _gstinCtrl,
          capitalization: TextCapitalization.characters,
        ),
        BlField(
          cased: true,
          label: 'Address',
          hint: 'Street, City, State',
          controller: _addressCtrl,
          onChanged: (text) => _addressTyped |= text != caseName(widget.profile.address ?? ''),
          capitalization: TextCapitalization.words,
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 13,
              child: BlField(
                label: 'Phone',
                hint: '98765 43210',
                controller: _phoneCtrl,
                keyboardType: TextInputType.phone,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 9,
              child: BlField(
                label: 'Currency symbol',
                hint: '₹',
                controller: _currencyCtrl,
              ),
            ),
          ],
        ),
        BlField(
          label: 'Email',
          hint: 'owner@shop.in',
          controller: _emailCtrl,
          keyboardType: TextInputType.emailAddress,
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
        BlButton('Save changes',
            loading: _isSaving, onTap: _isSaving ? null : _save),
      ],
    );
  }
}
