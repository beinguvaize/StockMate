// The "take a fresh backup" notice on the phone: read-only.
//
// The verdict is the server's (backup_status, migration
// 20261203_shop_backup_records.sql), which applies restore's own rule. The
// phone takes no backup and restores nothing; it reads the answer, shows it,
// and keeps the per-login "Remind me tomorrow" on the device.
//
// Feature-detected: on a database without backup_status (production until the
// migration lands), or for a login that is not the shop's owner, the result is
// null and nothing new is shown. No extra log line either.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// One recorded backup, as the server lists it.
class BackupRecord {
  final DateTime? takenAt;
  final String kind; // 'download' | 'drive'
  final int? format;
  final String? ref;
  final bool restorable;
  const BackupRecord(
      {required this.takenAt,
      required this.kind,
      this.format,
      this.ref,
      required this.restorable});

  bool get isDrive => kind == 'drive';

  factory BackupRecord.fromJson(Map<String, dynamic> j) => BackupRecord(
        takenAt: DateTime.tryParse('${j['taken_at'] ?? ''}')?.toLocal(),
        kind: '${j['kind'] ?? ''}',
        format: (j['format'] as num?)?.toInt(),
        ref: j['ref'] as String?,
        restorable: j['restorable'] == true,
      );
}

/// What backup_status answered. Only the fields the phone shows.
class BackupStatus {
  final bool needsFreshBackup;
  final DateTime? lastRestorableAt;
  final String? lastRestorableKind;
  final List<BackupRecord> backups;
  const BackupStatus(
      {required this.needsFreshBackup,
      this.lastRestorableAt,
      this.lastRestorableKind,
      this.backups = const []});

  bool get hasOld => backups.any((b) => !b.restorable);

  factory BackupStatus.fromJson(Map<String, dynamic> j) => BackupStatus(
        needsFreshBackup: j['needs_fresh_backup'] == true,
        lastRestorableAt:
            DateTime.tryParse('${j['last_restorable_at'] ?? ''}')?.toLocal(),
        lastRestorableKind: j['last_restorable_kind'] as String?,
        backups: [
          for (final b in (j['backups'] as List? ?? const []))
            if (b is Map) BackupRecord.fromJson(Map<String, dynamic>.from(b)),
        ],
      );
}

/// Either the server's answer or the real reason it could not be read.
class BackupStatusResult {
  final BackupStatus? status;
  final String? error;
  const BackupStatusResult.ok(BackupStatus this.status) : error = null;
  const BackupStatusResult.failed(String this.error) : status = null;
}

/// Server has no backup_status (PGRST202 / 42883), or refused a non-owner.
/// Both mean "this feature is not here for you": show nothing.
bool isBackupStatusAbsent(Object e) {
  if (e is! PostgrestException) return false;
  final code = (e.code ?? '').toUpperCase();
  if (code == 'PGRST202' || code == '42883') return true;
  final m = e.message;
  if (RegExp(r'could not find the function|function .* does not exist',
          caseSensitive: false)
      .hasMatch(m)) {
    return true;
  }
  return m.contains('RESTORE_FORBIDDEN');
}

/// The words for a status that could not be read.
String backupStatusReason(Object e) {
  switch (classifyFailure(e)) {
    case FailureKind.transport:
      return 'Could not reach bookledger. Check the internet and try again.';
    case FailureKind.auth:
      return 'Your sign-in has expired. Sign out and sign in again.';
    case FailureKind.refused:
      final m = e is PostgrestException ? e.message : '$e';
      return 'The server would not give the backup list: $m';
  }
}

