import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show pendingSyncCountProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/update/auto_updater.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/data/backup_status.dart';
import 'package:mobile_app/features/settings/data/shop_address.dart';
import 'package:mobile_app/features/settings/presentation/backup_screen.dart';
import 'package:mobile_app/features/settings/presentation/edit_business_screen.dart';
import 'package:mobile_app/features/settings/presentation/invoice_template_screen.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:package_info_plus/package_info_plus.dart';

const _grey = Color(0xFF7A8088);

/// Changes that could not be delivered and are parked for the owner.
final _failedSyncCountProvider = StreamProvider<int>(
    (ref) => ref.watch(syncServiceProvider).watchFailedCount());

/// "Settings" (canvas): the shop's profile, app switches and what a bill
/// shows.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool _pushNotificationsEnabled = false;

  /// What the last Edit business saved, for the banner (address-06).
  EditBusinessResult? _saved;

  Future<void> _openEditProfile(BusinessProfile profile) async {
    final tenantId =
        ref.read(tenantContextProvider).valueOrNull?.tenantId ?? profile.id;
    final result = await Navigator.of(context).push<EditBusinessResult>(
      MaterialPageRoute(
        builder: (_) => EditBusinessScreen(
          profile: profile,
          tenantId: tenantId,
          saver: SupabaseBusinessSaver(supabase),
        ),
      ),
    );
    if (result == null || !mounted) return;
    ref.invalidate(businessProfileProvider);
    setState(() => _saved = result);
  }

  /// Address, as drawn: the parts on three lines (landmark greyed), or an
  /// older shop's one line with "City and PIN code not added".
  Widget _addressFact(BusinessProfile profile) {
    final lines = addressReadLines(profile);
    final line = (profile.address ?? '').trim();
    final valueStyle = Bl.tight(13.5, w: FontWeight.w600, ls: 0, h: 1.4);
    final Widget value = lines != null
        ? Text.rich(
            TextSpan(children: [
              TextSpan(text: lines.first),
              if (lines.landmark.isNotEmpty)
                TextSpan(
                    text: '\n${lines.landmark}',
                    style: valueStyle.copyWith(
                        color: _grey, fontWeight: FontWeight.w500)),
              if (lines.last.isNotEmpty) TextSpan(text: '\n${lines.last}'),
            ]),
            textAlign: TextAlign.right,
            style: valueStyle)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(line.isEmpty ? 'Not set' : line,
                  textAlign: TextAlign.right, style: valueStyle),
              if (profile.hasAddressParts && line.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text('City and PIN code not added',
                      textAlign: TextAlign.right,
                      style: Bl.inter(12, c: _grey)),
                ),
            ],
          );
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 9),
      decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: Color(0xFFECEBE9)))),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 84,
            child: Text('Address',
                style: Bl.inter(13, w: FontWeight.w500, c: _grey)),
          ),
          Expanded(child: value),
        ],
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
          Widget? trailing,
          VoidCallback? onTap,
          bool last = false}) {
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
                color: Bl.white, borderRadius: BorderRadius.circular(11)),
            child: BlIcon(icon, size: 17, color: Bl.ink3),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: Bl.tight(14.5, w: FontWeight.w600)),
                if (sub != null) ...[
                  const SizedBox(height: 1),
                  Text(sub,
                      maxLines: 2,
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
        ? row
        : Semantics(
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
    // Only once the server has answered for the owner (feature-detected).
    final backup = ref.watch(backupStatusProvider).valueOrNull?.status;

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
                  if (_saved != null)
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                          color: Bl.greenSoft,
                          borderRadius: BorderRadius.circular(14)),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Icon(Icons.check_circle_outline,
                              size: 18, color: Color(0xFF0F6B31)),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text.rich(
                              _saved == EditBusinessResult.address
                                  ? const TextSpan(children: [
                                      TextSpan(
                                          text: 'Address saved. ',
                                          style: TextStyle(
                                              fontWeight: FontWeight.w600)),
                                      TextSpan(
                                          text:
                                              'New bills and reprints show this address.'),
                                    ])
                                  : const TextSpan(
                                      text: 'Business details saved.',
                                      style: TextStyle(
                                          fontWeight: FontWeight.w600)),
                              style: Bl.inter(13,
                                  c: const Color(0xFF0F6B31), h: 1.45),
                            ),
                          ),
                        ],
                      ),
                    ),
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
                                  _addressFact(profile),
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
                  if (backup != null)
                    _group('Data', [
                      _row(
                        icon: BlIcons.doc,
                        title: 'Backup',
                        sub: backup.needsFreshBackup
                            ? 'Download a new backup on the web'
                            : 'Taken and restored on the web',
                        last: true,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (backup.needsFreshBackup) ...[
                              BlStatusPill.yellow('New backup needed'),
                              const SizedBox(width: 6),
                            ],
                            chevron,
                          ],
                        ),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                              builder: (_) => const BackupScreen()),
                        ),
                      ),
                    ]),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                    child: BlButton('Check for updates',
                        kind: BlButtonKind.soft,
                        onTap: () => AutoUpdater.instance
                            .checkForUpdate(context, verbose: true)),
                  ),
                  Center(
                    child: BlTap(
                      onTap: () async => await supabase.auth.signOut(),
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
