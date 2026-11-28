import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/print/web_print_service.dart';
import 'package:mobile_app/features/settings/data/backup_status.dart';
import 'package:url_launcher/url_launcher.dart';

/// Shapes drawn on the backupnotice canvas frames.
class BackupIcons {
  BackupIcons._();
  static const download = '<path d="M12 4v11M7 10l5 5 5-5M5 20h14"/>';
  static const globe =
      '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 010 18M12 3a14 14 0 000 18"/>';
  static const file = '<path d="M14 3H6v18h12V7z"/><path d="M14 3v4h4"/>';
  static const cloud =
      '<path d="M7 18a4 4 0 01-.6-7.96A6 6 0 0118 9.5 4.25 4.25 0 0117.5 18z"/>';
  static const tick = '<path d="M5 12l5 5L20 7"/>';
}

const _cardBorder = Color(0xFFF7D9AE);
const _cardText = Color(0xFF7C3D06);
const _cardFoot = Color(0xFF9A5B12);
const _rowLine = Color(0xFFE6E5E3);
const _oldDate = Color(0xFF5E646C);
const _sub = Color(0xFF7A8088);
const _driveTile = Color(0xFFE3F5EA);
const _driveInk = Color(0xFF17663A);
const _doneInk = Color(0xFF0F6B31);

/// The web app's Backup page, in the browser. Returns false if nothing opened.
Future<bool> openWebBackup(BuildContext context) async {
  final uri = Uri.parse('${WebPrintService.baseUrl}/backup');
  var ok = false;
  try {
    ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (e) {
    debugPrint('[backup] could not open $uri: $e');
  }
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not open a browser. Go to $uri on the web.')));
  }
  return ok;
}

/// The amber "Download a new backup" message (backupnotice-01 / -02).
class FreshBackupNote extends StatelessWidget {
  /// Null on the Backup screen: there the dock carries the action.
  final VoidCallback? onOpenWeb;
  final VoidCallback? onSnooze;
  final VoidCallback? onTap;
  const FreshBackupNote({super.key, this.onOpenWeb, this.onSnooze, this.onTap});

  @override
  Widget build(BuildContext context) {
    final head = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 34,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: Bl.white, borderRadius: BorderRadius.circular(10)),
          child: const BlIcon(BackupIcons.download,
              size: 17, color: Bl.amberDeep),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Download a new backup',
                  style: Bl.tight(15, w: FontWeight.w700, ls: 0)),
              const SizedBox(height: 3),
              Text(
                  'This update changed how backups are saved. Backups taken before this update cannot be restored.',
                  style: Bl.inter(12.5, c: _cardText, h: 1.45)),
            ],
          ),
        ),
      ],
    );
    final body = Container(
      key: const ValueKey('fresh-backup-note'),
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Bl.amberSoft,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          onTap == null
              ? head
              : Semantics(
                  button: true,
                  label: 'Download a new backup. See your backups',
                  child: BlTap(onTap: onTap, child: head)),
          if (onOpenWeb != null || onSnooze != null) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (onOpenWeb != null)
                  BlTap(
                    label: 'Open on the web',
                    onTap: onOpenWeb,
                    child: Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                          color: Bl.amber,
                          borderRadius: BorderRadius.circular(999)),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const BlIcon(BackupIcons.globe,
                              size: 16, color: Bl.white),
                          const SizedBox(width: 6),
                          Text('Open on the web',
                              style: Bl.tight(13,
                                  w: FontWeight.w600, c: Bl.white, ls: 0)),
                        ],
                      ),
                    ),
                  ),
                if (onSnooze != null)
                  BlTap(
                    label: 'Remind me tomorrow',
                    onTap: onSnooze,
                    child: Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      alignment: Alignment.center,
                      child: Text('Remind me tomorrow',
                          style: Bl.tight(13,
                              w: FontWeight.w600, c: _cardText, ls: 0)),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text('Backups are downloaded on the web, at bookledger.in',
                style: Bl.inter(11.5, c: _cardFoot)),
          ],
        ],
      ),
    );
    return Semantics(container: true, liveRegion: false, child: body);
  }
}

/// Home's copy: owners only, only when the server says so, never on failure.
class FreshBackupHomeCard extends ConsumerWidget {
  const FreshBackupHomeCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final r = ref.watch(backupStatusProvider).valueOrNull;
    final snooze = ref.watch(backupSnoozeProvider);
    // Until the device answers, assume snoozed: no flash of a hidden card.
    if (snooze.isLoading) return const SizedBox.shrink();
    if (!showFreshBackupCard(r, snooze.valueOrNull)) {
      return const SizedBox.shrink();
    }
    return FreshBackupNote(
      onTap: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const BackupScreen())),
      onOpenWeb: () => openWebBackup(context),
      onSnooze: () => snoozeBackupNotice(ref),
    );
  }
}

