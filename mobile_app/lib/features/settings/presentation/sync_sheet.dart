// The sync sheet (boards phsync-04 synced, phsync-05 not sent, phsync-06 bills
// waiting), opened by the Dashboard line and by the tab pill in every state.
//
// Built only from what existed: status, last updated, what is waiting, the
// two shop-wide settings (owner can change, staff see them locked), one main
// button (Sync now / Send now / Open Sales on this phone) and Sync
// diagnostics. A failed Sync now or Send now shows its reason with its
// support code; a change that may have reached the server is never called
// "not saved".

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/auth/offline_allowance.dart';
import 'package:mobile_app/core/auth/offline_guard.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart'
    show UnsyncedSalesSheet, refusedJobCountProvider;
import 'package:mobile_app/core/database/sync_service.dart' show FlushResult;
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show connectivityProvider, pendingSyncCountProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/bl_error_card.dart';
import 'package:mobile_app/core/errors/error_capture.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/errors/error_report.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_control.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:mobile_app/features/settings/presentation/sync_settings_sheets.dart';

/// The role word in front of "Updated …" ("Owner · Updated 2 min ago").
String syncRoleLabel(List<String> roles) {
  if (roles.contains('OWNER')) return 'Owner';
  if (roles.contains('GLOBAL_ADMIN')) return 'Admin';
  if (roles.contains('DRIVER')) return 'Driver';
  if (roles.contains('SALES')) return 'Sales';
  if (roles.contains('STAFF')) return 'Staff';
  return '';
}

/// The control's state from what the phone knows now. Used by the
/// Dashboard line, the tab pill and the sheet, so all three agree.
SyncControlState watchSyncControl(WidgetRef ref, {bool showingSavedFigures = false}) {
  final sender = ref.watch(billSenderProvider);
  final waitingBills = sender.pendingBillCount;
  final owed = ref.watch(pendingSyncCountProvider).asData?.value ?? 0;
  final followUps = ref.watch(billFollowUpCountProvider).asData?.value ?? 0;
  final settings = ref.watch(currentShopSyncSettingsProvider);
  final ctx = ref.watch(tenantContextProvider).valueOrNull;
  final limit = ref.watch(offlineLimitProvider);
  return SyncControlState.of(
    offline: ref.watch(connectivityProvider).asData?.value == ConnectivityResult.none,
    refused: ref.watch(refusedJobCountProvider).asData?.value ?? 0,
    refusedBills: ref.watch(refusedBillCountProvider).asData?.value ?? 0,
    waitingBills: waitingBills,
    pending: (owed - waitingBills - followUps).clamp(0, 1 << 30),
    syncing: ref.watch(syncBusyProvider) || sender.isSending,
    syncMode: settings.syncMode,
    sendMode: settings.sendBillsMode,
    lastRefresh: ref.watch(lastRefreshProvider).valueOrNull,
    now: ref.watch(minuteTickProvider).valueOrNull ?? DateTime.now(),
    nextSendAt: sender.nextSendAt,
    role: syncRoleLabel(ctx?.roles ?? const []),
    showingSavedFigures: showingSavedFigures,
    grace: limit.offlineGrace,
    clockWrong: limit.clockWrong,
  );
}

/// Before a NEW bill or payment: refused when the phone's date is behind the
/// latest time seen (phoff-08). Opens the sheet with the reason; true when
/// refused. Nothing is saved or sent, and nothing already queued is touched.
Future<bool> refusedForPhoneDate(BuildContext context, [WidgetRef? ref]) async {
  final ctl = ref != null
      ? ref.read(offlineLimitProvider.notifier)
      : ProviderScope.containerOf(context, listen: false).read(offlineLimitProvider.notifier);
  try {
    ctl.guardNewMoney();
    return false;
  } on PhoneDateWrong {
    await ctl.tick(); // the control and the sheet show it now, not next minute
    if (context.mounted) await SyncSheet.show(context);
    return true;
  }
}

