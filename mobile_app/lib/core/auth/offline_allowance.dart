// How long this phone may work without internet, and the shop statuses that
// stop it: the desktop's rules, written once in Dart.
//
// The web twin is src/lib/offline/authGuard.js (graceDaysFor, graceInfo,
// clockMovedBack, CLOCK_SLACK_MS), src/lib/tenancy.js (PLANS offline_30_days,
// trialLapseAt) and src/lib/offline/statusBlock.js (BLOCKED_STATUSES).
// test/offline_allowance_test.dart reads those files and fails if the
// numbers here drift from them.
//
// All times are epoch milliseconds (UTC). A time-zone change never moves
// them; an automatic time correction moves them by seconds or minutes.
//
//   * Trials and plans with offline_30_days: 30 days from the last online
//     check; everything else 7.
//   * A trial is capped where it lapses online (trial end + 7 days grace,
//     never before 20 Aug 2026), but never less than 7 days from the check.
//   * The allowance runs on max(clock, latest time seen): moving the clock
//     back, or holding it still, never adds days.
//   * clockBack: the clock is more than 6 hours behind the latest time seen
//     or the last online check. On the phone that blocks new bills and
//     payments only (owner's decision); reading carries on.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mobile_app/core/auth/tenant_provider.dart'
    show kTrialEnforcementStart, kTrialGraceDays;

const int kDayMs = 24 * 60 * 60 * 1000;

/// authGuard.js CLOCK_SLACK_MS.
const int kClockSlackMs = 6 * 60 * 60 * 1000;

/// useOfflineGrace.js GRACE_WARN_DAYS: from here the days turn amber.
const int kGraceWarnDays = 7;

/// The two allowances (graceDaysFor).
const int kOfflineDaysLong = 30;
const int kOfflineDaysShort = 7;

/// tenancy.js PLANS whose features include offline_30_days.
const Set<String> kPlansWithOffline30 = {'GROWTH', 'PRO', 'ENTERPRISE'};

/// tenancy.js PLANS keys. Any other value (the legacy STARTER, an unknown
/// plan, null) falls to PLANS.STARTER, which is GROWTH, on the web.
const Set<String> kPlanKeys = {'FREE', 'GROWTH', 'PRO', 'ENTERPRISE'};

/// statusBlock.js BLOCKED_STATUSES: the one list.
const List<String> kBlockedStatuses = ['SUSPENDED', 'CANCELLED', 'EXPIRED'];

/// The stopping status in capitals, or null.
String? blockedStatus(String? status) {
  final s = (status ?? '').trim().toUpperCase();
  return kBlockedStatuses.contains(s) ? s : null;
}

/// graceDaysFor(plan, status). Plan keys are matched as stored, like
/// `PLANS[plan]` on the web.
int graceDaysFor(String? plan, String? status) {
  if ((status ?? '').toUpperCase() == 'TRIAL') return kOfflineDaysLong;
  final key = kPlanKeys.contains(plan) ? plan! : 'GROWTH'; // PLANS.STARTER = GROWTH
  return kPlansWithOffline30.contains(key) ? kOfflineDaysLong : kOfflineDaysShort;
}

/// tenancy.js trialLapseAt: when a trial ending at [trialEndDate] drops to
/// FREE. Null without a valid date.
int? trialLapseAt(String? trialEndDate) {
  // A bare date is UTC midnight, as `new Date('2026-10-11')` is in JS (Dart
  // would read it as local time, and the cap would move with the time zone).
  final s = trialEndDate?.trim();
  final d = s == null
      ? null
      : DateTime.tryParse(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s) ? '${s}T00:00:00Z' : s);
  if (d == null) return null;
  final ends = d.millisecondsSinceEpoch;
  final start = kTrialEnforcementStart.millisecondsSinceEpoch;
  return (ends > start ? ends : start) + kTrialGraceDays * kDayMs;
}

/// What the last successful online check found (the desktop's bootstrap).
@immutable
class OfflineCheck {
  const OfflineCheck({
    required this.validatedAt,
    this.plan,
    this.status,
    this.trialEndDate,
  });

  /// Epoch ms of the check.
  final int validatedAt;
  final String? plan;
  final String? status;
  final String? trialEndDate;

  Map<String, dynamic> toJson() => {
        'validatedAt': validatedAt,
        'plan': plan,
        'status': status,
        'trialEndDate': trialEndDate,
      };