/// Turns one call into a result. Null = feature absent: show nothing.
Future<BackupStatusResult?> readBackupStatus(
    Future<dynamic> Function() call) async {
  dynamic data;
  try {
    data = await call();
  } catch (e) {
    if (isBackupStatusAbsent(e)) return null;
    debugPrint('[backup] status failed: $e');
    return BackupStatusResult.failed(backupStatusReason(e));
  }
  if (data is! Map) {
    debugPrint('[backup] status answer not a map: $data');
    return const BackupStatusResult.failed(
        'The server sent an answer this app cannot read.');
  }
  try {
    return BackupStatusResult.ok(
        BackupStatus.fromJson(Map<String, dynamic>.from(data)));
  } catch (e) {
    debugPrint('[backup] status answer unreadable: $e');
    return BackupStatusResult.failed(
        'The server sent an answer this app cannot read: $e');
  }
}

/// The RPC itself; overridden in tests.
final backupStatusCallProvider =
    Provider<Future<dynamic> Function(String tenantId)>((ref) =>
        (tenantId) => supabase
            .rpc('backup_status', params: {'p_tenant_id': tenantId}));

/// The shop this login owns, or null (not loaded yet, or not the owner).
final backupOwnerTenantProvider = Provider<String?>((ref) => ref.watch(
    tenantContextProvider.select(
        (a) => a.valueOrNull?.isOwner == true ? a.valueOrNull!.tenantId : null)));

/// One call when Home first needs it; again only when [RealtimeSync.resume]
/// decides a resume syncs (same 30 s pacing), or the Backup screen's retry.
/// No timer, no poll.
final backupStatusProvider = FutureProvider<BackupStatusResult?>((ref) async {
  final tenantId = ref.watch(backupOwnerTenantProvider);
  if (tenantId == null) return null;
  final call = ref.read(backupStatusCallProvider);
  return readBackupStatus(() => call(tenantId));
});

// ── Remind me tomorrow ─────────────────────────────────────────────────────
// Per login and per shop, on this device. Hides the card for the rest of the
// day it was pressed; the next day it is back, until a fresh backup exists.

String backupSnoozeKey(String? userId, String? tenantId) =>
    'bl_backup_notice_snooze:${userId ?? 'anon'}:${tenantId ?? ''}';

String dayKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// The day "Remind me tomorrow" was pressed for this login and shop, or null.
final backupSnoozeProvider = FutureProvider<String?>((ref) async {
  final userId = ref.watch(userIdProvider);
  final tenantId = ref.watch(backupOwnerTenantProvider);
  if (tenantId == null) return null;
  try {
    final p = await SharedPreferences.getInstance();
    return p.getString(backupSnoozeKey(userId, tenantId));
  } catch (_) {
    return null;
  }
});

Future<void> snoozeBackupNotice(WidgetRef ref, {DateTime? now}) async {
  final userId = ref.read(userIdProvider);
  final tenantId = ref.read(backupOwnerTenantProvider);
  try {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        backupSnoozeKey(userId, tenantId), dayKey(now ?? DateTime.now()));
  } catch (e) {
    debugPrint('[backup] could not save "remind me tomorrow": $e');
  }
  ref.invalidate(backupSnoozeProvider);
}

/// Show the Home card? Only with an answer that says so, not snoozed today.
bool showFreshBackupCard(BackupStatusResult? r, String? snoozedOn,
        {DateTime? now}) =>
    r?.status?.needsFreshBackup == true &&
    snoozedOn != dayKey(now ?? DateTime.now());

// ── words ──────────────────────────────────────────────────────────────────

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
];

/// "Today, 4:12 pm" / "26 Nov, 9:40 pm" / "26 Nov 2025, 9:40 pm".
String backupWhen(DateTime? d, {DateTime? now}) {
  if (d == null) return 'Unknown time';
  final n = now ?? DateTime.now();
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final time =
      '$h:${d.minute.toString().padLeft(2, '0')} ${d.hour < 12 ? 'am' : 'pm'}';
  if (dayKey(d) == dayKey(n)) return 'Today, $time';
  final day = '${d.day} ${_months[d.month - 1]}';
  return d.year == n.year ? '$day, $time' : '$day ${d.year}, $time';
}

String backupSource(BackupRecord b) =>
    b.isDrive ? 'Google Drive · nightly' : 'Downloaded on the web';