/// The coloured dot, or the amber ring while syncing.
class SyncDot extends StatelessWidget {
  const SyncDot(this.state, {super.key, this.size = 6});
  final SyncControlState state;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (state.kind == SyncControlKind.syncing) {
      return SizedBox(
        key: const Key('sync-ring'),
        width: size + 3,
        height: size + 3,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: Bl.amber,
          backgroundColor: const Color(0xFFF3D9B3),
          // A still ring with reduced motion.
          value: MediaQuery.maybeDisableAnimationsOf(context) == true ? 0.25 : null,
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: state.tone.dot, shape: BoxShape.circle),
    );
  }
}

class SyncSheet extends ConsumerStatefulWidget {
  const SyncSheet({super.key});

  static Future<void> show(BuildContext context) => showBlSheet<void>(
        context: context,
        useRootNavigator: true,
        builder: (_) => const SyncSheet(),
      );

  @override
  ConsumerState<SyncSheet> createState() => _SyncSheetState();
}

/// What the last Sync now / Send now came to, shown above the buttons.
sealed class _Outcome {
  const _Outcome();
}

class _Done extends _Outcome {
  const _Done(this.text);
  final String text;
}

class _Coded extends _Outcome {
  const _Coded(this.code, this.text);
  final ErrorResult code;
  final String text;
}

class _Failed extends _Outcome {
  const _Failed(this.report, this.text);
  final ErrorReport report;
  final String text;
}

class _SyncSheetState extends ConsumerState<SyncSheet> {
  bool _running = false;
  _Outcome? _outcome;

  static const _syncIcon =
      '<path d="M20 11a8 8 0 00-14.9-3M4 4v4h4M4 13a8 8 0 0014.9 3M20 20v-4h-4"/>';
  static const _upIcon = '<path d="M12 19V5M6 11l6-6 6 6"/>';
  static const _pulseIcon = '<path d="M3 12h4l3-7 4 14 3-7h4"/>';
  static const _lockIcon =
      '<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 018 0v3"/>';

  String? _userId() {
    try {
      return supabase.auth.currentUser?.id;
    } catch (_) {
      return null; // not initialised (tests, offline start)
    }
  }

  Future<void> _fail(Object e, StackTrace st, String action, String noun) async {
    final report = await captureError(e, st,
        screen: 'Sync sheet',
        action: action,
        tenantId: ref.read(tenantContextProvider).valueOrNull?.tenantId,
        userId: _userId());
    if (!mounted) return;
    setState(() => _outcome = _Failed(
        report,
        plainMessage(report.result,
            noun: noun, checkWhere: 'Sales on this phone')));
  }