/// Backup (backupnotice-02 / -03 / -04). View-only: the phone takes no backup
/// and restores nothing.
class BackupScreen extends ConsumerWidget {
  const BackupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(backupStatusProvider);
    final r = async.valueOrNull;
    final s = r?.status;

    final Widget content;
    if (async.isLoading && r == null) {
      content = const Center(
          child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2));
    } else if (r == null && async.hasError) {
      content = _Problem(
          reason: 'The backup list could not be read: ${async.error}',
          onRetry: () => ref.invalidate(backupStatusProvider));
    } else if (r == null) {
      // Server has no record of backups, or this login is not the owner.
      content = _Problem(
          reason: 'Backups are shown to the shop owner only, once the server keeps a record of them.',
          onRetry: null);
    } else if (s == null) {
      content = _Problem(
          reason: r.error!, onRetry: () => ref.invalidate(backupStatusProvider));
    } else {
      content = RefreshIndicator(
        color: Bl.amber,
        onRefresh: () async {
          ref.invalidate(backupStatusProvider);
          await ref.read(backupStatusProvider.future);
        },
        child: _List(status: s),
      );
    }

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Backup'),
            const Divider(height: 1, thickness: 1, color: Bl.sep),
            const SizedBox(height: 4),
            Expanded(child: content),
            if (s != null && s.needsFreshBackup)
              Container(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                decoration: const BoxDecoration(
                    color: Bl.white,
                    border: Border(top: BorderSide(color: Bl.sep))),
                child: BlButton('Open on the web to download',
                    height: 56,
                    fontSize: 15.5,
                    leading: const BlIcon(BackupIcons.globe,
                        size: 16, color: Bl.white),
                    onTap: () => openWebBackup(context)),
              ),
          ],
        ),
      ),
    );
  }
}

class _Problem extends StatelessWidget {
  final String reason;
  final VoidCallback? onRetry;
  const _Problem({required this.reason, required this.onRetry});

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Container(
            key: const ValueKey('backup-status-problem'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
                color: onRetry == null ? Bl.tile : Bl.redSoft,
                borderRadius: BorderRadius.circular(12)),
            child: Text(reason,
                style: Bl.inter(13,
                    c: onRetry == null ? Bl.body : Bl.redDeep, h: 1.45)),
          ),
          if (onRetry != null) ...[
            const SizedBox(height: 12),
            BlButton('Try again', kind: BlButtonKind.soft, onTap: onRetry),
          ],
          const SizedBox(height: 14),
          const _WebOnlyLine(),
        ],
      );
}

class _WebOnlyLine extends StatelessWidget {
  final EdgeInsets margin;
  const _WebOnlyLine({this.margin = EdgeInsets.zero});

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
            color: Bl.tile, borderRadius: BorderRadius.circular(12)),
        child: Text(
            'Backups are taken and restored on the web. This phone shows them only.',
            style: Bl.inter(12, c: Bl.body, h: 1.45)),
      );
}

class _List extends StatelessWidget {
  final BackupStatus status;
  const _List({required this.status});

  @override
  Widget build(BuildContext context) {
    final s = status;
    final rows = s.backups;
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        if (s.needsFreshBackup)
          const FreshBackupNote()
        else if (s.lastRestorableAt != null)
          _DoneLine(at: s.lastRestorableAt!),
        const _Eyebrow('Backups'),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Text('No backup has been recorded yet.',
                style: Bl.inter(13, c: Bl.body, h: 1.45)),
          )
        else
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
                color: Bl.white,
                border: Border.all(color: _rowLine),
                borderRadius: BorderRadius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Column(children: [
              for (var k = 0; k < rows.length; k++)
                _BackupRow(b: rows[k], last: k == rows.length - 1),
            ]),
          ),
        if (s.hasOld)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
            child: Text(
                'Older backups stay where they are. They are kept, not deleted; this version just cannot restore them.',
                style: Bl.inter(12, c: Bl.mute, h: 1.45)),
          ),
        const _WebOnlyLine(margin: EdgeInsets.fromLTRB(16, 14, 16, 0)),
      ],
    );
  }
}

class _Eyebrow extends StatelessWidget {
  final String text;
  const _Eyebrow(this.text);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 6),
        child: Text(text.toUpperCase(), style: Bl.eyebrow),
      );
}

