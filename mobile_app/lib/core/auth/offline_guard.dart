// The phone's offline limit and subscription checks (phone canvas row
// "Phone offline limit and subscription checks (desktop rules)", boards
// phoff-01 … phoff-08), driven by the rules in offline_allowance.dart.
//
//   * Every successful online read of the shop (the tenant context from the
//     server, and a light re-check after a successful sync round, at most
//     hourly) saves plan, status, trial end and the time: the last online
//     check. The latest time seen is raised every minute.
//   * Offline, the days left show in the sync control; at day 0 the lock
//     screen replaces the app (offline only; online the check refreshes).
//   * A stopped shop (SUSPENDED / CANCELLED / EXPIRED) found at an online
//     check shows its status screen, but never in the middle of a bill:
//     wait for a safe moment, send what is waiting first, keep anything
//     unsent on the phone. Platform admins are exempt.
//   * The phone's clock more than 6 hours behind the latest time seen blocks
//     new bills and payments only. Nothing already queued is touched.
//
// No server or database change: the re-check reads tenants (plan, status,
// trial_end_date), the same row the tenant context already reads.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/auth/offline_allowance.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/errors/error_codes.dart' show ValidationFailure;
import 'package:mobile_app/core/print/web_print_service.dart' show appNavigatorKey;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_ui.dart' show lastRefreshProvider;
import 'package:mobile_app/main.dart' show syncServiceProvider;

/// A new bill or payment refused because the phone's date is behind the
/// latest time seen. Nothing was saved or sent (it is refused before the
/// queue), so "not sent" is the truth.
class PhoneDateWrong extends ValidationFailure {
  const PhoneDateWrong() : super(kPhoneDateWrongReason);
}

const kPhoneDateWrongReason =
    "This phone's date is earlier than the last time the app saw it. Set the "
    'correct date, then make the bill again.';

// ── Safe moment ────────────────────────────────────────────────────────────

/// Billing screens open now (New sale, van sale). A status screen or the
/// lock never replaces the app while one is open.
final ValueNotifier<int> billingScreensOpen = ValueNotifier<int>(0);

/// Dialogs and sheets open now (a payment, a checkout step).
class SafeMomentObserver extends NavigatorObserver {
  static final ValueNotifier<int> popupsOpen = ValueNotifier<int>(0);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) popupsOpen.value++;
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute && popupsOpen.value > 0) popupsOpen.value--;
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute && popupsOpen.value > 0) popupsOpen.value--;
  }
}

bool safeMomentNow() => billingScreensOpen.value == 0 && SafeMomentObserver.popupsOpen.value == 0;

// ── State ──────────────────────────────────────────────────────────────────

@immutable
class OfflineLimit {
  const OfflineLimit({
    this.check,
    this.now = 0,
    this.maxSeen = 0,
    this.offline = false,
    this.blocked,
    this.pendingBlock,
    this.lockShown = false,
    this.exempt = false,
  });

  final OfflineCheck? check;
  final int now;
  final int maxSeen;
  final bool offline;

  /// The stopping status now on screen (after a safe moment).
  final String? blocked;

  /// A stopping status found, waiting for a safe moment.
  final String? pendingBlock;

  /// The day-0 lock is on screen (it, too, waits for a safe moment).
  final bool lockShown;

  /// Platform admin: never stopped.
  final bool exempt;

  GraceInfo get grace => graceInfo(check, now, maxSeen);

  /// Day 0 while offline (online, the check refreshes instead).
  bool get lockDue => check != null && offline && grace.expired;

  /// The phone's date is behind: new bills and payments are refused.
  bool get clockWrong => check != null && grace.clockBack;

  /// Days left, shown while offline (null online or before a check).
  GraceInfo? get offlineGrace => offline && check != null ? grace : null;