  Future<void> _syncNow() async {
    if (_running) return;
    setState(() {
      _running = true;
      _outcome = null;
    });
    try {
      final r = await ref.read(syncActionsProvider).syncNow();
      if (!mounted) return;
      setState(() {
        if (r.left > 0 && r.head != null) {
          _outcome = _Coded(
              r.head!,
              '${SyncStrings.stillWaiting(r.left)} '
              '${plainMessage(r.head!, noun: 'change', checkWhere: 'Sales on this phone')}');
        } else if (!r.reached) {
          _outcome = const _Done(SyncStrings.refreshFailed);
        } else if (r.clear) {
          _outcome = const _Done(SyncStrings.allSent);
        } else if (r.held > 0) {
          _outcome = _Done('${SyncStrings.billsWaiting(r.held)}.');
        }
      });
    } catch (e, st) {
      await _fail(e, st, 'Sync now', 'change');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _sendNow() async {
    if (_running) return;
    setState(() {
      _running = true;
      _outcome = null;
    });
    try {
      final FlushResult r = await ref.read(syncActionsProvider).sendNow();
      if (!mounted) return;
      // A refusal turns the whole sheet red by itself (it watches the
      // count); bills that could not go stay waiting, with the reason.
      setState(() => _outcome = r.notSent > 0
          ? _Coded(classifyQueued(QueuedState.pending, null), SyncStrings.notSentReason)
          : null);
    } catch (e, st) {
      await _fail(e, st, 'Send now', 'bill');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  void _openSalesOnPhone() {
    final nav = Navigator.of(context);
    nav.pop();
    UnsyncedSalesSheet.show(nav.context);
  }

  void _openDiagnostics() {
    final nav = Navigator.of(context);
    nav.pop();
    nav.push(MaterialPageRoute(builder: (_) => const SyncDiagnosticsScreen()));
  }

  static String _clock(DateTime t) {
    final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
    return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'am' : 'pm'}';
  }

  Widget _row(String label, Widget value,
      {Key? key, VoidCallback? onTap, String? semantics, bool chevron = false, bool locked = false}) {
    final row = Container(
      constraints: const BoxConstraints(minHeight: 48),
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: Bl.sep))),
      child: Row(children: [
        Text(label, style: Bl.inter(14, w: FontWeight.w500, c: const Color(0xFF55595F))),
        const SizedBox(width: 10),
        Expanded(child: Align(alignment: Alignment.centerRight, child: value)),
        if (chevron) ...[
          const SizedBox(width: 4),
          const BlIcon(BlIcons.chevronRight, size: 15, color: Color(0xFF9AA0A6)),
        ],
        if (locked) ...[
          const SizedBox(width: 6),
          const BlIcon(_lockIcon, size: 15, color: Color(0xFFA8ADB4)),
        ],
      ]),
    );
    return Semantics(
      key: key,
      button: onTap != null,
      label: semantics,
      excludeSemantics: semantics != null,
      child: onTap == null ? row : BlTap(onTap: onTap, child: row),
    );
  }

  Text _value(String v, {Color c = Bl.ink, Key? key}) => Text(v,
      key: key,
      textAlign: TextAlign.right,
      style: Bl.tight(14, w: FontWeight.w600, c: c).copyWith(
          fontFeatures: const [FontFeature.tabularFigures()]));

