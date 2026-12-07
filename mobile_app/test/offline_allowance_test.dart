// The phone's offline allowance: the desktop's numbers and rules
// (src/lib/offline/authGuard.js on fix/offline-subscription-gaps), the same
// cases as authGuard.test.js, and the honest-user cases: a time-zone change
// or a small clock correction never locks anyone out.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/offline_allowance.dart';
import 'package:shared_preferences/shared_preferences.dart';

const day = kDayMs;
const h = 60 * 60 * 1000;
final t0 = DateTime.utc(2026, 1, 1).millisecondsSinceEpoch;

OfflineCheck bs(String? plan, [String status = 'ACTIVE', String? trialEnd, int? at]) =>
    OfflineCheck(validatedAt: at ?? t0, plan: plan, status: status, trialEndDate: trialEnd);

/// A web file, read from the repo (the phone app lives in mobile_app/).
String? web(String path) {
  final f = File('../$path');
  return f.existsSync() ? f.readAsStringSync() : null;
}

void main() {
  group('pinned to the web values', () {
    test('plans with offline_30_days are exactly tenancy.js PLANS', () {
      final src = web('src/lib/tenancy.js');
      expect(src, isNotNull, reason: 'src/lib/tenancy.js not found');
      final found = <String>{};
      final keys = <String>{};
      for (final m in RegExp(r'^  ([A-Z]+): \{(.*?)^  \},', multiLine: true, dotAll: true)
          .allMatches(src!)) {
        keys.add(m.group(1)!);
        final features = RegExp(r"features: \[([^\]]*)\]").firstMatch(m.group(2)!)?.group(1) ?? '';
        if (features.contains("'offline_30_days'")) found.add(m.group(1)!);
      }
      expect(found, kPlansWithOffline30);
      expect(keys, kPlanKeys);
      expect(src, contains('PLANS.STARTER = PLANS.GROWTH'));
    });

    test('graceDaysFor gives 30 or 7, trials 30, as authGuard.js does', () {
      final src = web('src/lib/offline/authGuard.js')!;
      expect(src, contains("? 30 : 7"));
      expect(RegExp(r"=== 'TRIAL'\) return 30").hasMatch(src) || !src.contains('TRIAL'), isTrue);
      expect(kOfflineDaysLong, 30);
      expect(kOfflineDaysShort, 7);
    });

    test('trial grace and enforcement start match tenancy.js', () {
      final src = web('src/lib/tenancy.js')!;
      expect(src, contains('TRIAL_GRACE_DAYS = 7'));
      expect(src, contains("TRIAL_ENFORCEMENT_START = '2026-08-20T00:00:00Z'"));
    });

    test('clock slack and blocked statuses match, where the web has them', () {
      expect(kClockSlackMs, 6 * h);
      expect(kBlockedStatuses, ['SUSPENDED', 'CANCELLED', 'EXPIRED']);
      final guard = web('src/lib/offline/authGuard.js')!;
      if (guard.contains('CLOCK_SLACK_MS')) {
        expect(guard, contains('CLOCK_SLACK_MS = 6 * 60 * 60 * 1000'));
      }
      final block = web('src/lib/offline/statusBlock.js');
      if (block != null) {
        expect(block, contains("['SUSPENDED', 'CANCELLED', 'EXPIRED']"));
      }
    });
  });

  group('graceDaysFor', () {
    test('paid plans 30, FREE 7, a trial 30', () {
      for (final p in ['GROWTH', 'PRO', 'ENTERPRISE']) {
        expect(graceDaysFor(p, 'ACTIVE'), 30);
      }
      expect(graceDaysFor('FREE', 'ACTIVE'), 7);
      expect(graceDaysFor('FREE', 'TRIAL'), 30);
      expect(graceDaysFor('free', 'trial'), 30);
    });
    test('unknown or missing plan follows the STARTER alias (GROWTH)', () {
      expect(graceDaysFor(null, null), graceDaysFor('STARTER', null));
      expect(graceDaysFor('STARTER', 'ACTIVE'), 30);
    });
  });

  group('graceInfo', () {
    test('Growth: 30 days, ceil days left', () {
      final g = graceInfo(bs('GROWTH'), t0 + 10 * day + 1);
      expect(g.graceDays, 30);
      expect(g.expiresAt, t0 + 30 * day);
      expect(g.daysLeft, 20);
      expect(g.expired, isFalse);
      expect(g.clockBack, isFalse);
    });
    test('Free: 7 days', () {
      final g = graceInfo(bs('FREE'), t0 + 3 * day);
      expect(g.graceDays, 7);
      expect(g.daysLeft, 4);
    });
    test('boundary: valid just before, expired exactly at expiry', () {
      expect(graceInfo(bs('GROWTH'), t0 + 30 * day - 1).expired, isFalse);
      expect(graceInfo(bs('GROWTH'), t0 + 30 * day).expired, isTrue);
      expect(graceInfo(bs('GROWTH'), t0 + 40 * day).daysLeft, 0);
      expect(graceInfo(bs('FREE'), t0 + 8 * day).expired, isTrue);
    });
    test('no saved check counts as expired (the desktop rule)', () {
      expect(graceInfo(null, t0).expired, isTrue);
    });
    test('last day and the warning line', () {
      expect(graceInfo(bs('GROWTH'), t0 + 29 * day + h).lastDay, isTrue);
      expect(graceInfo(bs('GROWTH'), t0 + 28 * day).lastDay, isFalse);
      expect(graceInfo(bs('GROWTH'), t0 + 23 * day).warn, isTrue); // 7 left
      expect(graceInfo(bs('GROWTH'), t0 + 22 * day).warn, isFalse); // 8 left
    });
  });

  group('the clock', () {
    test('moved back: no extra days, the allowance runs on the latest time seen', () {
      final seen = t0 + 20 * day;
      final honest = graceInfo(bs('GROWTH'), seen, seen);
      final rolled = graceInfo(bs('GROWTH'), t0 + 2 * day, seen);
      expect(rolled.daysLeft, honest.daysLeft);
      expect(rolled.daysLeft, 10);
      expect(rolled.clockBack, isTrue);
    });
    test('moved back past expiry stays expired', () {
      expect(graceInfo(bs('GROWTH'), t0 + day, t0 + 31 * day).expired, isTrue);
    });
    test('frozen between launches still runs the allowance down', () {
      final g = graceInfo(bs('GROWTH'), t0 + 5 * day, t0 + 25 * day);
      expect(g.daysLeft, 5);
    });
    test('a bill is refused only beyond the 6-hour slack', () {
      final seen = t0 + 5 * day;
      expect(clockMovedBack(seen - 7 * h, seen), isTrue);
      expect(clockMovedBack(seen - 5 * h, seen), isFalse);
      expect(clockMovedBack(seen + h, seen), isFalse);
      expect(clockMovedBack(t0, 0), isFalse);
    });
    test('clockBack against the last online check too', () {
      expect(graceInfo(bs('GROWTH'), t0 - 7 * h).clockBack, isTrue);
      expect(graceInfo(bs('GROWTH'), t0 - 5 * h).clockBack, isFalse);
    });
  });

  group('an honest user is never locked out', () {
    test('a time-zone change is the same instant', () {
      // India (UTC+5:30) to Dubai (UTC+4): wall time changes, epoch does not.
      final india = DateTime.utc(2026, 1, 4, 6, 30).millisecondsSinceEpoch;
      final dubai = DateTime.parse('2026-01-04T10:30:00+04:00').millisecondsSinceEpoch;
      expect(dubai, india);
      expect(clockMovedBack(dubai, india), isFalse);
      expect(graceInfo(bs('GROWTH'), dubai, india).clockBack, isFalse);
      expect(graceInfo(bs('GROWTH'), dubai, india).daysLeft,
          graceInfo(bs('GROWTH'), india, india).daysLeft);
    });
    test('a whole-day zone hop (+14 to -12) is still the same instant', () {
      final a = DateTime.parse('2026-01-04T14:00:00+14:00').millisecondsSinceEpoch;
      final b = DateTime.parse('2026-01-03T12:00:00-12:00').millisecondsSinceEpoch;
      expect(a, b);
      expect(clockMovedBack(b, a), isFalse);
    });
    test('a small correction (10 minutes back) is inside the slack', () {
      final seen = t0 + 3 * day;
      expect(clockMovedBack(seen - 10 * 60000, seen), isFalse);
      expect(graceInfo(bs('GROWTH'), seen - 10 * 60000, seen).clockBack, isFalse);
    });
    test('a trial end date with no time is UTC, whatever the phone zone', () {
      expect(trialLapseAt('2026-10-11'), trialLapseAt('2026-10-11T00:00:00Z'));
    });
  });

  group('a trial ending inside the window', () {
    final v = DateTime.utc(2026, 10, 1).millisecondsSinceEpoch;
    OfflineCheck trial(String? end) => bs('FREE', 'TRIAL', end, v);

    test('capped where the trial lapses online (end + 7 days)', () {
      final g = graceInfo(trial('2026-10-11T00:00:00Z'), v);
      expect(g.trialCapped, isTrue);
      expect(g.expiresAt, DateTime.utc(2026, 10, 18).millisecondsSinceEpoch);
      expect(g.graceDays, 17);
    });
    test('never less than 7 days from the online check', () {
      final g = graceInfo(trial('2026-09-20T00:00:00Z'), v);
      expect(g.expiresAt, v + 7 * day);
      expect(g.graceDays, 7);
    });
    test('a trial ending after the window keeps 30 days', () {
      final g = graceInfo(trial('2026-12-31T00:00:00Z'), v);
      expect(g.trialCapped, isFalse);
      expect(g.graceDays, 30);
    });
    test('without a trial end date it keeps 30 days', () {
      expect(graceInfo(trial(null), v).graceDays, 30);
    });
  });

  group('blocked statuses', () {
    test('the one list, any case', () {
      expect(blockedStatus('suspended'), 'SUSPENDED');
      expect(blockedStatus(' Cancelled '), 'CANCELLED');
      expect(blockedStatus('EXPIRED'), 'EXPIRED');
      expect(blockedStatus('ACTIVE'), isNull);
      expect(blockedStatus('TRIAL'), isNull);
      expect(blockedStatus(null), isNull);
    });
  });

  group('the store', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));
    test('an online check is saved and restarts the latest time seen', () async {
      await OfflineCheckStore.touchMaxSeen(t0 + 50 * day); // a clock once far ahead
      await OfflineCheckStore.save('T1', bs('GROWTH', 'ACTIVE', null, t0 + 3 * day));
      expect((await OfflineCheckStore.load('T1'))!.validatedAt, t0 + 3 * day);
      expect(await OfflineCheckStore.maxSeen(), t0 + 3 * day);
      expect(await OfflineCheckStore.load('T2'), isNull);
    });
    test('touchMaxSeen only ever raises it, and returns the previous value', () async {
      expect(await OfflineCheckStore.touchMaxSeen(t0 + day), 0);
      expect(await OfflineCheckStore.touchMaxSeen(t0), t0 + day);
      expect(await OfflineCheckStore.maxSeen(), t0 + day);
    });
  });
}