  OfflineLimit copyWith({
    OfflineCheck? check,
    int? now,
    int? maxSeen,
    bool? offline,
    String? blocked,
    bool clearBlocked = false,
    String? pendingBlock,
    bool clearPending = false,
    bool? lockShown,
    bool? exempt,
  }) =>
      OfflineLimit(
        check: check ?? this.check,
        now: now ?? this.now,
        maxSeen: maxSeen ?? this.maxSeen,
        offline: offline ?? this.offline,
        blocked: clearBlocked ? null : (blocked ?? this.blocked),
        pendingBlock: clearPending ? null : (pendingBlock ?? this.pendingBlock),
        lockShown: lockShown ?? this.lockShown,
        exempt: exempt ?? this.exempt,
      );
}

/// The shop row as the server has it now: plan, status, trial_end_date.
typedef ShopStatusFetcher = Future<Map<String, dynamic>?> Function(String tenantId);

final shopStatusFetcherProvider = Provider<ShopStatusFetcher>((ref) => (tenantId) async {
      final row = await supabase
          .from('tenants')
          .select('plan, status, trial_end_date')
          .eq('id', tenantId)
          .maybeSingle()
          .timeout(const Duration(seconds: 15));
      return row == null ? null : Map<String, dynamic>.from(row);
    });

/// Before a status screen: send what is waiting (bills held under Send my
/// bills, then the queue). A failure keeps everything on the phone.
final sendWaitingBeforeStopProvider = Provider<Future<void> Function()>((ref) => () async {
      await ref.read(billSenderProvider).flushNow();
      await ref.read(syncServiceProvider).sync(force: true);
    });

/// The clock, so tests can move it.
final offlineClockProvider = Provider<int Function()>((ref) => () => DateTime.now().millisecondsSinceEpoch);