  Widget _banner({required bool red, required String title, required String body, Key? key}) =>
      Container(
        key: key ?? Key(red ? 'sync-sheet-refused' : 'sync-sheet-held'),
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
        decoration: BoxDecoration(
          color: red ? const Color(0xFFFFF7F7) : const Color(0xFFFDF1DF),
          borderRadius: BorderRadius.circular(16),
          border: red ? Border.all(color: const Color(0xFFF5C2C2)) : null,
        ),
        child: Semantics(
          container: true,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                style: Bl.tight(14.5,
                    w: FontWeight.w600,
                    c: red ? Bl.redDeep : const Color(0xFF8A4B06))),
            const SizedBox(height: 2),
            Text(body,
                style: Bl.inter(13,
                    w: FontWeight.w500,
                    h: 1.42,
                    c: red ? const Color(0xFF7F1D1D) : const Color(0xFF6B3F06))),
          ]),
        ),
      );

  Widget? _outcomeView(bool online) {
    final o = _outcome;
    if (o == null) return null;
    return switch (o) {
      _Done(:final text) => Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Semantics(
            liveRegion: true,
            child: Text(text,
                key: const Key('sync-sheet-outcome'),
                style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.body, h: 1.45)),
          ),
        ),
      _Coded(:final code, :final text) => Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Semantics(
            liveRegion: true,
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              BlCodeChip(code.chip),
              const SizedBox(width: 8),
              Expanded(
                child: Text(text,
                    key: const Key('sync-sheet-outcome'),
                    style: Bl.inter(12.5,
                        w: FontWeight.w500, c: outcomeColor(code.outcome), h: 1.45)),
              ),
            ]),
          ),
        ),
      _Failed(:final report, :final text) => BlErrorCard(
          key: const Key('sync-sheet-error'),
          report: report,
          message: text,
          online: online,
          actions: const [],
          margin: const EdgeInsets.only(top: 12),
        ),
    };
  }

  /// "Without internet  NEW" (phoff-01, phoff-03): the days left, amber at
  /// 7 or fewer, a time on the last day.
  Widget _withoutInternetRow(GraceInfo g, DateTime until) {
    final value = g.lastDay
        ? SyncStrings.lastDayUntil(SyncStrings.clockTime(until))
        : SyncStrings.daysLeft(g.daysLeft);
    final restart = graceDaysFor(ref.read(offlineLimitProvider).check?.plan,
        ref.read(offlineLimitProvider).check?.status);
    final sub = g.warn
        ? SyncStrings.untilWhen(SyncStrings.dayMonthTime(until))
        : SyncStrings.withoutInternetSub(SyncStrings.dayMonth(until), restart);
    return Semantics(
      key: const Key('sync-sheet-without-internet'),
      label: '${SyncStrings.withoutInternet}, $value. $sub',
      excludeSemantics: true,
      child: Container(
        constraints: const BoxConstraints(minHeight: 52),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFFF6F9FF),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Text(SyncStrings.withoutInternet,
                    style: Bl.inter(14, w: FontWeight.w500, c: const Color(0xFF55595F))),
                Container(
                  margin: const EdgeInsets.only(left: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                  decoration: BoxDecoration(
                      color: const Color(0xFFE4EEFF), borderRadius: BorderRadius.circular(999)),
                  child: Text('NEW',
                      style: Bl.tight(9.5, w: FontWeight.w700, ls: 0.05, c: const Color(0xFF1D4E9E))),
                ),
              ]),
              const SizedBox(height: 1),
              Text(sub, style: Bl.inter(11.5, c: Bl.mute, h: 1.35)),
            ]),
          ),
          const SizedBox(width: 8),
          _value(value,
              key: const Key('sync-sheet-days-left'), c: g.warn ? Bl.amberDeep : Bl.ink),
        ]),
      ),
    );
  }

  Future<void> _clockTryAgain() async {
    if (_running) return;
    setState(() {
      _running = true;
      _outcome = null;
    });
    final ctl = ref.read(offlineLimitProvider.notifier);
    try {
      await ctl.tick();
      // Online, one check resets the latest time seen (the desktop rule).
      if (ref.read(offlineLimitProvider).clockWrong && !watchOffline(ref)) {
        await ctl.checkNow();
      }
    } catch (e, st) {
      await _fail(e, st, 'Check the date', 'change');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  bool watchOffline(WidgetRef ref) =>
      ref.read(connectivityProvider).asData?.value == ConnectivityResult.none;

  /// phoff-08: only new bills and payments are blocked; reading carries on.
  Widget _clockWrongView(SyncControlState s) {
    final limit = ref.watch(offlineLimitProvider);
    final phone = DateTime.fromMillisecondsSinceEpoch(limit.now == 0
        ? DateTime.now().millisecondsSinceEpoch
        : limit.now);
    final seen = DateTime.fromMillisecondsSinceEpoch(
        limit.maxSeen > (limit.check?.validatedAt ?? 0) ? limit.maxSeen : limit.check!.validatedAt);
    final outcome = _outcomeView(!s.offline);
    return Column(
      key: const Key('sync-sheet'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          label: s.sheetTitle,
          excludeSemantics: true,
          child: Padding(
            padding: const EdgeInsets.only(left: 2, top: 2),
            child: Row(children: [
              SyncDot(s, size: 8),
              const SizedBox(width: 8),
              Expanded(
                child: Text(s.sheetTitle,
                    key: const Key('sync-sheet-title'),
                    style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)),
              ),
            ]),
          ),
        ),
        _banner(
            red: false,
            key: const Key('sync-sheet-date-wrong'),
            title: SyncStrings.dateWrongBannerTitle,
            body: SyncStrings.dateWrongBannerBody),
        const SizedBox(height: 12),
        _row(SyncStrings.dateOnPhone,
            _value(SyncStrings.dayMonthYear(phone), c: Bl.amberDeep),
            semantics: '${SyncStrings.dateOnPhone}, ${SyncStrings.dayMonthYear(phone)}'),
        _row(SyncStrings.lastTimeSeen, _value(SyncStrings.dayMonthYearTime(seen)),
            semantics: '${SyncStrings.lastTimeSeen}, ${SyncStrings.dayMonthYearTime(seen)}'),
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(SyncStrings.dateSettingsHint, style: Bl.inter(12, c: Bl.body, h: 1.45)),
        ),
        ?outcome,
        const SizedBox(height: 14),
        BlButton(SyncStrings.tryAgain,
            key: const Key('sync-sheet-date-try-again'),
            height: 48,
            loading: _running,
            onTap: _clockTryAgain),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = watchSyncControl(ref);
    final canChange = canChangeShopSettings(ref.watch(tenantContextProvider).valueOrNull);
    final online = !s.offline;
    final busy = _running || s.kind == SyncControlKind.syncing;

    final last = s.lastRefresh;
    final lastLocal = last?.toLocal();
    final nowLocal = s.now.toLocal();
    final lastToday = lastLocal != null &&
        lastLocal.year == nowLocal.year &&
        lastLocal.month == nowLocal.month &&
        lastLocal.day == nowLocal.day;
    final lastText = lastLocal == null
        ? SyncStrings.notYet
        : lastToday
            ? '${_clock(lastLocal)} · ${SyncStrings.updatedAgo(minutesSince(last!, s.now)).replaceFirst('Updated ', '')}'
            : SyncStrings.dayMonthTime(lastLocal);
    if (s.kind == SyncControlKind.clockWrong) return _clockWrongView(s);
    final g = s.grace;
    final until = s.expiresAt;

    final waitingText = s.totalWaiting > 0 && s.pending == 0
        ? SyncStrings.billsCount(s.waitingBills)
        : '${s.totalWaiting}';

    final syncValue = SyncStrings.syncLabel(s.syncMode);
    final sendValue = SyncStrings.sendValue(s.sendMode);

    final Widget? mainButton;
    final diagnostics = BlButton(SyncStrings.syncDiagnostics,
        key: const Key('sync-sheet-diagnostics'),
        kind: BlButtonKind.soft,
        height: 48,
        leading: const BlIcon(_pulseIcon, size: 17),
        onTap: _openDiagnostics);
    switch (s.kind) {
      case SyncControlKind.notSent:
        mainButton = BlButton(SyncStrings.openSalesOnPhone,
            key: const Key('sync-sheet-open-sales'),
            kind: BlButtonKind.dangerSolid,
            height: 48,
            leading: const BlIcon(_pulseIcon, size: 17, color: Bl.white),
            onTap: _openSalesOnPhone);
      case SyncControlKind.billsHeld:
        mainButton = BlButton(
            online ? SyncStrings.sendNow : '${SyncStrings.sendNow} ${SyncStrings.needsInternet}',
            key: const Key('sync-sheet-send-now'),
            height: 48,
            loading: busy,
            leading: const BlIcon(_upIcon, size: 17, color: Bl.white),
            onTap: online ? _sendNow : null);
      case SyncControlKind.offline when g != null && !g.warn:
        mainButton = null; // phoff-01: nothing to do but connect
      case SyncControlKind.offline when g != null:
        mainButton = BlButton(SyncStrings.syncNow,
            key: const Key('sync-sheet-sync-now'),
            height: 48,
            loading: busy,
            leading: const BlIcon(_syncIcon, size: 17, color: Bl.white),
            onTap: _syncNow);
      default:
        mainButton = BlButton(
            online ? SyncStrings.syncNow : '${SyncStrings.syncNow} ${SyncStrings.needsInternet}',
            key: const Key('sync-sheet-sync-now'),
            height: 48,
            loading: busy,
            leading: const BlIcon(_syncIcon, size: 17, color: Bl.white),
            onTap: online ? _syncNow : null);
    }

    final heldMinutes = s.nextSendAt == null ? null : minutesUntil(s.nextSendAt!, s.now);
    final outcome = _outcomeView(online);

    return Column(
      key: const Key('sync-sheet'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          label: '${s.sheetTitle}. ${online ? SyncStrings.online : SyncStrings.noInternet2}',
          excludeSemantics: true,
          child: Padding(
            padding: const EdgeInsets.only(left: 2, top: 2),
            child: Row(children: [
              SyncDot(s, size: 8),
              const SizedBox(width: 8),
              Expanded(
                child: Text(s.sheetTitle,
                    key: const Key('sync-sheet-title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)),
              ),
              Text(online ? SyncStrings.online : SyncStrings.noInternet2,
                  style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.body)),
            ]),
          ),
        ),
        if (s.kind == SyncControlKind.notSent)
          _banner(red: true, title: SyncStrings.refusedTitle, body: SyncStrings.refusedBody)
        else if (g != null && g.warn && until != null)
          _banner(
              red: false,
              key: const Key('sync-sheet-connect-by'),
              title: SyncStrings.connectBy(g.lastDay
                  ? '${SyncStrings.clockTime(until)} today'
                  : SyncStrings.dayMonth(until)),
              body: SyncStrings.connectByBody)
        else if (s.kind == SyncControlKind.billsHeld)
          _banner(
              red: false,
              title: SyncStrings.heldTitle(heldMinutes, offline: s.offline),
              body: '${SyncStrings.sendLine(s.sendMode)} ${SyncStrings.heldNoPrint}'),
        const SizedBox(height: 12),
        _row(SyncStrings.lastUpdated, _value(lastText),
            semantics: '${SyncStrings.lastUpdated}, $lastText'),
        _row(
            SyncStrings.waitingRow,
            _value(waitingText,
                key: const Key('sync-sheet-waiting'),
                c: s.totalWaiting > 0 ? Bl.amberDeep : Bl.ink),
            semantics: '${SyncStrings.waitingRow}, $waitingText'),
        if (g != null && until != null) _withoutInternetRow(g, until),
        _row(
          SyncStrings.syncRow,
          _value(syncValue, c: canChange ? Bl.ink : Bl.body),
          key: const Key('sync-sheet-sync-row'),
          chevron: canChange,
          locked: !canChange,
          onTap: canChange ? () => SyncModeSheet.show(context) : null,
          semantics: canChange
              ? '${SyncStrings.syncRow}, $syncValue'
              : '${SyncStrings.syncRow}, $syncValue, ${SyncStrings.setByOwnerLocked}',
        ),
        _row(
          SyncStrings.sendRow,
          _value(sendValue, c: canChange ? Bl.ink : Bl.body),
          key: const Key('sync-sheet-send-row'),
          chevron: canChange,
          locked: !canChange,
          onTap: canChange ? () => SendBillsModeSheet.show(context) : null,
          semantics: canChange
              ? '${SyncStrings.sendRow}, $sendValue'
              : '${SyncStrings.sendRow}, $sendValue, ${SyncStrings.setByOwnerLocked}',
        ),
        if (!canChange)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(SyncStrings.lockedNote,
                key: const Key('sync-sheet-locked-note'),
                style: Bl.inter(12, c: Bl.body, h: 1.45)),
          ),
        if (s.kind == SyncControlKind.upToDate)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(SyncStrings.pullDownNote, style: Bl.inter(12, c: Bl.body, h: 1.45)),
          )
        else if (s.kind == SyncControlKind.offline && (g == null || !g.warn))
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(g == null ? SyncStrings.offlineNote : SyncStrings.offlineKeepsSaving,
                style: Bl.inter(12, c: Bl.body, h: 1.45)),
          ),
        ?outcome,
        const SizedBox(height: 14),
        if (mainButton != null) ...[mainButton, const SizedBox(height: 10)],
        diagnostics,
      ],
    );
  }
}
