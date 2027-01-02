// One sync control (phone canvas row "One sync control and sheet",
// boards phsync-01 … phsync-06): what the Dashboard line, the tab pill and
// the sync sheet all say, worked out once from what the phone already knows.
//
//   notSent    the server refused bills or payments (red, wins over all)
//   clockWrong the phone's date is behind: new bills refused (amber, phoff-08)
//   syncing    a Sync now / Send now is running (amber)
//   billsHeld  bills waiting under Send my bills (amber)
//   offline    no internet. With a saved online check the days left show
//              (phoff-01 … 04): grey above 7, amber at 7 or fewer. Without
//              one: grey with nothing waiting, amber with changes
//   waiting    changes saved on the phone, not on the server yet (amber)
//   upToDate   nothing waiting
//
// Nothing here sends, decides what is sent, or touches money. The two
// actions (Sync now, Send now) call what already existed: SyncService.sync
// and BillSender.flushNow, plus the lists' own refresh round.

import 'package:drift/drift.dart' hide Column;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/auth/offline_allowance.dart' show GraceInfo;
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/design/bl_tokens.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_modes.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart' show minutesSince, minutesUntil;
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;

enum SyncControlKind { notSent, clockWrong, syncing, billsHeld, offline, waiting, upToDate }

/// The four colours of the control (board phsync-03).
enum SyncTone { grey, green, amber, red }

extension SyncToneColors on SyncTone {
  /// The dot.
  Color get dot => switch (this) {
        SyncTone.grey => const Color(0xFFB8BCC2),
        SyncTone.green => Bl.green,
        SyncTone.amber => Bl.amber,
        SyncTone.red => Bl.red,
      };

  /// The Dashboard line's words.
  Color get lineText => switch (this) {
        SyncTone.grey || SyncTone.green => Bl.mute,
        SyncTone.amber => Bl.amberDeep,
        SyncTone.red => Bl.redDeep,
      };

  /// The tab pill (`.sy`, `.sy.am`, `.sy.rd`, `.sy.off`).
  Color get pillBg => switch (this) {
        SyncTone.green => Bl.well,
        SyncTone.grey => const Color(0xFFEFEEEC),
        SyncTone.amber => const Color(0xFFFDF1DF),
        SyncTone.red => const Color(0xFFFEECEC),
      };

  Color get pillText => switch (this) {
        SyncTone.green => Bl.ink,
        SyncTone.grey => const Color(0xFF3A3F45),
        SyncTone.amber => const Color(0xFF8A4B06),
        SyncTone.red => Bl.redDeep,
      };
}

/// Everything the control shows. Built by [SyncControlState.of]; pure, so
/// each state is tested without a database.
class SyncControlState {
  const SyncControlState._({
    required this.kind,
    required this.offline,
    required this.refused,
    required this.refusedBills,
    required this.waitingBills,
    required this.pending,
    required this.syncMode,
    required this.sendMode,
    required this.lastRefresh,
    required this.now,
    required this.nextSendAt,
    required this.role,
    required this.showingSavedFigures,
    required this.grace,
  });

  final SyncControlKind kind;

  /// The offline allowance while offline (null online or before the first
  /// online check).
  final GraceInfo? grace;
  final bool offline;

  /// Jobs the server refused, and how many of them are bills.
  final int refused;
  final int refusedBills;

  /// Bills held on purpose (Send my bills).
  final int waitingBills;

  /// Changes owed to the network, not counting [waitingBills].
  final int pending;

  final SyncMode syncMode;
  final SendBillsMode sendMode;
  final DateTime? lastRefresh;
  final DateTime now;
  final DateTime? nextSendAt;

  /// "Owner", "Staff" … (empty when unknown).
  final String role;

  /// The Dashboard is showing its saved copy (it could not read the server).
  final bool showingSavedFigures;