class _DoneLine extends StatelessWidget {
  final DateTime at;
  const _DoneLine({required this.at});
  @override
  Widget build(BuildContext context) => Container(
        key: const ValueKey('backup-done'),
        margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
            color: Bl.greenSoft, borderRadius: BorderRadius.circular(14)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: BlIcon(BackupIcons.tick, size: 16, color: _doneInk),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text('New backup saved ${_lower(backupWhen(at))}.',
                  style: Bl.inter(13, w: FontWeight.w600, c: _doneInk, h: 1.45)),
            ),
          ],
        ),
      );
}

String _lower(String when) =>
    when.startsWith('Today') ? 'today${when.substring(5)}' : when;

Widget _sourceTile(BackupRecord b, {double size = 34, double radius = 10}) =>
    Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
          color: b.isDrive ? _driveTile : Bl.wellSoft,
          borderRadius: BorderRadius.circular(radius)),
      child: BlIcon(b.isDrive ? BackupIcons.cloud : BackupIcons.file,
          size: 16, color: b.isDrive ? _driveInk : Bl.ink3),
    );

class _BackupRow extends StatelessWidget {
  final BackupRecord b;
  final bool last;
  const _BackupRow({required this.b, required this.last});

  @override
  Widget build(BuildContext context) {
    final when = backupWhen(b.takenAt);
    final row = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: last
          ? null
          : const BoxDecoration(
              border: Border(bottom: BorderSide(color: Bl.sep))),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sourceTile(b),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(when,
                    style: Bl.tight(14.5,
                        w: FontWeight.w600,
                        c: b.restorable ? Bl.ink : _oldDate)),
                const SizedBox(height: 1),
                Text(backupSource(b), style: Bl.inter(12, c: _sub)),
                if (!b.restorable) ...[
                  const SizedBox(height: 4),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                        color: Bl.well,
                        borderRadius: BorderRadius.circular(999)),
                    child: Text('Old format · cannot be restored',
                        style: Bl.tight(10.5,
                            w: FontWeight.w600, c: Bl.body, ls: 0)),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
    if (b.restorable) {
      return Semantics(
          label: '$when. ${backupSource(b)}', excludeSemantics: true, child: row);
    }
    return Semantics(
      button: true,
      label: '$when. ${backupSource(b)}. Old format, cannot be restored',
      excludeSemantics: true,
      child: BlTap(onTap: () => showOldBackupSheet(context, b), child: row),
    );
  }
}

/// A tapped old backup (backupnotice-04): plain words, nothing happens.
Future<void> showOldBackupSheet(BuildContext context, BackupRecord b) =>
    showBlSheet<void>(
      context: context,
      builder: (ctx) => Column(
        key: const ValueKey('old-backup-sheet'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          const BlSheetTitle('Cannot be restored', divider: true),
          const SizedBox(height: 14),
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: Bl.amberSoft,
                    borderRadius: BorderRadius.circular(12)),
                child: BlIcon(b.isDrive ? BackupIcons.cloud : BackupIcons.file,
                    size: 16, color: Bl.amberDeep),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(backupWhen(b.takenAt),
                        style: Bl.tight(15, w: FontWeight.w600, ls: 0)),
                    Text(
                        '${b.isDrive ? 'Google Drive' : 'Downloaded on the web'} · saved before the update',
                        style: Bl.inter(12, c: _sub)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
              'An update changed how backups are saved. This backup was saved the old way, so bookledger cannot read it any more.',
              style: Bl.inter(14, c: Bl.ink2, h: 1.5)),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
                color: Bl.tile,
                border: Border.all(color: Bl.line),
                borderRadius: BorderRadius.circular(12)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 2),
                  child: BlIcon(BackupIcons.tick, size: 16, color: _oldDate),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(
                          text: 'Nothing was changed.',
                          style: Bl.inter(13,
                              w: FontWeight.w600, c: Bl.ink2, h: 1.45)),
                      const TextSpan(text: ' Your shop is exactly as it was.'),
                    ]),
                    style: Bl.inter(13, c: _oldDate, h: 1.45),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text('Download a new backup on the web and keep that one.',
              style: Bl.inter(14, c: Bl.ink2, h: 1.5)),
          const SizedBox(height: 16),
          BlButton('Close',
              kind: BlButtonKind.soft,
              height: 56,
              fontSize: 15.5,
              onTap: () => Navigator.of(ctx).pop()),
          const SizedBox(height: 8),
          BlButton('Open on the web',
              height: 56,
              fontSize: 15.5,
              onTap: () {
                Navigator.of(ctx).pop();
                openWebBackup(context);
              }),
        ],
      ),
    );