  static OfflineCheck? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final at = raw['validatedAt'];
    if (at is! num || at <= 0) return null;
    return OfflineCheck(
      validatedAt: at.toInt(),
      plan: raw['plan'] as String?,
      status: raw['status'] as String?,
      trialEndDate: raw['trialEndDate'] as String?,
    );
  }
}

@immutable
class GraceInfo {
  const GraceInfo({
    required this.graceDays,
    required this.validatedAt,
    required this.expiresAt,
    required this.daysLeft,
    required this.expired,
    required this.clockBack,
    required this.trialCapped,
    required this.effectiveNow,
  });

  final int graceDays;
  final int validatedAt;
  final int expiresAt;
  final int daysLeft;
  final bool expired;
  final bool clockBack;
  final bool trialCapped;
  final int effectiveNow;

  /// Less than a day to go (the "last day" wording, with a time).
  bool get lastDay => !expired && expiresAt - effectiveNow <= kDayMs;

  /// At or under the warning line: amber.
  bool get warn => daysLeft <= kGraceWarnDays;
}

/// authGuard.js graceInfo, line for line.
GraceInfo graceInfo(OfflineCheck? b, int now, [int maxSeenAt = 0]) {
  final planDays = graceDaysFor(b?.plan, b?.status);
  final validatedAt = b?.validatedAt ?? 0;
  var expiresAt = validatedAt + planDays * kDayMs;
  var trialCapped = false;
  if ((b?.status ?? '').toUpperCase() == 'TRIAL') {
    final lapse = trialLapseAt(b?.trialEndDate);
    if (lapse != null && lapse < expiresAt) {
      final floor = validatedAt + graceDaysFor('FREE', 'ACTIVE') * kDayMs;
      expiresAt = lapse > floor ? lapse : floor;
      trialCapped = true;
    }
  }
  final graceDays = validatedAt != 0
      ? _max(0, ((expiresAt - validatedAt) / kDayMs).ceil())
      : planDays;
  final effectiveNow = _max(now, maxSeenAt);
  final clockBack = validatedAt != 0 &&
      (now < maxSeenAt - kClockSlackMs || now < validatedAt - kClockSlackMs);
  final expired = validatedAt == 0 || effectiveNow >= expiresAt;
  final daysLeft = _max(0, ((expiresAt - effectiveNow) / kDayMs).ceil());
  return GraceInfo(
    graceDays: graceDays,
    validatedAt: validatedAt,
    expiresAt: expiresAt,
    daysLeft: daysLeft,
    expired: expired,
    clockBack: clockBack,
    trialCapped: trialCapped,
    effectiveNow: effectiveNow,
  );
}

/// authGuard.js clockMovedBack: more than the slack behind the latest seen.
bool clockMovedBack(int now, int maxSeenAt) =>
    maxSeenAt != 0 && now < maxSeenAt - kClockSlackMs;

int _max(int a, int b) => a > b ? a : b;

/// The saved check and the latest time seen, beside the saved shop details
/// (SharedPreferences, as OfflineContextCache). Per shop; the latest time
/// seen is per phone, as on the desktop.
class OfflineCheckStore {
  OfflineCheckStore._();

  static const _checkPrefix = 'offline.check.';
  static const _maxSeenKey = 'offline.max_seen_at';

  /// A successful online check: saved, and the latest time seen starts
  /// again from it (how an honest user whose clock was once far ahead gets
  /// out of the "date looks wrong" state: connect once).
  static Future<void> save(String tenantId, OfflineCheck c) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('$_checkPrefix$tenantId', jsonEncode(c.toJson()));
      await p.setInt(_maxSeenKey, c.validatedAt);
    } catch (e) {
      debugPrint('[offline] could not save the online check: $e');
    }
  }

  static Future<OfflineCheck?> load(String tenantId) async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString('$_checkPrefix$tenantId');
      return raw == null ? null : OfflineCheck.fromJson(jsonDecode(raw));
    } catch (e) {
      debugPrint('[offline] could not read the online check: $e');
      return null;
    }
  }

  static Future<int> maxSeen() async {
    try {
      return (await SharedPreferences.getInstance()).getInt(_maxSeenKey) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Raise the latest time seen to [now]. Returns the PREVIOUS value.
  static Future<int> touchMaxSeen(int now) async {
    try {
      final p = await SharedPreferences.getInstance();
      final prev = p.getInt(_maxSeenKey) ?? 0;
      if (now > prev) await p.setInt(_maxSeenKey, now);
      return prev;
    } catch (e) {
      debugPrint('[offline] latest-time-seen not recorded (check skipped): $e');
      return 0;
    }
  }
}