  factory SyncControlState.of({
    required bool offline,
    required int refused,
    required int refusedBills,
    required int waitingBills,
    required int pending,
    required bool syncing,
    required SyncMode syncMode,
    required SendBillsMode sendMode,
    required DateTime? lastRefresh,
    required DateTime now,
    DateTime? nextSendAt,
    String role = '',
    bool showingSavedFigures = false,
    GraceInfo? grace,
    bool clockWrong = false,
  }) {
    final g = offline ? grace : null;
    final kind = refused > 0
        ? SyncControlKind.notSent
        : clockWrong
            ? SyncControlKind.clockWrong
        : syncing
            ? SyncControlKind.syncing
            : g != null
                ? SyncControlKind.offline
            : waitingBills > 0
                ? SyncControlKind.billsHeld
                : offline
                    ? SyncControlKind.offline
                    : pending > 0
                        ? SyncControlKind.waiting
                        : SyncControlKind.upToDate;
    return SyncControlState._(
      kind: kind,
      offline: offline,
      refused: refused,
      refusedBills: refusedBills.clamp(0, refused),
      waitingBills: waitingBills,
      pending: pending,
      syncMode: syncMode,
      sendMode: sendMode,
      lastRefresh: lastRefresh,
      now: now,
      nextSendAt: nextSendAt,
      role: role,
      showingSavedFigures: showingSavedFigures,
      grace: g,
    );
  }

  /// Everything still on this phone (held bills and the network queue).
  int get totalWaiting => pending + waitingBills;

  SyncTone get tone => switch (kind) {
        SyncControlKind.notSent => SyncTone.red,
        SyncControlKind.clockWrong => SyncTone.amber,
        // Days left: amber at 7 or fewer (the last day too), never red.
        SyncControlKind.offline when grace != null =>
          grace!.warn ? SyncTone.amber : SyncTone.grey,
        SyncControlKind.syncing ||
        SyncControlKind.billsHeld ||
        SyncControlKind.waiting =>
          SyncTone.amber,
        SyncControlKind.offline => pending > 0 ? SyncTone.amber : SyncTone.grey,
        SyncControlKind.upToDate =>
          showingSavedFigures ? SyncTone.amber : (_timedLine ? SyncTone.grey : SyncTone.green),
      };

  /// Up to date in Every 10 minutes / Every hour with a known refresh time:
  /// the line says "Updated N min ago" on a grey dot.
  bool get _timedLine =>
      (syncMode == SyncMode.tenMinutes || syncMode == SyncMode.hour) && lastRefresh != null;

  String get _notSentWords => refusedBills == refused
      ? SyncStrings.billsNotSent(refused)
      : SyncStrings.changesNotSent(refused);

  String get _held {
    final n = SyncStrings.billsWaiting(waitingBills);
    if (offline) return '$n · ${SyncStrings.noInternet}';
    final at = nextSendAt;
    return at == null ? n : '$n · ${SyncStrings.sendsIn(minutesUntil(at, now))}';
  }

  /// The Dashboard line under the shop name (without the arrow).
  String get lineText => switch (kind) {
        SyncControlKind.notSent => _notSentWords,
        SyncControlKind.clockWrong => SyncStrings.dateLooksWrong,
        SyncControlKind.offline when grace != null => grace!.lastDay
            ? SyncStrings.offlineLastDayUntil(SyncStrings.clockTime(expiresAt!))
            : SyncStrings.offlineDaysLeft(grace!.daysLeft),
        SyncControlKind.syncing => SyncStrings.syncing,
        SyncControlKind.billsHeld => _held,
        SyncControlKind.offline =>
          pending > 0 ? SyncStrings.offlineWaiting(pending) : SyncStrings.offline,
        SyncControlKind.waiting => SyncStrings.waitingToSend(pending),
        SyncControlKind.upToDate => _withRole(showingSavedFigures
            ? SyncStrings.savedFigures
            : _timedLine
                ? SyncStrings.updatedAgo(minutesSince(lastRefresh!, now))
                : SyncStrings.synced),
      };

  String _withRole(String s) => role.isEmpty ? s : '$role · $s';