class OfflineLimitController extends StateNotifier<OfflineLimit> {
  OfflineLimitController(this._ref) : super(const OfflineLimit()) {
    _ref.listen<AsyncValue<TenantContext?>>(tenantContextProvider, (_, next) {
      final c = next.valueOrNull;
      if (c != null) unawaited(_onContext(c));
    }, fireImmediately: true);
    _ref.listen<AsyncValue<ConnectivityResult>>(connectivityProvider, (_, next) {
      final v = next.valueOrNull;
      if (v != null) {
        state = state.copyWith(offline: v == ConnectivityResult.none);
        _maybeLock();
      }
    }, fireImmediately: true);
    _ref.listen<AsyncValue<DateTime?>>(lastRefreshProvider, (_, next) {
      if (next.valueOrNull != null) unawaited(_backgroundCheck());
    });
    _timer = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(tick()));
    billingScreensOpen.addListener(_onSafeMaybe);
    SafeMomentObserver.popupsOpen.addListener(_onSafeMaybe);
    _installGuard();
  }

  final Ref _ref;
  Timer? _timer;
  String? _tenantId;
  bool _acting = false;

  int _clock() => _ref.read(offlineClockProvider)();

  void _installGuard() {
    try {
      _ref.read(syncServiceProvider).newMoneyGuard = guardNewMoney;
    } catch (e) {
      debugPrint('[offline] date guard not installed: $e');
    }
  }

  /// Throws [PhoneDateWrong] when the phone's date is behind (checked on the
  /// real clock at the moment of the bill, as the desktop does).
  void guardNewMoney() {
    final c = state.check;
    if (c == null) return;
    final now = _clock();
    if (clockMovedBack(now, state.maxSeen) || now < c.validatedAt - kClockSlackMs) {
      debugPrint('[offline] new bill refused: the clock is behind the latest time seen');
      throw const PhoneDateWrong();
    }
  }

  Future<void> _onContext(TenantContext c) async {
    final first = _tenantId != c.tenantId;
    _tenantId = c.tenantId;
    final exempt = c.roles.contains('GLOBAL_ADMIN');
    if (first) {
      final saved = await OfflineCheckStore.load(c.tenantId);
      final now = _clock();
      final prev = await OfflineCheckStore.touchMaxSeen(now);
      var check = saved;
      if (check == null && !c.fromServer) {
        // First start of this version with no internet: there is no saved
        // check yet. Start one from the saved shop details now, so an honest
        // user is not locked out by an update.
        check = _checkOf(c.tenant, now);
        await OfflineCheckStore.save(c.tenantId, check);
      }
      if (!mounted) return;
      state = state.copyWith(
          check: check, now: now, maxSeen: prev > now ? prev : now, exempt: exempt);
    } else {
      state = state.copyWith(exempt: exempt);
    }
    if (c.fromServer) await recordOnline(c.tenant);
    _maybeLock();
  }

  static OfflineCheck _checkOf(Tenant t, int now) => OfflineCheck(
        validatedAt: now,
        plan: t.plan,
        status: t.status,
        trialEndDate: t.trialEndDate?.toUtc().toIso8601String(),
      );

  /// A successful online read of the shop.
  Future<void> recordOnline(Tenant t) async {
    final id = _tenantId;
    if (id == null) return;
    final now = _clock();
    final check = _checkOf(t, now);
    await OfflineCheckStore.save(id, check);
    if (!mounted) return;
    final stop = blockedStatus(t.status);
    var next = state.copyWith(check: check, now: now, maxSeen: now, lockShown: false);
    if (stop == null || next.exempt) {
      next = next.copyWith(clearBlocked: true, clearPending: true);
    } else if (next.blocked != null) {
      next = next.copyWith(blocked: stop); // already on screen: its words follow
    } else {
      next = next.copyWith(pendingBlock: stop);
    }
    state = next;
    _onSafeMaybe();
  }

  /// Try again: read the shop now. Throws the real reason when it cannot.
  Future<void> checkNow() async {
    final id = _tenantId;
    if (id == null) return;
    final row = await _ref.read(shopStatusFetcherProvider)(id);
    if (row == null) throw StateError('The shop could not be read. Try again in a moment.');
    await recordOnline(Tenant(
      id: id,
      name: '',
      slug: '',
      plan: row['plan'] as String? ?? 'FREE',
      status: row['status'] as String? ?? 'ACTIVE',
      trialEndDate: row['trial_end_date'] == null
          ? null
          : DateTime.tryParse(row['trial_end_date'] as String),
    ));
  }

  /// After a successful sync round, at most hourly.
  Future<void> _backgroundCheck() async {
    final c = state.check;
    if (_tenantId == null) return;
    if (c != null && _clock() - c.validatedAt < const Duration(hours: 1).inMilliseconds) return;
    try {
      await checkNow();
    } catch (e) {
      debugPrint('[offline] background shop check failed (kept the last one): $e');
    }
  }

  /// Every minute: raise the latest time seen, and look again.
  Future<void> tick() async {
    final now = _clock();
    final prev = await OfflineCheckStore.touchMaxSeen(now);
    if (!mounted) return;
    state = state.copyWith(now: now, maxSeen: prev > now ? prev : now);
    _maybeLock();
  }

  void _maybeLock() {
    if (state.lockDue && !state.lockShown) {
      _onSafeMaybe();
    } else if (!state.lockDue && state.lockShown) {
      state = state.copyWith(lockShown: false);
    }
  }

  void _onSafeMaybe() {
    final wantsStop = state.pendingBlock != null;
    final wantsLock = state.lockDue && !state.lockShown;
    if (!wantsStop && !wantsLock) return;
    if (!safeMomentNow() || _acting) return;
    unawaited(_act());
  }

  Future<void> _act() async {
    _acting = true;
    try {
      final stop = state.pendingBlock;
      if (stop != null) {
        try {
          await _ref.read(sendWaitingBeforeStopProvider)();
        } catch (e) {
          // Not sent now: kept on this phone, nothing is lost.
          debugPrint('[offline] could not send waiting changes before the status '
              'screen (kept on this phone): $e');
        }
      }
      if (!mounted) return;
      // A bill may have opened while sending: wait for the next safe moment.
      if (!safeMomentNow()) return;
      appNavigatorKey.currentState?.popUntil((r) => r.isFirst);
      state = state.copyWith(
        blocked: state.pendingBlock,
        clearPending: true,
        lockShown: state.lockDue ? true : state.lockShown,
      );
    } finally {
      _acting = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    billingScreensOpen.removeListener(_onSafeMaybe);
    SafeMomentObserver.popupsOpen.removeListener(_onSafeMaybe);
    super.dispose();
  }
}

final offlineLimitProvider =
    StateNotifierProvider<OfflineLimitController, OfflineLimit>((ref) => OfflineLimitController(ref));