  /// The tab pill's words.
  String get pillText => switch (kind) {
        SyncControlKind.notSent => _notSentWords,
        SyncControlKind.clockWrong => SyncStrings.dateLooksWrong,
        SyncControlKind.offline when grace != null => grace!.lastDay
            ? SyncStrings.offlineLastDay
            : (!grace!.warn && totalWaiting > 0)
                ? SyncStrings.offlineWaiting(totalWaiting)
                : SyncStrings.offlineDays(grace!.daysLeft),
        SyncControlKind.syncing => SyncStrings.syncing,
        SyncControlKind.billsHeld => SyncStrings.billsWaiting(waitingBills),
        SyncControlKind.offline =>
          pending > 0 ? SyncStrings.offlineWaiting(pending) : SyncStrings.offline,
        SyncControlKind.waiting => SyncStrings.toSend(pending),
        SyncControlKind.upToDate => SyncStrings.synced,
      };

  /// The sheet's heading.
  String get sheetTitle => switch (kind) {
        SyncControlKind.notSent => _notSentWords,
        SyncControlKind.clockWrong => SyncStrings.dateLooksWrongTitle,
        SyncControlKind.offline when grace != null => grace!.lastDay
            ? SyncStrings.offlineLastDay
            : grace!.warn
                ? SyncStrings.offlineDaysLeft(grace!.daysLeft)
                : SyncStrings.offline,
        SyncControlKind.syncing => SyncStrings.syncing,
        SyncControlKind.billsHeld => SyncStrings.billsWaiting(waitingBills),
        SyncControlKind.offline =>
          pending > 0 ? SyncStrings.offlineWaiting(pending) : SyncStrings.offline,
        SyncControlKind.waiting => SyncStrings.waitingToSend(pending),
        SyncControlKind.upToDate => SyncStrings.synced,
      };

  /// When the offline allowance runs out, local time (null without one).
  DateTime? get expiresAt =>
      grace == null ? null : DateTime.fromMillisecondsSinceEpoch(grace!.expiresAt);

  /// What a screen reader hears for the control.
  String get semanticsLabel => '${lineText.replaceAll(' · ', ', ')}. ${SyncStrings.openSync}';
}

// ── What the control reads ─────────────────────────────────────────────────

/// Refused jobs that are bills (process_sale): the rest are "changes".
final refusedBillCountProvider = StreamProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  return db
      .customSelect(
          "SELECT COUNT(*) AS c FROM sync_mutations "
          "WHERE rpc_name = 'process_sale' AND status = 'FAILED'",
          readsFrom: {db.syncMutations})
      .watchSingle()
      .map((r) => r.read<int>('c'));
});

/// A bill's own follow-ups (the amount received, a cancel) queue behind it as
/// jobs of their own. While the bill itself is still on this phone they are
/// part of it, not one more thing waiting: one bill is counted as 1.
const _followUpsSql = '''
  SELECT COUNT(*) AS c FROM sync_mutations f
  WHERE f.status IN ('PENDING','PROCESSING')
    AND ((f.action = 'update' AND f.target_table = 'sales') OR f.rpc_name = 'void_sale')
    AND COALESCE(json_extract(f.payload, '\$.id'), json_extract(f.payload, '\$.p_id')) IN (
      SELECT json_extract(b.payload, '\$.p_id') FROM sync_mutations b
      WHERE b.rpc_name = 'process_sale' AND b.status IN ('PENDING','PROCESSING'))''';

Selectable<int> _followUps(AppDatabase db) => db
    .customSelect(_followUpsSql, readsFrom: {db.syncMutations})
    .map((r) => r.read<int>('c'));

final billFollowUpCountProvider = StreamProvider<int>(
    (ref) => _followUps(ref.watch(databaseProvider)).watchSingle());

/// Where a bill made here stands in this phone's outbox.
enum BillOnPhone {
  /// Kept on purpose (Send my bills).
  held,

  /// Owed to the network.
  owed,

  /// The server said no.
  refused,

  /// The server has it.
  sent,
}

/// Null: there is no live job for the bill (withdrawn, or not made here).
final billOnPhoneProvider = StreamProvider.autoDispose.family<BillOnPhone?, String>((ref, saleId) {
  final db = ref.watch(databaseProvider);
  return db
      .customSelect(
          "SELECT status AS s, target_table AS t FROM sync_mutations "
          "WHERE rpc_name = 'process_sale' AND json_extract(payload, '\$.p_id') = ? "
          "ORDER BY id DESC LIMIT 1",
          variables: [Variable.withString(saleId)],
          readsFrom: {db.syncMutations})
      .watchSingleOrNull()
      .map((r) => switch (r?.read<String>('s')) {
            JobStatus.pending || JobStatus.processing =>
              r!.read<String>('t') == SyncService.kWaitingSaleTable
                  ? BillOnPhone.held
                  : BillOnPhone.owed,
            JobStatus.failed => BillOnPhone.refused,
            JobStatus.success => BillOnPhone.sent,
            _ => null,
          });
});

/// True while a Sync now from the sheet runs (Send now reads
/// [BillSender.isSending]).
final syncBusyProvider = StateProvider<bool>((ref) => false);

// ── The two actions ────────────────────────────────────────────────────────

/// What a Sync now came to, when it did not throw.
class SyncNowResult {
  const SyncNowResult(
      {required this.left, required this.reached, this.head, this.held = 0, this.clear = true});

  /// Changes still owed to the network afterwards (held bills not counted).
  final int left;

  /// Bills held on purpose, still on this phone.
  final int held;

  /// Nothing at all is left here: no job owed, held or refused.
  final bool clear;

  /// Whether the lists' refresh round reached the server.
  final bool reached;

  /// The support code for the oldest change still waiting (null when none).
  final ErrorResult? head;
}

/// Sync now and Send now, as the sheet calls them. Tests replace this.
class SyncActions {
  SyncActions(this._ref);
  final Ref _ref;

  /// Sync now: send what is owed (ignoring back-off, as Sales on this phone's
  /// Sync now does), then bring in the latest lists (what Refresh did).
  Future<SyncNowResult> syncNow() async {
    final busy = _ref.read(syncBusyProvider.notifier);
    busy.state = true;
    try {
      final svc = _ref.read(syncServiceProvider);
      await svc.sync(force: true);
      // RealtimeSync logs a failed round and keeps the lists as they were.
      final reached = await _ref.read(realtimeSyncProvider).syncNow();
      final owed = await svc.pendingCount();
      final held = await svc.waitingBillCount();
      final left = owed - held - (await _followUps(svc.db).getSingle());
      return SyncNowResult(
          left: left < 0 ? 0 : left,
          held: held,
          clear: owed == 0 && await svc.failedCount() == 0,
          reached: reached,
          head: left > 0 ? await headCode(svc) : null);
    } finally {
      busy.state = false;
    }
  }

  /// Send now: the existing Send now of bills held under Send my bills.
  Future<FlushResult> sendNow() => _ref.read(billSenderProvider).flushNow();

  /// The code for the oldest change still waiting (SYNC-01 / 02 / 04).
  static Future<ErrorResult?> headCode(SyncService svc) async {
    final db = svc.db;
    final row = await (db.select(db.syncMutations)
          ..where((t) =>
              t.status.isIn(const ['PENDING', 'PROCESSING']) &
              t.targetTable.equals(SyncService.kWaitingSaleTable).not())
          ..orderBy([(t) => OrderingTerm(expression: t.id)])
          ..limit(1))
        .getSingleOrNull();
    if (row == null) return null;
    return queuedCode(row.lastError);
  }

  /// Which SYNC- code a waiting change carries, from its stored error.
  static ErrorResult queuedCode(String? lastError) {
    final e = lastError ?? '';
    if (e.contains(kUnconfirmedMarker)) {
      return classifyQueued(QueuedState.unconfirmed, e);
    }
    if (e.startsWith('Sign in again')) return classifyQueued(QueuedState.auth, e);
    return classifyQueued(QueuedState.pending, e);
  }
}

final syncActionsProvider = Provider<SyncActions>((ref) => SyncActions(ref));
